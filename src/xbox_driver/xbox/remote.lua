-- Local Xbox SmartGlass session manager (UDP 5050): gamepad, analog sticks/triggers, media
-- transport & seek, SystemText keyboard, ConsoleStatus & MediaState normalization, local PowerOff.
-- Pure Lua 5.1: zero direct C4 calls; all clocks, timers, crypto, and network I/O are injected.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0). Modified to add duplicate/replay
-- suppression, unauthenticated header-only packet hardening, authenticated ConnectRequest support,
-- Series X logical button mapping, analog gamepad & trigger support, MediaCommand Seek, full
-- MediaState/ConsoleStatus callbacks, SystemText keyboard integration, keep_open mode, and
-- local PowerOff (0x0039).
--
-- Hardware-verified Series X rules preserved verbatim:
--   * Only open the 4 official channels (SystemInput, SystemMedia, SystemText, SystemInputTVRemote);
--     NEVER open SystemBroadcast (causes Series X to hold/drop input and stall reconnects).
--   * Wait SETTLE (1.0s) after all 4 channels open before sending the first gamepad press.
--   * Never blindly resend the same ConnectRequest; retries create fresh ECDH keys & client UUID.
--   * Series X wire button inversion: logical "View" -> sg.BUTTONS.Menu (4),
--     logical "Menu" -> sg.BUTTONS.View (8).

local MediaState = require("xbox.media_state")
local TextInput = require("xbox.text_input")

local R = {}
R.__index = R

R.CONNECT_WAIT = 3    -- s for anonymous ConnectResponse
R.AUTH_CONNECT_WAIT = 6 -- s for multi-fragment authenticated ConnectResponse
R.JOIN_WAIT = 5       -- s from ConnectResponse to channels open
R.RETRY_GAP = 2       -- s before the single retry attempt with fresh keys
R.ATTEMPTS = 2
R.HEARTBEAT = 3       -- s empty Ack asking for Ack
R.DEAD = 10           -- s without an authenticated datagram from console
R.RESEND = 1          -- s before resending an unacked outbound message
R.RESENDS = 3
R.IDLE = 60           -- s without input before closing (when keep_open is false)
R.HOLD = 0.1          -- s between button/trigger press and Clear
R.KEY_GAP = 0.05      -- s after Clear before next queued command
R.QUEUE_MAX = 10
R.ALL_CHANNELS = true
R.SETTLE = 1          -- s after all 4 channels open before first gamepad key
R.DISCONNECT_APPCLOSE = 4

-- Official channel order (SystemBroadcast is NEVER opened).
R.SERVICES = { "SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote" }

-- Canonical logical button names -> sg.BUTTONS key (respecting Series X Menu/View wire inversion).
local LOGICAL_BUTTONS = {
	A = "PadA",
	B = "PadB",
	X = "PadX",
	Y = "PadY",
	Up = "DPadUp",
	Down = "DPadDown",
	Left = "DPadLeft",
	Right = "DPadRight",
	Xbox = "Nexu",
	["Xbox button"] = "Nexu",
	Nexus = "Nexu",
	View = "Menu", -- two-squares View icon is wire bitmask 4 (Menu) on Series X
	Menu = "View", -- three-lines Menu icon is wire bitmask 8 (View) on Series X
	LB = "LeftShoulder",
	RB = "RightShoulder",
	LS = "LeftThumbstick",
	RS = "RightThumbstick",
}

local ANALOG_TRIGGERS = {
	LT = "left_trigger",
	RT = "right_trigger",
}

local LOGICAL_MEDIA = {
	Play = "Play",
	Pause = "Pause",
	["Play/Pause"] = "PlayPauseToggle",
	PlayPauseToggle = "PlayPauseToggle",
	Stop = "Stop",
	Record = "Record",
	Next = "NextTrack",
	NextTrack = "NextTrack",
	Previous = "PreviousTrack",
	PreviousTrack = "PreviousTrack",
	["Fast Forward"] = "FastForward",
	FastForward = "FastForward",
	Rewind = "Rewind",
	["Channel Up"] = "ChannelUp",
	ChannelUp = "ChannelUp",
	["Channel Down"] = "ChannelDown",
	ChannelDown = "ChannelDown",
	Back = "Back",
	View = "View",
	Menu = "Menu",
	Seek = "Seek",
}

