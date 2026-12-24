-- Following the console on the network: auto-discovery, Live ID claim deduplication, DHCP IP
-- move recovery, and manual Discover Consoles trigger. Pure Lua 5.1, zero direct C4 calls.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0). Modified to add follow:discover_now(cb)
-- and safe handling of broadcast-only discovery entries without an IP.

local Fw = {}
Fw.__index = Fw

Fw.IDLE_SEARCH = 60
Fw.MOVED_CHECK = 15
Fw.FIND_GAP = 30
Fw.RETRY_GAP = 5

function Fw.new(env, finder)
	return setmetatable({ env = env, finder = finder, last_check = nil, last_find = nil }, Fw)
end

local function stamp(self)
	local t = self.env.now()
	return os.date("%H:%M", math.floor(t))
end

local function say(self, text)
	if self.env.status then self.env.status(stamp(self) .. " " .. text) end
end

local function describe(list)
	local parts = {}
	for _, c in ipairs(list) do
		local label = (c.name and c.name ~= "" and c.name or "Xbox") .. " " .. c.live_id
		if c.ip then label = label .. " (" .. c.ip .. ")" end
		parts[#parts + 1] = label
	end
	return table.concat(parts, ", ")
end

function Fw:apply(list)
	list = list or {}
	local want, ip = self.env.live_id(), self.env.ip()
	if not want then
		local claimed = self.env.claimed and self.env.claimed() or {}
		local free, taken = {}, {}
		for _, c in ipairs(list) do
			if claimed[c.live_id] then taken[#taken + 1] = c else free[#free + 1] = c end
		end
		list = free
		if #list == 0 and #taken > 0 then
			return say(self, "found only consoles other devices of this driver use (" .. describe(taken)
				.. "); turn this room's console on, or type its Live ID")
		end
		if #list == 1 then
			local c = list[1]
			local cname = (c.name and c.name ~= "" and c.name or "Xbox")
			self.env.log("info", "follow: one console found, %s at %s: Live ID and IP Address filled",
				cname, tostring(c.ip or "unknown"))
			self.env.set_live_id(c.live_id)
			if c.ip and c.ip ~= ip then self.env.set_ip(c.ip) end
			return say(self, "found " .. cname .. (c.ip and (" at " .. c.ip) or " (IP not resolved via SSDP)"))
		elseif #list > 1 then
			return say(self, #list .. " consoles: " .. describe(list) .. ". Type the Live ID of this room's console")
		end
		return say(self, "no console answered; it may be asleep (the search repeats every minute)")
	end
	for _, c in ipairs(list) do
		if c.live_id == want then
			local cname = (c.name and c.name ~= "" and c.name or "Xbox")
			if not c.ip then
				return say(self, "found " .. cname .. " on LAN (IP not resolved via SSDP)")
			end
			if c.ip == ip then return say(self, "found " .. cname .. " at " .. c.ip) end
			self.env.log("info", "follow: the console moved from %s to %s", tostring(ip), c.ip)
			self.env.moved()
			self.env.set_ip(c.ip)
			return say(self, "found " .. cname .. " at " .. c.ip .. (ip and (" (was " .. ip .. ")") or ""))
		end
	end
	if #list > 0 then
		return say(self, "found only other consoles (" .. describe(list) .. "); this room's is not awake")
	end
	say(self, "the console did not answer a search; it may be asleep")
end

function Fw:find(why)
	local now = self.env.now()
	local gap = self.last_found and Fw.FIND_GAP or Fw.RETRY_GAP
	if self.finding or (self.last_find and now - self.last_find < gap) then return end
	self.finding, self.last_find = true, now
	self.env.log("debug", "follow: looking for the console's address (%s)", why)
	self.finder:locate(function(list)
		self.finding = false
		if self.stopped then return end
		local want = self.env.live_id()
		self.last_found = false
		for _, c in ipairs(list) do if not want or c.live_id == want then self.last_found = true end end
		self:apply(list)
	end)
end

-- Manual Composer "Discover Consoles" trigger: bypasses cooldown and invokes cb(list).
function Fw:discover_now(cb)
	self.last_find = self.env.now()
	self.env.log("info", "follow: manual console discovery started")
	local run = self.finder.discover_all and self.finder.discover_all or self.finder.locate
	run(self.finder, function(list)
		list = list or {}
		if not self.stopped then
			local want = self.env.live_id()
			self.last_found = false
			for _, c in ipairs(list) do if not want or c.live_id == want then self.last_found = true end end
			self:apply(list)
		end
		if cb then cb(list) end
	end)
end

function Fw:confirm(cb)
	local want = self.env.live_id()
	if not want then return cb(false) end
	self.finder:where(function(list)
		if self.stopped then return cb(false) end
		for _, c in ipairs(list) do
			if c.live_id == want then
				self.env.log("info", "follow: silent at its address but awake on the network: not a sleep")
				self:find("awake elsewhere")
				return cb(true)
			end
		end
		cb(false)
	end)
end

function Fw:check(why)
	local now = self.env.now()
	if self.stopped or (self.last_check and now - self.last_check < Fw.MOVED_CHECK) then return end
	if why == "unknown" and self.env.live_id() and self.env.ip() then return end
	self.last_check = now
	local want = self.env.live_id()
	if not want or not self.env.ip() then return self:find("Live ID or IP Address empty") end
	self.finder:where(function(list)
		if self.stopped then return end
		for _, c in ipairs(list) do
			if c.live_id == want then return self:find("awake, not at its address") end
		end
	end)
end

function Fw:start()
	if self.env.live_id() and self.env.ip() then return end
	self:find("start")
	local function again()
		self.idle = nil
		if self.stopped or (self.env.live_id() and self.env.ip()) then return end
		self:find("still empty")
		self.idle = self.env.after(Fw.IDLE_SEARCH, again)
	end
	self.idle = self.env.after(Fw.IDLE_SEARCH, again)
end

function Fw:stop()
	self.stopped = true
	if self.idle then self.idle() self.idle = nil end
end

return Fw
