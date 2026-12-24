-- Continuous LAN presence polling loop + sleep confirmation.
-- Pure Lua 5.1: zero direct C4 calls.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0). Modified to ensure stop() cleanly
-- resets confirming state on restart.
--
-- env: after(sec, fn) -> cancel(), log(level, fmt, ...). presence: presence.lua instance.
-- monitor.follow (optional, follow.lua): confirms a sleep and looks for a moved console.

local M = {}
M.__index = M

M.ASLEEP_GAP = 1
M.AWAKE_GAP = 4
M.SLEEP_CONFIRM = 2
M.MOVE_HOLD = 10

function M.new(env, presence, report)
	local self = setmetatable({ env = env, presence = presence, report = report }, M)
	self.state = nil      -- last reported: "awake", "asleep", "lost" or nil
	self.asleep_run = 0   -- consecutive "asleep" results since last "awake"
	presence.listener = function(st) self:result(st) end
	return self
end

function M:start()
	if self.running then return end
	self.running = true
	self:tick()
end

function M:stop()
	self.running = false
	self.confirming = false
	if self.cancel then self.cancel() self.cancel = nil end
end

function M:tick()
	self.cancel = nil
	if not self.running then return end
	self.presence:check(function(st)
		if not self.running then return end
		local gap = st == "awake" and M.AWAKE_GAP or M.ASLEEP_GAP
		if st == "asleep" and self.state == "awake" and self.asleep_run + 1 < M.SLEEP_CONFIRM then gap = 0 end
		if self.cancel then self.cancel() end
		self.cancel = self.env.after(gap, function() self:tick() end)
	end)
end

function M:moved()
	self.hold = M.MOVE_HOLD
end

function M:result(st)
	if st == "awake" then
		self.asleep_run, self.hold = 0, nil
		return self:tell("awake")
	end
	if st == "asleep" then
		self.hold = nil
		self.asleep_run = self.asleep_run + 1
		if self.follow then self.follow:check() end
		if self.state == "awake" and self.asleep_run < M.SLEEP_CONFIRM then return end
		if self.state ~= "asleep" and self.follow then
			if self.confirming then return end
			self.confirming = true
			return self.follow:confirm(function(elsewhere)
				self.confirming = false
				if elsewhere then
					self.asleep_run = 0
					return
				end
				if self.state ~= "asleep" and (self.state ~= "awake" or self.asleep_run >= M.SLEEP_CONFIRM) then
					self:tell("asleep")
				end
			end)
		end
		return self:tell("asleep")
	end
	-- unknown or mismatch
	self.asleep_run = 0
	if self.hold and self.hold > 0 and st == "unknown" then
		self.hold = self.hold - 1
		return
	end
	self.hold = nil
	if self.follow then
		if st == "mismatch" then
			self.follow:find("another console at the address")
		else
			self.follow:check("unknown")
		end
	end
	self:tell("lost")
end

function M:tell(state)
	if state == self.state then return end
	self.state = state
	self.env.log("info", "monitor: console %s", state)
	if state == "lost" then return self.report(nil, "lost") end
	self.report(state, "push")
end

return M