local CONNECT_RESULTS = {
	[0] = "Success",
	[1] = "Pending",
	[2] = "Prohibited",
	[3] = "AnonymousConnectionDisabled",
	[4] = "DeviceLimitExceeded",
	[5] = "SmartGlassDisabled",
	[6] = "UserAuthFailed",
	[7] = "UserSignInFailed",
	[8] = "UserSignInTimeout",
	[9] = "UserSignInRequired",
}

local send_msg

function R.new(env, sg)
	local self = setmetatable({
		env = env,
		sg = sg or require("xbox.sg"),
		state = "closed",
		queue = {},
		attempt = 0,
		gen = 0,
		keep_open = false,
		used_auth = false,
		force_auth = false,
		channels = {},
		requests = {},
		frags = {},
		pending = {},
		timers = {},
		rx_contig = 0,
		rx_seen = {},
		tx_seq = 0,
		last_console_status = nil,
		last_media_state = nil,
		stats = { connects = 0, tx = 0, rx = 0, dup_rx = 0, unauth_rx = 0, bad_rx = 0 },
	}, R)

	self.text_input = TextInput.new({
		send_text_input = function(body)
			if self.state == "ready" and self.channels.SystemText then
				send_msg(self, "SystemTextInput", body, { channel = self.channels.SystemText, need_ack = true })
			end
		end,
		send_text_ack = function(body)
			if self.state == "ready" and self.channels.SystemText then
				send_msg(self, "SystemTextAck", body, { channel = self.channels.SystemText, need_ack = false })
			end
		end,
		send_text_done = function(body)
			if self.state == "ready" and self.channels.SystemText then
				send_msg(self, "SystemTextDone", body, { channel = self.channels.SystemText, need_ack = true })
			end
		end,
		on_change = function(st)
			if self.env.on_text_state then self.env.on_text_state(st) end
		end,
		log = env.log,
		after = env.after,
	})

	return self
end

local function log(self, level, fmt, ...)
	if self.env.log then self.env.log(level, "remote: " .. fmt, ...) end
end

local function status(self, text)
	if self.status_text ~= text then
		self.status_text = text
		if self.env.status then self.env.status(text) end
	end
end

local function timer(self, name, sec, fn)
	if self.timers[name] then self.timers[name]() end
	local gen = self.gen
	self.timers[name] = self.env.after(sec, function()
		if self.gen ~= gen then return end
		self.timers[name] = nil
		fn()
	end)
end

local function cancel_timer(self, name)
	if self.timers and self.timers[name] then
		self.timers[name]()
		self.timers[name] = nil
	end
end

local function cancel_all(self)
	for _, cancel in pairs(self.timers or {}) do cancel() end
	self.timers = {}
end

send_msg = function(self, type_, body, opts)
	opts = opts or {}
	self.tx_seq = self.tx_seq + 1
	local m = {
		seq = self.tx_seq,
		src = self.participant,
		tgt = 0,
		channel = opts.channel or self.sg.CHANNEL_CORE,
		need_ack = opts.need_ack or false,
		type = type_,
		body = body,
	}
	local data, err = self.sg.encode(self.ctx, m)
	if not data then
		log(self, "warn", "encode %s failed: %s", tostring(type_), tostring(err))
		return nil
	end
	self.stats.tx = self.stats.tx + 1
	self.env.send(data)
	if m.need_ack and opts.track ~= false then
		self.pending[m.seq] = { data = data, tries = 1, type = type_ }
		local seq = m.seq
		local function resend()
			local p = self.pending[seq]
			if not p then return end
			if p.tries > R.RESENDS then
				log(self, "warn", "%s (seq %d) never acknowledged", p.type, seq)
				self:close("no acknowledgement from the console", true)
				return
			end
			p.tries = p.tries + 1
			self.stats.tx = self.stats.tx + 1
			self.env.send(p.data)
			timer(self, "resend" .. seq, R.RESEND, resend)
		end
		timer(self, "resend" .. seq, R.RESEND, resend)
	end
	return m.seq
end

local function ack(self, seq)
	send_msg(self, "Ack", { low_watermark = self.rx_contig, processed_list = { seq }, rejected_list = {} })
end

