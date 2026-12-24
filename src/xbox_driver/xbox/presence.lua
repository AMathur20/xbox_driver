-- Local awake/asleep detection, SmartGlass discovery parsing, and local 0xDD02 wake burst.
-- Pure Lua 5.1: zero direct C4 calls.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0). Modified to add PowerOn (0xDD02)
-- packet generation & wake burst, full discovery_info parsing (flags, accepts_anonymous,
-- accepts_authenticated, uuid), and cached last_info exposure.
--
-- env: now(), after(sec, fn) -> cancel(), send(bytes), ready(), live_id(), log(level, fmt, ...)

local sg = require("xbox.sg")

local Pr = {}
Pr.__index = Pr

Pr.TRIES = 3
Pr.GAP = 0.5
Pr.WAKE_COUNT = 5
Pr.WAKE_GAP = 0.2

-- Unencrypted SmartGlass Discovery Request (0xDD00).
function Pr.request()
	local payload = string.char(0, 0, 0, 0, 0, 8, 0, 0, 0, 2)
	return string.char(0xDD, 0x00, 0, #payload, 0, 0) .. payload
end

-- Unencrypted SmartGlass PowerOn packet (0xDD02).
function Pr.power_on_packet(live_id)
	return sg.power_on(live_id)
end

-- True when data is a Discovery Response naming this console's Live ID.
function Pr.is_answer(data, live_id)
	return type(data) == "string" and #data > 6 and data:byte(1) == 0xDD and data:byte(2) == 0x01
		and live_id ~= nil and data:find(live_id, 1, true) ~= nil
end

-- Parse a Discovery Response (0xDD01) without requiring openssl. Never raises.
-- Returns { live_id, name, flags, accepts_anonymous, accepts_authenticated, uuid } or nil.
function Pr.discovery_info(data)
	if type(data) ~= "string" or #data < 16 or #data > 2048
		or data:byte(1) ~= 0xDD or data:byte(2) ~= 0x01 then
		return nil
	end
	local function u16(at)
		local a, b = data:byte(at, at + 1)
		return a and b and a * 256 + b or nil
	end
	local function u32(at)
		local a, b, c, d = data:byte(at, at + 3)
		if not d then return nil end
		return a * 16777216 + b * 65536 + c * 256 + d
	end
	local flags = u32(7)
	if not flags then return nil end
	local off = 13
	local nlen = u16(off)
	if not nlen or off + 2 + nlen > #data then return nil end
	local name = data:sub(off + 2, off + 1 + nlen)
	off = off + 2 + nlen + 1
	local ulen = u16(off)
	if not ulen or off + 2 + ulen > #data then return nil end
	local uuid = data:sub(off + 2, off + 1 + ulen)
	off = off + 2 + ulen + 1 + 4
	local clen = u16(off)
	if not clen or off + 1 + clen > #data then return nil end
	local der = data:sub(off + 2, off + 1 + clen)
	local cn, i = nil, 1
	while true do
		local j = der:find("\6\3\85\4\3", i, true) -- OID 2.5.4.3, commonName
		if not j then break end
		local tag, n = der:byte(j + 5, j + 6)
		if (tag == 0x0C or tag == 0x13 or tag == 0x16) and n and n < 0x80 then
			cn = der:sub(j + 7, j + 6 + n)
		end
		i = j + 5
	end
	if not cn then return nil end
	cn = cn:upper()
	if #cn ~= 16 or not cn:match("^%x+$") then return nil end
	name = name:gsub("[%z\1-\31\127]", ""):sub(1, 64)
	uuid = uuid:gsub("[%z\1-\31\127]", ""):sub(1, 64)
	return {
		live_id = cn,
		name = name,
		flags = flags,
		-- OpenXbox PrimaryDeviceFlag: 0x02 AllowAuthenticatedUsers, 0x04 AllowAnonymousUsers
		accepts_authenticated = (math.floor(flags / 2) % 2) == 1,
		accepts_anonymous = (math.floor(flags / 4) % 2) == 1,
		uuid = uuid,
	}
end

-- Backwards-compatible identity extractor: returns live_id, name or nil.
function Pr.identity(data)
	local info = Pr.discovery_info(data)
	if not info then return nil end
	return info.live_id, info.name
end

function Pr.new(env)
	return setmetatable({
		env = env,
		state = nil,
		checking = nil,
		gen = 0,
		last_info = nil,
		wake_timers = {},
	}, Pr)
end

local function finish(self, c, state)
	if self.checking ~= c then return end
	self.checking = nil
	if c.cancel then c.cancel() c.cancel = nil end
	self.state = state
	self.at = self.env.now()
	for _, cb in ipairs(c.cbs) do cb(state) end
	if self.listener then self.listener(state) end
end

function Pr:check(cb)
	if self.checking then
		self.checking.cbs[#self.checking.cbs + 1] = cb
		return
	end
	self.gen = self.gen + 1
	local c = { gen = self.gen, tries = 0, cbs = { cb } }
	self.checking = c
	if not self.env.live_id() or not self.env.ready() then return finish(self, c, "unknown") end
	self:probe(c)
end

function Pr:probe(c)
	c.tries = c.tries + 1
	self.env.send(Pr.request())
	c.cancel = self.env.after(Pr.GAP, function()
		c.cancel = nil
		if self.checking ~= c then return end
		if c.tries >= Pr.TRIES then return finish(self, c, "asleep") end
		self:probe(c)
	end)
end

-- Send 5x 0xDD02 wake burst spaced 200ms apart on unicast AND broadcast (255.255.255.255:5050)
-- so an expired ARP entry (EHOSTDOWN) on unicast does not drop all wake packets.
function Pr:wake_local(live_id, send_broadcast_fn)
	local id = live_id or self.env.live_id()
	local pkt = Pr.power_on_packet(id)
	if not pkt then return false end
	for _, cancel in ipairs(self.wake_timers) do cancel() end
	self.wake_timers = {}
	local bcast_fn = type(send_broadcast_fn) == "function" and send_broadcast_fn
		or (type(self.env.send_broadcast) == "function" and self.env.send_broadcast or nil)
	local unicast_err_logged = false
	local function pulse()
		if self.env.ready() then
			local ok, err = pcall(self.env.send, pkt)
			if not ok and not unicast_err_logged then
				unicast_err_logged = true
				if self.env.log then
					self.env.log("debug", "presence: unicast 0xDD02 wake send failed (%s); broadcast fallback %s",
						tostring(err), bcast_fn and "active" or "not configured")
				end
			end
		end
		if bcast_fn then pcall(bcast_fn, pkt) end
	end
	pulse()
	for k = 1, Pr.WAKE_COUNT - 1 do
		local cancel = self.env.after(k * Pr.WAKE_GAP, pulse)
		if cancel then self.wake_timers[#self.wake_timers + 1] = cancel end
	end
	return true
end

function Pr:received(data)
	local c = self.checking
	if Pr.is_answer(data, self.env.live_id()) then
		local info = Pr.discovery_info(data)
		if info then self.last_info = info end
		if c then
			finish(self, c, "awake")
		else
			self.state, self.at = "awake", self.env.now()
		end
	elseif type(data) == "string" and #data > 6 and data:byte(1) == 0xDD and data:byte(2) == 0x01 then
		self.env.log("warn",
			"a console answered at this address with another Live ID: check the IP Address and Live ID properties")
		if c then finish(self, c, "mismatch") end
	end
end

return Pr
