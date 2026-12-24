-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: updated module paths to src/xbox_driver and added SystemMedia, SystemText, ConsoleStatus active-title, PowerOff, and heartbeat/auth fallback tests.
--
-- xbox/remote.lua's session policy, against a stub protocol layer and a scripted console, on the
-- virtual clock. The bytes are sg.lua's job (sg_spec.lua); the live UDP run against the fake console
-- is remote_fake_console_spec.lua.
package.path = "src/xbox_driver/?.lua;tests/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Remote = require("xbox.remote")

-- The stub sg: datagrams are the message tables themselves.
local function stub_sg()
	return {
		CHANNEL_CORE = "core",
		BUTTONS = { Clear = 0, Nexu = 2, Menu = 4, View = 8, PadA = 16, PadB = 32, DPadUp = 256,
			DPadDown = 512, DPadLeft = 1024, DPadRight = 2048, LeftShoulder = 4096, RightShoulder = 8192 },
		SERVICES = { SystemInput = "u-in", SystemMedia = "u-media", SystemText = "u-text",
			SystemInputTVRemote = "u-tv", SystemBroadcast = "u-broadcast" },
		ANDROID_JOIN = { device_type = 8 },
		MEDIA = { Play = 2, Pause = 4, NextTrack = 64 },
		crypto_new = function(pub) assert(#pub == 65) return { pub = pub } end,
		connect_request = function(ctx, uuid, num, iv) return { { connect_request = true, uuid = uuid, num = num } } end,
		encode = function(ctx, m) return m end,
		decode = function(ctx, d) return d end,
	}
end

local function setup(opts)
	opts = opts or {}
	local env = fake.new()
	local c = { sent = {}, pads = {}, connects = 0, awake = true, silent = opts.silent, mute_acks = opts.mute_acks,
		focus = opts.focus,
		rx_seq = 0, statuses = {} }
	env.ready = function() return true end
	env.awake = function() return c.awake end
	env.pubkey = function() return string.rep("k", 65) end
	local n = 0
	env.random = function(k) n = n + 1 return string.rep(string.char(n % 256), k) end
	env.status = function(text) c.statuses[#c.statuses + 1] = text end
	local r = Remote.new(env, stub_sg())
	local function reply(m) env.after(0.005, function() r:received(m) end) end
	function c.msg(type_, body, need_ack)
		c.rx_seq = c.rx_seq + 1
		return { kind = "message", seq = c.rx_seq, src = 0, tgt = 31, channel = "core", need_ack = need_ack or false,
			type = type_, body = body }
	end
	env.send = function(d)
		d.t = env.t
		c.sent[#c.sent + 1] = d
		if c.silent then return end
		if d.connect_request then
			c.connects = c.connects + 1
			reply({ kind = "connect_response", connect_result = 0, participant_id = 31, pairing_state = 0 })
			return
		end
		if d.need_ack and not c.mute_acks then
			reply(c.msg("Ack", { low_watermark = 0, processed_list = { d.seq }, rejected_list = {} }))
		end
		if d.type == "LocalJoin" and c.focus then
			-- as the console: ConsoleStatus right after the join (the capture, and 2026-12-09 live)
			reply(c.msg("ConsoleStatus", { active_titles = { { title_id = 0x1111, has_focus = false },
				{ title_id = c.focus, has_focus = true } } }, true))
		end
		if d.type == "StartChannelRequest" then
			reply(c.msg("StartChannelResponse", { channel_request_id = d.body.channel_request_id,
				target_channel_id = 147 + d.body.channel_request_id, result = 0 }, true))
		elseif d.type == "Gamepad" then
			c.pads[#c.pads + 1] = { t = env.t, buttons = d.body.buttons, channel = d.channel,
				ts = d.body.timestamp, need_ack = d.need_ack }
		end
	end
	function c.of(type_)
		local out = {}
		for _, d in ipairs(c.sent) do if d.type == type_ then out[#out + 1] = d end end
		return out
	end
	return env, r, c
end

describe("remote session", function()
	-- Most specs check the session without the console's settle delay; one spec covers it.
	before_each(function() Remote.IDLE = 60 Remote.SETTLE = 0 end)
	after_each(function() Remote.SETTLE = 1 end)

	it("waits for all four channels and then SETTLE before the first key (the console drops a sooner one)", function()
		local env, r, c = setup()
		Remote.SETTLE = 1
		r:press("DPadRight")
		env.run(0.9)
		assert.equals(0, #c.pads)
		assert.equals("settling", r.state)
		env.run(0.5)
		assert.equals(2, #c.pads)
		local last_scr = 0
		for _, d in ipairs(c.of("StartChannelRequest")) do last_scr = math.max(last_scr, d.t) end
		assert.is_true(c.pads[1].t - last_scr >= 1 - 1e-6)
		-- later keys in the same session go at once
		local t = env.t
		r:press("DPadLeft")
		env.run(0.05)
		assert.equals(3, #c.pads)
		assert.near(t, c.pads[3].t, 1e-6)
	end)

	it("ignores keys while the console is asleep, and sends nothing", function()
		local env, r, c = setup()
		c.awake = false
		assert.is_false(r:press("DPadRight"))
		env.run(5)
		assert.equals(0, #c.sent)
	end)

	it("connects on the first key, opens the four official channels and never SystemBroadcast", function()
		local env, r, c = setup()
		assert.is_true(r:press("DPadRight"))
		env.run(1)
		assert.equals(1, c.connects)
		assert.equals(1, #c.of("LocalJoin"))
		local services = {}
		for _, d in ipairs(c.of("StartChannelRequest")) do services[#services + 1] = d.body.service end
		assert.same({ "u-in", "u-media", "u-text", "u-tv" }, services)
		assert.equals("ready", r.state)
	end)

	it("sends the key as the button, then Clear 0.1 s later, on the input channel, timestamp 0, no ack", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(1)
		assert.equals(2, #c.pads)
		assert.equals(2048, c.pads[1].buttons)
		assert.equals(0, c.pads[2].buttons)
		assert.near(0.1, c.pads[2].t - c.pads[1].t, 1e-6)
		for _, p in ipairs(c.pads) do
			assert.equals(148, p.channel) -- request 1 is SystemInput, answered with 147 + 1
			assert.equals(0, p.ts)
			assert.is_false(p.need_ack)
		end
	end)

	it("delivers keys pressed while connecting in order, one press at a time", function()
		local env, r, c = setup()
		r:press("DPadRight") r:press("DPadLeft") r:press("PadA")
		env.run(2)
		local downs = {}
		for _, p in ipairs(c.pads) do if p.buttons ~= 0 then downs[#downs + 1] = p.buttons end end
		assert.same({ 2048, 1024, 16 }, downs)
		assert.equals(6, #c.pads)
		assert.equals(1, c.connects)
	end)

	it("never resends a ConnectRequest: one per attempt, two attempts, then Unavailable", function()
		local env, r, c = setup({ silent = true })
		r:press("DPadRight")
		env.run(60)
		local reqs = {}
		for _, d in ipairs(c.sent) do if d.connect_request then reqs[#reqs + 1] = d end end
		assert.equals(2, #reqs)
		assert.near(Remote.CONNECT_WAIT + Remote.RETRY_GAP, reqs[2].t - reqs[1].t, 1e-6)
		assert.are_not.equal(reqs[1].uuid, reqs[2].uuid) -- the second attempt is a new connect
		assert.equals("closed", r.state)
		assert.truthy(c.statuses[#c.statuses]:find("Unavailable", 1, true))
		assert.equals(0, #r.queue)
	end)

	it("closes after the idle time with Disconnect AppClose", function()
		local env, r, c = setup()
		Remote.IDLE = 20
		r:press("DPadRight")
		env.run(19)
		assert.equals(0, #c.of("Disconnect"))
		env.run(2)
		local d = c.of("Disconnect")
		assert.equals(1, #d)
		assert.equals(4, d[1].body.reason)
		assert.equals("closed", r.state)
	end)

	it("closes at once when the console goes to sleep, so the session cannot hold it awake", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(1)
		r:on_power("asleep")
		assert.equals(1, #c.of("Disconnect"))
		assert.equals("closed", r.state)
	end)

	it("sends a heartbeat every 3 s that asks for an ack", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(10)
		local beats = {}
		for _, d in ipairs(c.of("Ack")) do
			if d.need_ack and #d.body.processed_list == 0 then beats[#beats + 1] = d end
		end
		assert.is_true(#beats >= 3)
		assert.near(3, beats[2].t - beats[1].t, 1e-6)
	end)

	it("acks each message that asks, with the low watermark below it (the official app)", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(1)
		for _, d in ipairs(c.of("Ack")) do
			if #d.body.processed_list == 1 then
				assert.equals(d.body.processed_list[1] - 1, d.body.low_watermark)
			end
		end
	end)

	it("treats a silent console as gone after 10 s and closes", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(1)
		c.silent = true
		env.run(15)
		assert.equals("closed", r.state)
	end)

	it("resends an unacknowledged message with the same sequence number, then gives up", function()
		local env, r, c = setup({ mute_acks = true })
		r:press("DPadRight")
		env.run(6)
		local joins = c.of("LocalJoin")
		assert.equals(1 + Remote.RESENDS, #joins)
		for _, j in ipairs(joins) do assert.equals(joins[1].seq, j.seq) end
		assert.equals("closed", r.state)
	end)

	it("ends the session without a Disconnect of its own when the console sends one", function()
		local env, r, c = setup()
		r:press("DPadRight")
		env.run(1)
		r:received(c.msg("Disconnect", { reason = 4, error_code = 0 }))
		assert.equals("closed", r.state)
		assert.equals(0, #c.of("Disconnect"))
	end)

	it("caps the queue", function()
		local _, r = setup({ silent = true })
		for _ = 1, Remote.QUEUE_MAX do assert.is_true(r:press("DPadRight")) end
		assert.is_false(r:press("DPadRight"))
	end)

	it("reports a failed key exchange and stays usable (crypto_new returns nil, err)", function()
		local env, r, c = setup()
		r.sg.crypto_new = function() return nil, "bad key" end
		r:press("DPadRight")
		env.run(30)
		assert.equals("closed", r.state)
		assert.truthy(c.statuses[#c.statuses]:find("key exchange failed (bad key)", 1, true))
		r.sg.crypto_new = function(pub) return { pub = pub } end
		r:press("DPadLeft")
		env.run(1)
		assert.equals("ready", r.state)
	end)

	it("a key pressed during the retry gap waits for the scheduled attempt", function()
		local env, r, c = setup({ silent = true })
		r:press("DPadRight")
		env.run(Remote.CONNECT_WAIT + 0.5)
		assert.equals("retrying", r.state)
		r:press("DPadLeft")
		env.run(60)
		local reqs = 0
		for _, d in ipairs(c.sent) do if d.connect_request then reqs = reqs + 1 end end
		assert.equals(2, reqs)
	end)

	it("gives up on a session whose input channel never opens, with Disconnect, and retries once", function()
		local env, r, c = setup()
		local send = env.send
		env.send = function(d)
			if d.type == "StartChannelRequest" then -- acked, but the response is lost
				d.t = env.t
				c.sent[#c.sent + 1] = d
				env.after(0.005, function() r:received(c.msg("Ack", { low_watermark = 0, processed_list = { d.seq }, rejected_list = {} })) end)
				return
			end
			send(d)
		end
		r:press("DPadRight")
		env.run(30)
		assert.equals(2, c.connects)
		assert.equals(2, #c.of("Disconnect"))
		assert.equals("closed", r.state)
		assert.truthy(c.statuses[#c.statuses]:find("did not open the input channel", 1, true))
	end)

	it("reconnects on the next key after an idle close", function()
		local env, r, c = setup()
		Remote.IDLE = 10
		r:press("DPadRight")
		env.run(12)
		assert.equals("closed", r.state)
		r:press("DPadLeft")
		env.run(1)
		assert.equals(2, c.connects)
		assert.equals(1024, c.pads[#c.pads - 1].buttons)
	end)
	describe("media commands", function()
		it("sends a transport command on the SystemMedia channel to the focused title, acked", function()
			local env, r, c = setup({ focus = 0x6cdac599 })
			assert.is_true(r:media("Pause"))
			env.run(1)
			local mc = c.of("MediaCommand")
			assert.equals(1, #mc)
			assert.equals(0x6cdac599, mc[1].body.title_id)
			assert.equals(4, mc[1].body.command)
			assert.equals(149, mc[1].channel) -- SystemMedia, the second channel opened
			assert.is_true(mc[1].need_ack)
			r:media("Play")
			env.run(0.2)
			mc = c.of("MediaCommand")
			assert.equals(2, #mc)
			assert.is_true(mc[2].body.request_id > mc[1].body.request_id)
			assert.equals(0, #c.pads)
		end)

		it("prefers the title in MediaState, and falls back to the focus when that app goes away", function()
			local env, r, c = setup({ focus = 0xAAAA })
			r:press("DPadRight")
			env.run(1)
			r:received(c.msg("MediaState", { title_id = 0xBBBB }, true))
			r:media("Pause")
			env.run(0.2)
			assert.equals(0xBBBB, c.of("MediaCommand")[1].body.title_id)
			r:received(c.msg("MediaControllerRemoved", { raw = "" }, true))
			r:media("Play")
			env.run(0.2)
			assert.equals(0xAAAA, c.of("MediaCommand")[2].body.title_id)
		end)

		it("drops a media command when no app has focus, and the keys after it still go", function()
			local env, r, c = setup()
			r:media("Pause")
			r:press("DPadRight")
			env.run(1)
			assert.equals(0, #c.of("MediaCommand"))
			assert.equals(2, #c.pads)
		end)

		it("keeps keys and media commands in the order pressed", function()
			local env, r, c = setup({ focus = 0x42 })
			r:press("DPadRight")
			r:media("Pause")
			r:press("DPadLeft")
			env.run(2)
			local order = {}
			for _, d in ipairs(c.sent) do
				if d.type == "MediaCommand" then order[#order + 1] = "media"
				elseif d.type == "Gamepad" and d.body.buttons ~= 0 then order[#order + 1] = d.body.buttons end
			end
			assert.same({ 2048, "media", 1024 }, order)
		end)

		it("refuses an unknown media command and sends nothing", function()
			local env, r, c = setup({ focus = 0x42 })
			assert.is_false(r:media("Eject"))
			env.run(1)
			assert.equals(0, #c.sent)
		end)
	end)

	describe("v2.0 remote extensions", function()
		it("maps logical button names including Series X View/Menu swap and LT/RT triggers", function()
			local env, r, c = setup()
			assert.is_true(r:press("View"))
			assert.is_true(r:press("Menu"))
			assert.is_true(r:press("A"))
			assert.is_true(r:press("Xbox"))
			env.run(2)
			local downs = {}
			for _, p in ipairs(c.pads) do if p.buttons ~= 0 then downs[#downs + 1] = p.buttons end end
			-- Contract §4.2: View -> Menu(4), Menu -> View(8), A -> PadA(16), Xbox -> Nexu(2)
			assert.same({ 4, 8, 16, 2 }, downs)
		end)

		it("suppresses idle close when set_keep_open(true) is enabled", function()
			local env, r, c = setup()
			Remote.IDLE = 10
			r:set_keep_open(true)
			r:press("A")
			env.run(25)
			assert.equals("ready", r.state)
			assert.equals(0, #c.of("Disconnect"))
			r:set_keep_open(false)
			env.run(12)
			assert.equals("closed", r.state)
		end)

		it("sends PowerOff on Core channel when ready", function()
			local env, r, c = setup()
			r:press("A")
			env.run(1)
			assert.is_true(r:power_off("FD00112233445566"))
			local po = c.of("PowerOff")
			assert.equals(1, #po)
			assert.equals("FD00112233445566", po[1].body.live_id)
		end)

		it("clears pending messages via Ack low_watermark and rejected_list without false teardown", function()
			local env, r, c = setup({ focus = 0x42 })
			r:press("A")
			env.run(1)
			assert.equals("ready", r.state)
			local orig_send = env.send
			local media_seq
			env.send = function(d)
				if d.type == "MediaCommand" then
					media_seq = d.seq
					c.sent[#c.sent + 1] = d
					return
				end
				orig_send(d)
			end
			assert.is_true(r:media("Pause"))
			env.run(0.2)
			assert.is_truthy(r.pending[media_seq])
			-- Confirm via low_watermark only (empty processed_list)
			r:received(c.msg("Ack", { low_watermark = media_seq, processed_list = {}, rejected_list = {} }))
			assert.is_nil(r.pending[media_seq])
			assert.equals("ready", r.state)
		end)

		it("does not track heartbeat Acks in pending and keeps session alive while last_rx is fresh", function()
			local env, r, c = setup()
			r:set_keep_open(true)
			r:press("A")
			env.run(1)
			assert.equals("ready", r.state)
			-- Advance past heartbeat interval; heartbeat Ack must not enter r.pending
			env.run(Remote.HEARTBEAT + 0.5)
			for _, p in pairs(r.pending) do
				assert.are_not.equal("Ack", p.type)
			end
			assert.equals("ready", r.state)
		end)

		it("acks valid empty-payload console messages and advances rx_contig without refreshing last_rx", function()
			local env, r, c = setup({ focus = 0xAAAA })
			r:press("A")
			env.run(1)
			r:received(c.msg("MediaState", { title_id = 0xBBBB }, true))
			local prev_rx_time = r.last_rx
			local prev_contig = r.rx_contig
			env.t = env.t + 1
			r:received({
				kind = "message",
				authenticated = false,
				plen = 0,
				src = 0,
				tgt = r.participant,
				seq = prev_contig + 1,
				need_ack = true,
				type = "MediaControllerRemoved",
				body = { raw = "" },
			})
			assert.equals(prev_contig + 1, r.rx_contig)
			assert.equals(prev_rx_time, r.last_rx)
			assert.is_nil(r.media_title)
		end)
	end)
end)