local function note_rx(self, seq)
	if seq == self.rx_contig + 1 then
		self.rx_contig = seq
		while self.rx_seen[self.rx_contig + 1] do
			self.rx_seen[self.rx_contig + 1] = nil
			self.rx_contig = self.rx_contig + 1
		end
	elseif seq > self.rx_contig then
		self.rx_seen[seq] = true
	end
end

local function is_dup_rx(self, seq)
	if type(seq) ~= "number" or seq <= 0 then return false end
	return seq <= self.rx_contig or self.rx_seen[seq] == true
end

local function fail(self, why)
	log(self, "warn", "unavailable: %s", why)
	self.queue = {}
	status(self, "Unavailable: " .. why)
end

local attempt

local function retry_or_fail(self, why)
	if self.attempt < R.ATTEMPTS and self.env.awake() then
		log(self, "info", "%s (attempt %d); one more in %d s", why, self.attempt, R.RETRY_GAP)
		self.state = "retrying"
		timer(self, "retry", R.RETRY_GAP, function() attempt(self) end)
	else
		fail(self, why)
	end
end

local function transmit_connect(self, ctx, uhs, xsts)
	local has_auth = type(uhs) == "string" and #uhs > 0 and type(xsts) == "string" and #xsts > 0
	local rok, dgrams, rerr
	if has_auth then
		self.used_auth = true
		rok, dgrams, rerr = pcall(self.sg.connect_request, ctx, self.env.random(16), 0, self.env.random(16), uhs, xsts)
	else
		self.used_auth = false
		rok, dgrams, rerr = pcall(self.sg.connect_request, ctx, self.env.random(16), 0, self.env.random(16))
	end
	if not rok or type(dgrams) ~= "table" then
		self:close(nil, false)
		return fail(self, "could not build the connect request (" .. tostring(rok and rerr or dgrams) .. ")")
	end
	self.stats.connects = self.stats.connects + 1
	log(self, "debug", "connect attempt %d (%s)", self.attempt, has_auth and "authenticated" or "anonymous")
	status(self, "Connecting")
	for _, d in ipairs(dgrams) do self.env.send(d) end
end

attempt = function(self)
	local pub = self.env.pubkey()
	if not pub then
		self:close(nil, false)
		return fail(self, "no discovery reply from the console yet")
	end
	local ok, ctx, cerr = pcall(self.sg.crypto_new, pub)
	if not ok or not ctx then
		self:close(nil, false)
		return fail(self, "key exchange failed (" .. tostring(ok and cerr or ctx) .. ")")
	end
	local anon_ok = (self.env.accepts_anonymous == nil) or (self.env.accepts_anonymous() ~= false)
	local need_auth = (not anon_ok) or (self.force_auth == true)
	if need_auth and not self.env.auth_creds then
		self:close(nil, false)
		if self.env.on_auth_required then
			self.env.on_auth_required(3, CONNECT_RESULTS[3])
		end
		return fail(self, "console requires sign-in (anonymous disabled)")
	end

	self.gen = self.gen + 1
	local gen = self.gen
	cancel_all(self)
	self.ctx, self.state, self.attempt = ctx, "connecting", self.attempt + 1
	self.participant, self.tx_seq, self.rx_contig, self.rx_seen, self.pending = nil, 0, 0, {}, {}
	self.channels, self.requests, self.frags = {}, {}, {}
	self.focus_title, self.media_title, self.media_req = nil, nil, 0
	self.used_auth = false
	self.last_rx = self.env.now()

	local wait_s = need_auth and R.AUTH_CONNECT_WAIT or R.CONNECT_WAIT
	timer(self, "connect", wait_s, function()
		self.state, self.ctx = "closed", nil
		retry_or_fail(self, "the console did not answer")
	end)

	-- Prefer fast single-packet anonymous ConnectRequest when the console allows it;
	-- only send multi-fragment authenticated XSTS ConnectRequest when required or forced.
	if need_auth and self.env.auth_creds then
		self.env.auth_creds(function(cred_ok, uhs, xsts)
			if self.gen ~= gen or self.state ~= "connecting" then return end
			if cred_ok and type(uhs) == "string" and #uhs > 0 and type(xsts) == "string" and #xsts > 0 then
				transmit_connect(self, ctx, uhs, xsts)
			elseif anon_ok then
				transmit_connect(self, ctx)
			else
				self:close(nil, false)
				if self.env.on_auth_required then
					self.env.on_auth_required(3, CONNECT_RESULTS[3])
				end
				fail(self, "console requires sign-in (anonymous disabled)")
			end
		end)
	else
		transmit_connect(self, ctx)
	end
