-- Finding consoles on the controller's network: broadcast SmartGlass discovery (UDP 5050),
-- SSDP DIAL M-SEARCH (239.255.255.250:1900), and unicast candidate verification.
-- Pure Lua 5.1: zero direct C4 calls.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0). Modified to include flags and
-- accepts_anonymous in discovery results and add finder:discover_all(done).

local Presence = require("xbox.presence")

local F = {}
F.__index = F

F.SSDP = 6002
F.PROBE = 6003
F.BROADCAST = "255.255.255.255"
F.GROUP = "239.255.255.250"
F.SG_PORT = 5050
F.SSDP_PORT = 1900
F.BROADCAST_WAIT = 1
F.SSDP_WAIT = 2
F.CONNECT_WAIT = 1.5
F.PROBE_GAP = 0.5
F.PROBE_TRIES = 3
F.BROADCAST_TRIES = 3
F.NOT_CONSOLE_STRIKES = 2
F.MAX_CANDIDATES = 16
F.NOT_CONSOLE_TTL = 600
F.ST = "urn:dial-multiscreen-org:service:dial:1"

function F.msearch()
	return "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: "
		.. F.ST .. "\r\n\r\n"
end

function F.usable(ip)
	if type(ip) ~= "string" then return false end
	local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	if not (a and b and c and d) or a > 255 or b > 255 or c > 255 or d > 255 or d == 0 or d == 255 then
		return false
	end
	return a == 10 or (a == 172 and b >= 16 and b <= 31) or (a == 192 and b == 168) or (a == 169 and b == 254)
end

function F.location_ip(data)
	if type(data) ~= "string" or #data > 4096 or not data:match("^HTTP/1%.[01] 200") then return nil end
	for line in data:gmatch("[^\r\n]+") do
		local value = line:match("^[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]%s*:%s*(%S+)")
		if value then
			local ip = value:match("^[Hh][Tt][Tt][Pp][Ss]?://(%d+%.%d+%.%d+%.%d+)[:/]")
			return F.usable(ip) and ip or nil
		end
	end
	return nil
end

function F.new(env)
	return setmetatable({ env = env, conn = {}, queue = {}, job = nil, not_console = {} }, F)
end

function F:open(binding, address, port, cb)
	local c = self.conn[binding]
	if c and c.address == address and c.online then return cb(true) end
	if c and c.address then pcall(self.env.net.disconnect, binding, c.port) end
	c = { address = address, port = port, online = false }
	self.conn[binding] = c
	c.waiting = cb
	c.cancel = self.env.after(F.CONNECT_WAIT, function()
		c.cancel = nil
		local w = c.waiting
		c.waiting = nil
		if w then
			self.env.log("debug", "finder: binding %d to %s not ONLINE after %.1f s, sending anyway",
				binding, address, F.CONNECT_WAIT)
			w(true)
		end
	end)
	self.env.net.create(binding, address)
	self.env.net.connect(binding, port)
end

function F:status(binding, status)
	local c = self.conn[binding]
	if binding ~= F.SSDP and binding ~= F.PROBE then return false end
	if not c then return true end
	c.online = status == "ONLINE"
	if c.online and c.waiting then
		local w = c.waiting
		c.waiting = nil
		if c.cancel then c.cancel() c.cancel = nil end
		w(true)
	end
	return true
end

function F:send(binding, data)
	local c = self.conn[binding]
	if c then self.env.net.send(binding, c.port, data) end
end