end

function R:open()
	if self.state ~= "closed" then return end
	if not self.env.ready() then return fail(self, "no network link to the console") end
	self.attempt = 0
	self.force_auth = false
	self.timers = self.timers or {}
	attempt(self)
end

function R:set_keep_open(flag)
	self.keep_open = (flag == true)
	if self.keep_open then
		cancel_timer(self, "idle")
		if self.state == "closed" and self.env.awake() and self.env.ready() and self.env.pubkey() then
			self:open()
		end
	elseif self.state == "ready" then
		timer(self, "idle", R.IDLE, function()
			log(self, "debug", "idle %d s, closing", R.IDLE)
			self:close("idle", true)
		end)
	end
end

local function idle_timer(self)
	if self.keep_open then
		cancel_timer(self, "idle")
		return
	end
	timer(self, "idle", R.IDLE, function()
		log(self, "debug", "idle %d s, closing", R.IDLE)
		self:close("idle", true)
	end)
end

local function pad_state(self, state)
	send_msg(self, "Gamepad", {
		timestamp = 0,
		buttons = state.buttons or 0,
		left_trigger = state.left_trigger or 0,
		right_trigger = state.right_trigger or 0,
		left_thumbstick_x = state.left_thumbstick_x or 0,
		left_thumbstick_y = state.left_thumbstick_y or 0,
		right_thumbstick_x = state.right_thumbstick_x or 0,
		right_thumbstick_y = state.right_thumbstick_y or 0,
	}, { channel = self.channels.SystemInput })
end

local function pad(self, buttons)
	pad_state(self, { buttons = buttons })
end

local pump

local function media_cmd(self, item)
	local name = item.media
	local title = self.media_title or self.focus_title
	if not title then
		log(self, "info", "%s dropped: no app in focus on the console", name)
	else
		self.media_req = self.media_req + 1
		local body = {
			request_id = self.media_req,
			title_id = title,
			command = self.sg.MEDIA[name],
		}
		if name == "Seek" and item.seek_position ~= nil then
			body.seek_position = item.seek_position
		end
		send_msg(self, "MediaCommand", body, { channel = self.channels.SystemMedia, need_ack = true })
		log(self, "debug", "media %s to title %08x", name, title)
	end
	timer(self, "gap", R.KEY_GAP, function()
		self.pressing = false
		pump(self)
	end)
end

pump = function(self)
	if self.state ~= "ready" or self.pressing or #self.queue == 0 then return end
	local item = table.remove(self.queue, 1)
	idle_timer(self)
	if type(item) == "table" and item.media then
		self.pressing = true
		return media_cmd(self, item)
	end
	if type(item) == "table" and item.gamepad then
		pad_state(self, item.gamepad)
		return pump(self)
	end
	self.pressing = true
	if type(item) == "table" and item.trigger then
		pad_state(self, { [item.trigger] = 1.0 })
	else
		pad(self, self.sg.BUTTONS[item])
	end
	timer(self, "hold", R.HOLD, function()
		pad(self, self.sg.BUTTONS.Clear)
		timer(self, "gap", R.KEY_GAP, function()
			self.pressing = false
			pump(self)
		end)
	end)
end

local function enqueue(self, item, name)
	if not self.env.awake() then
		log(self, "info", "%s ignored: the console is asleep", name)
		return false
	end
	if #self.queue >= R.QUEUE_MAX then
		log(self, "info", "%s dropped: %d keys already waiting", name, R.QUEUE_MAX)
		return false
	end
	self.queue[#self.queue + 1] = item
	if self.state == "closed" then self:open() else pump(self) end
	return true
end

function R:press(name)
	if type(name) ~= "string" then
		log(self, "warn", "unknown key %s", tostring(name))
		return false
	end
	local trigger = ANALOG_TRIGGERS[name]
	if trigger then
		return enqueue(self, { trigger = trigger }, name)
	end
	local wire_key = LOGICAL_BUTTONS[name] or name
	if not self.sg.BUTTONS[wire_key] or wire_key == "Clear" then
		log(self, "warn", "unknown key %s", tostring(name))
		return false
	end
	return enqueue(self, wire_key, name)
end

function R:gamepad(state_tbl)
	if type(state_tbl) ~= "table" then return false end
	if not self.env.awake() then
		log(self, "info", "gamepad ignored: the console is asleep")
		return false
	end
	local state = {
		buttons = tonumber(state_tbl.buttons) or 0,
		left_trigger = tonumber(state_tbl.left_trigger) or 0,
		right_trigger = tonumber(state_tbl.right_trigger) or 0,
		left_thumbstick_x = tonumber(state_tbl.left_thumbstick_x) or 0,
		left_thumbstick_y = tonumber(state_tbl.left_thumbstick_y) or 0,
		right_thumbstick_x = tonumber(state_tbl.right_thumbstick_x) or 0,
		right_thumbstick_y = tonumber(state_tbl.right_thumbstick_y) or 0,
	}
	if self.state == "ready" and self.channels.SystemInput and not self.pressing and #self.queue == 0 then
		idle_timer(self)
		pad_state(self, state)
		return true
	end
	return enqueue(self, { gamepad = state }, "gamepad")
end

function R:media(name, seek_s)
	if type(name) ~= "string" then
		log(self, "warn", "unknown media command %s", tostring(name))
		return false
	end
	local canonical = LOGICAL_MEDIA[name] or name
	if not self.sg.MEDIA[canonical] then
		log(self, "warn", "unknown media command %s", tostring(name))
		return false
	end
	local item = { media = canonical }
	if canonical == "Seek" then
		if type(seek_s) ~= "number" or seek_s ~= seek_s or seek_s < 0 then
			log(self, "warn", "Seek requires non-negative seek_s number")
			return false
		end
		item.seek_position = math.floor(seek_s * 10000000)
	end
	return enqueue(self, item, name)
end

function R:send_text(text, submit)
	if self.state ~= "ready" or not self.channels.SystemText then
		return false, "text channel not ready"
	end
	idle_timer(self)
	return self.text_input:send_text(text, submit)
end

function R:cancel_text()
	if self.state ~= "ready" or not self.channels.SystemText then return false end
	idle_timer(self)
	return self.text_input:cancel()
end

function R:power_off(live_id)
	if self.state ~= "ready" or not self.ctx or type(live_id) ~= "string" or #live_id == 0 then
		return false
	end
	send_msg(self, "PowerOff", { live_id = live_id:upper() }, { need_ack = true })
	log(self, "info", "sent local PowerOff")
	return true
end

function R:is_ready()
	return self.state == "ready"
end

function R:get_diagnostics()
	local ch = {}
	for k, v in pairs(self.channels or {}) do ch[k] = (v ~= nil) end
	return {
		state = self.state,
		participant = self.participant,
		tx_seq = self.tx_seq,
		rx_contig = self.rx_contig,
		keep_open = self.keep_open,
		used_auth = self.used_auth,
		channels = ch,
		focus_title = self.focus_title,
		media_title = self.media_title,
		text_active = self.text_input:is_active(),
		last_rx = self.last_rx,
		stats = {
			connects = self.stats.connects,
			tx = self.stats.tx,
			rx = self.stats.rx,
			dup_rx = self.stats.dup_rx,
			unauth_rx = self.stats.unauth_rx,
			bad_rx = self.stats.bad_rx,
		},
	}
end

local function heartbeat(self)
	timer(self, "heartbeat", R.HEARTBEAT, function()
		if self.env.now() - self.last_rx > R.DEAD then
			log(self, "warn", "no word from the console for %d s", R.DEAD)
			self:close("the console stopped answering", true)
			return
		end
		-- Heartbeat Ack requests an Ack on the wire to refresh last_rx, but is NOT tracked in
		-- self.pending: liveness is governed by R.DEAD (10s), avoiding false 4s teardown on loss.
		send_msg(self, "Ack", { low_watermark = self.rx_contig, processed_list = {}, rejected_list = {} },
			{ need_ack = true, track = false })
		heartbeat(self)
	end)
end

local function ack_pending(self, seq)
	if not self.pending[seq] then return end
	self.pending[seq] = nil
	cancel_timer(self, "resend" .. seq)
	if seq == self.join_seq and self.state == "joining" then
		for i, name in ipairs(R.SERVICES) do
			self.requests[i] = name
			send_msg(self, "StartChannelRequest", {
				channel_request_id = i,
				title_id = 0,
				service = self.sg.SERVICES[name],
				activity_id = 0,
			}, { need_ack = true })
		end
	end
end

local function dispatch_body(self, m)
	local t = m.type
	if t == "Ack" then
		-- SmartGlass low_watermark confirms all sequence numbers <= low_watermark.
		local lw = m.body.low_watermark
		if type(lw) == "number" and lw > 0 then
			local done_seqs = {}
			for seq in pairs(self.pending) do
				if seq <= lw then done_seqs[#done_seqs + 1] = seq end
			end
			table.sort(done_seqs)
			for _, seq in ipairs(done_seqs) do ack_pending(self, seq) end
		end
		for _, seq in ipairs(m.body.processed_list or {}) do
			ack_pending(self, seq)
		end
		for _, seq in ipairs(m.body.rejected_list or {}) do
			if self.pending[seq] then
				log(self, "warn", "the console rejected %s (seq %d)", self.pending[seq].type, seq)
				self.pending[seq] = nil
				cancel_timer(self, "resend" .. seq)
			end
		end
	elseif t == "StartChannelResponse" then
		local name = self.requests[m.body.channel_request_id]
		if name and m.body.result == 0 then
			self.channels[name] = m.body.target_channel_id
			local all = true
			for _, n in ipairs(R.SERVICES) do
				if not self.channels[n] then all = false end
			end
			if self.state == "joining" and self.channels.SystemInput and (all or not R.ALL_CHANNELS) then
				cancel_timer(self, "join")
				self.state = "settling"
				timer(self, "settle", R.SETTLE, function()
					self.state = "ready"
					log(self, "info", "ready in %.2f s", self.env.now() - self.opened_at)
					status(self, "Connected")
					idle_timer(self)
					pump(self)
				end)
			end
		elseif name then
			log(self, "warn", "channel %s refused (result %s)", name, tostring(m.body.result))
			if name == "SystemInput" then self:close("the console refused the input channel", true) end
		end
	elseif t == "ConsoleStatus" then
		local cs = MediaState.parse_console_status(m.body)
		self.last_console_status = cs
		self.focus_title = cs.focus_title and cs.focus_title.title_id or nil
		if self.env.on_console_status then self.env.on_console_status(cs) end
	elseif t == "MediaState" then
		local ms = MediaState.parse_media_state(m.body, self.env.now())
		self.last_media_state = ms
		self.media_title = (ms.title_id and ms.title_id ~= 0) and ms.title_id or nil
		if self.env.on_media_state then self.env.on_media_state(ms) end
	elseif t == "MediaControllerRemoved" then
		self.media_title = nil
		self.last_media_state = MediaState.empty()
		if self.env.on_media_removed then self.env.on_media_removed() end
	elseif t == "SystemTextConfiguration" then
		self.text_input:on_config(m.body)
	elseif t == "SystemTextInput" then
		self.text_input:on_input(m.body)
	elseif t == "SystemTextAck" then
		self.text_input:on_ack(m.body)
	elseif t == "SystemTextDone" then
		self.text_input:on_done(m.body)
	elseif t == "Disconnect" then
		log(self, "info", "the console closed the session (reason %s)", tostring(m.body.reason))
		self:close("closed by the console", false)
	end
end

function R:received(data)
	if self.state == "closed" or not self.ctx then return end
	local m, err = self.sg.decode(self.ctx, data)
	if not m then
		self.stats.bad_rx = self.stats.bad_rx + 1
		log(self, "debug", "datagram ignored: %s", tostring(err))
		return
	end

	-- Security hardening: never refresh dead-session timer on unauthenticated header-only packets,
	-- but still ack valid empty-payload console messages (e.g. MediaControllerRemoved) so rx_contig
	-- and the console's retransmit window do not stall.
	if m.authenticated == false then
		self.stats.unauth_rx = self.stats.unauth_rx + 1
		if m.kind == "message"
			and m.src == 0
			and self.participant ~= nil
			and m.tgt == self.participant
			and (m.plen == nil or m.plen == 0) then
			if is_dup_rx(self, m.seq) then
				self.stats.dup_rx = self.stats.dup_rx + 1
				if m.need_ack then ack(self, m.seq) end
			elseif type(m.seq) == "number" and m.seq > self.rx_contig and m.seq <= self.rx_contig + 32 then
				if m.need_ack then ack(self, m.seq) end
				note_rx(self, m.seq)
				if m.type == "MediaControllerRemoved" and self.media_title ~= nil then
					dispatch_body(self, m)
				else
					log(self, "debug", "header-only console message acked (type=%s seq=%d)", tostring(m.type), m.seq)
				end
			else
				log(self, "debug", "unauthenticated header-only datagram out of window (type=%s)", tostring(m.type))
			end
		else
			log(self, "debug", "unauthenticated header-only datagram ignored (type=%s)", tostring(m.type))
		end
		return
	end

	self.last_rx = self.env.now()
	self.stats.rx = self.stats.rx + 1

	if m.kind == "connect_response" then
		if self.state ~= "connecting" then return end
		cancel_timer(self, "connect")
		if m.connect_result ~= 0 then
			self.state, self.ctx = "closed", nil
			local reason = CONNECT_RESULTS[m.connect_result] or ("error " .. tostring(m.connect_result))
			if (m.connect_result == 3 or m.connect_result == 9) and not self.used_auth and self.env.auth_creds then
				log(self, "info", "anonymous connect refused (%s); retrying authenticated", reason)
				self.force_auth = true
				self.attempt = 0
				attempt(self)
				return
			end
			if m.connect_result == 3 or m.connect_result == 6 or m.connect_result == 9 then
				if self.env.on_auth_required then
					self.env.on_auth_required(m.connect_result, reason)
				end
			end
			return fail(self, "connect refused (result " .. tostring(m.connect_result) .. ")")
		end
		self.participant, self.state = m.participant_id, "joining"
		self.opened_at = self.opened_at or self.env.now()
		self.join_seq = send_msg(self, "LocalJoin", self.sg.ANDROID_JOIN, { need_ack = true })
		heartbeat(self)
		timer(self, "join", R.JOIN_WAIT, function()
			self:close(nil, true)
			retry_or_fail(self, "the console did not open the input channel")
		end)
	elseif m.kind == "message" then
		if self.participant ~= nil and m.tgt ~= 0 and m.tgt ~= self.participant then
			log(self, "debug", "message for participant %s ignored (ours %s)", tostring(m.tgt), tostring(self.participant))
			return
		end
		-- Duplicate / replay suppression: re-ack if requested, never reprocess body.
		if is_dup_rx(self, m.seq) then
			self.stats.dup_rx = self.stats.dup_rx + 1
			if m.need_ack then ack(self, m.seq) end
			return
		end
		if m.need_ack then ack(self, m.seq) end -- before note_rx: watermark excludes this message
		note_rx(self, m.seq)
		if m.is_fragment then
			local whole, rerr = self.sg.reassemble(self.frags, m, self.env.now())
			if rerr then log(self, "debug", "fragment dropped: %s", tostring(rerr)) end
			if whole then dispatch_body(self, whole) end
			return
		end
		dispatch_body(self, m)
	end
end

function R:close(why, send_disconnect)
	if self.state == "closed" and not self.ctx then
		cancel_all(self)
		return
	end
	if send_disconnect and self.participant and self.ctx then
		pcall(send_msg, self, "Disconnect", { reason = R.DISCONNECT_APPCLOSE, error_code = 0 })
	end
	self.gen = self.gen + 1
	cancel_all(self)
	self.state, self.ctx, self.participant, self.pressing, self.opened_at = "closed", nil, nil, false, nil
	self.pending = {}
	self.frags = {}
	self.channels = {}
	self.text_input:reset()
	if why then
		log(self, "info", "session closed: %s", why)
		if why == "idle" then
			status(self, "Idle")
		else
			self.queue = {}
			status(self, "Closed: " .. why)
		end
	end
end

function R:on_power(state)
	if state == "asleep" and self.state ~= "closed" then
		self:close("the console went to sleep", true)
	elseif state == "awake" and self.keep_open and self.state == "closed" then
		if self.env.ready() and self.env.pubkey() then
			self:open()
		end
	end
end

return R