function F:received(binding, data)
	if binding ~= F.SSDP and binding ~= F.PROBE then return false end
	local job = self.job
	if not job then return true end
	if binding == F.SSDP and job.kind == "locate" and job.collecting then
		local ip = F.location_ip(data)
		if ip and not job.seen[ip] and #job.candidates < F.MAX_CANDIDATES then
			job.seen[ip] = true
			job.candidates[#job.candidates + 1] = ip
		end
	elseif binding == F.PROBE then
		local info = Presence.discovery_info(data)
		if info and job.kind == "where" and job.collecting and not job.ids[info.live_id] then
			job.ids[info.live_id] = true
			job.found[#job.found + 1] = {
				live_id = info.live_id,
				name = info.name,
				flags = info.flags,
				accepts_anonymous = info.accepts_anonymous,
			}
		elseif info and job.kind == "locate" and job.probing and not job.probing.answer then
			job.probing.answer = {
				ip = job.probing.ip,
				live_id = info.live_id,
				name = info.name,
				flags = info.flags,
				accepts_anonymous = info.accepts_anonymous,
			}
		end
	end
	return true
end

function F:busy() return self.job ~= nil end

function F:close()
	for binding, c in pairs(self.conn) do
		if c.cancel then c.cancel() end
		pcall(self.env.net.disconnect, binding, c.port)
	end
	self.conn, self.queue, self.job = {}, {}, nil
end

local function run_next(self)
	if self.job or #self.queue == 0 then return end
	local job = table.remove(self.queue, 1)
	self.job = job
	job.start(self, job)
end

local function finish(self, job, result)
	if self.job ~= job then return end
	self.job = nil
	self.env.after(0, function()
		for _, cb in ipairs(job.cbs) do cb(result) end
		run_next(self)
	end)
end

local function enqueue(self, kind, done, start)
	for _, j in ipairs(self.queue) do
		if j.kind == kind then
			j.cbs[#j.cbs + 1] = done
			return
		end
	end
	if self.job and self.job.kind == kind then
		self.job.cbs[#self.job.cbs + 1] = done
		return
	end
	self.queue[#self.queue + 1] = { kind = kind, cbs = { done }, start = start }
	run_next(self)
end

local function start_where(self, job)
	job.found, job.ids = {}, {}
	self:open(F.PROBE, F.BROADCAST, F.SG_PORT, function(ok)
		if not ok then
			self.env.log("debug", "finder: the broadcast connection did not come online")
			return finish(self, job, {})
		end
		job.collecting = true
		for k = 0, F.BROADCAST_TRIES - 1 do
			self.env.after(k * F.BROADCAST_WAIT / F.BROADCAST_TRIES, function()
				if job.collecting then self:send(F.PROBE, Presence.request()) end
			end)
		end
		self.env.after(F.BROADCAST_WAIT, function()
			job.collecting = false
			finish(self, job, job.found)
		end)
	end)
end

function F:where(done) enqueue(self, "where", done, start_where) end

local function probe_candidates(self, job, i)
	local now = self.env.now()
	local function skipped(ip)
		local nc = self.not_console[ip]
		return nc and (nc.till or 0) > now
	end
	while job.candidates[i] and skipped(job.candidates[i]) do i = i + 1 end
	local ip = job.candidates[i]
	if not ip then
		job.probing = nil
		return finish(self, job, job.answers)
	end
	local p = { ip = ip, tries = 0 }
	job.probing = p
	self:open(F.PROBE, ip, F.SG_PORT, function(ok)
		if not ok then return probe_candidates(self, job, i + 1) end
		local function try()
			if p.answer then
				self.not_console[ip] = nil
				job.answers[#job.answers + 1] = p.answer
				return probe_candidates(self, job, i + 1)
			end
			if p.tries >= F.PROBE_TRIES then
				local nc = self.not_console[ip] or { strikes = 0 }
				nc.strikes = nc.strikes + 1
				if nc.strikes >= F.NOT_CONSOLE_STRIKES then nc.till = self.env.now() + F.NOT_CONSOLE_TTL end
				self.not_console[ip] = nc
				return probe_candidates(self, job, i + 1)
			end
			p.tries = p.tries + 1
			self:send(F.PROBE, Presence.request())
			self.env.after(F.PROBE_GAP, try)
		end
		try()
	end)
end

local function start_locate(self, job)
	job.candidates, job.seen, job.answers = {}, {}, {}
	self:open(F.SSDP, F.GROUP, F.SSDP_PORT, function(ok)
		if not ok then
			self.env.log("debug", "finder: the SSDP connection did not come online")
			return finish(self, job, {})
		end
		job.collecting = true
		self:send(F.SSDP, F.msearch())
		self.env.after(F.SSDP_WAIT, function()
			job.collecting = false
			self.env.log("debug", "finder: %d DIAL server(s) answered", #job.candidates)
			probe_candidates(self, job, 1)
		end)
	end)
end

function F:locate(done) enqueue(self, "locate", done, start_locate) end

-- Run locate (SSDP + unicast probe) and fall back/merge with broadcast where so Discover Consoles
-- reports every reachable console with its IP (when DIAL answered) or Live ID/name.
function F:discover_all(done)
	self:locate(function(located)
		local merged, seen = {}, {}
		for _, c in ipairs(located or {}) do
			merged[#merged + 1] = c
			if c.live_id then seen[c.live_id] = true end
		end
		self:where(function(broadcast)
			for _, c in ipairs(broadcast or {}) do
				if c.live_id and not seen[c.live_id] then
					seen[c.live_id] = true
					merged[#merged + 1] = c
				end
			end
			if done then done(merged) end
		end)
	end)
end

return F
