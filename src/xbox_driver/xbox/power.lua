-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0).
-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
-- Modified 2026 by amathur20: added hybrid Power On Method (Network and Cloud / Network only / Cloud only),
-- local 0xDD02 wake and SmartGlass PowerOff hooks, Power/Reboot, cloud_id matching, on_devices_loaded,
-- and Sleep/energy-saving diagnostics.
--
-- Hybrid IP Power control for Xbox One / Series X|S:
--   * Power On ("Network and Cloud" | "Network only" | "Cloud only"):
--     - Network and Cloud: local UDP 0xDD02 burst immediately AND XCCS WakeUp (if signed in)
--     - Network only: local UDP 0xDD02 burst + LAN confirmation watch (no XCCS call)
--     - Cloud only: XCCS WakeUp
--   * Power Off: LAN off-gate (already asleep -> no-op) + cloud SystemUpdate gate -> XCCS TurnOff
--     (or local SmartGlass PowerOff if not signed in)
--   * Restart ("reboot"): XCCS Power/Reboot
--   * Single command in flight, 1 queued replacement, 60s expiry, ErrorCallingWNS retry, Did Not Wake watch.

local util = require("xbox.util")

local P = {}
P.__index = P

P.XCCS = "https://xccs.xboxlive.com"
P.LIST = P.XCCS .. "/lists/devices?queryCurrentDevice=false&includeStorageDevices=true"
P.COMMANDS = P.XCCS .. "/commands"
P.ROOM_SETTLE = 3
P.EXPIRY = 60
P.TRIES = 3
P.RETRY_GAPS = { 5, 15 }
P.RETRY_AFTER_MAX = 30
P.MIN_GAP = 2
P.READS = { 2, 5, 10, 20, 30 }

P.ERRORS = {
	RemoteManagementDisabled = "Remote features are off on the console",
	XboxNotPaired = "console not in this account",
	CurrentConsoleNotFound = "console not in this account",
	XboxDataNotFound = "console not in this account",
	ErrorCallingWNS = "Xbox Live could not reach the console",
}
P.RETRY_ERRORS = { ErrorCallingWNS = true }
P.HINT = {
	on = "wake it with the controller",
	off = "put it to sleep from the console",
	reboot = "restart it from the console",
}

function P.new(env)
	local self = setmetatable({ env = env }, P)
	self.rooms = {}
	self.state = "Unknown"   -- On | Asleep | Unknown (from LAN presence)
	self.cloud_state = nil   -- from XCCS list (used for SystemUpdate gate)
	self.note = ""
	self.cmd = nil
	self.queued = nil
	self.last_send = -1e9
	self.seq = 0
	return self
end

local function note(self, text)
	self.note = text
	self.env.log("info", "power: %s", text)
	if self.env.changed then self.env.changed() end
end

function P:room_count()
	local n = 0
	for _ in pairs(self.rooms) do n = n + 1 end
	return n
end

local function power_on_method(self)
	if self.env.power_on_method then
		local m = self.env.power_on_method()
		if m == "Network only" or m == "Cloud only" or m == "Network and Cloud" then
			return m
		end
	end
	return "Network and Cloud"
end

local function room_off_enabled(self)
	if self.env.room_off_turns_off then
		return util.to_bool(self.env.room_off_turns_off())
	end
	return true
end

local function is_signed_in(self)
	if not self.env.auth then return false end
	if type(self.env.auth.signed_in) == "function" then
		return self.env.auth:signed_in()
	end
	return true
end

local pump

local function failure(self, kind, text, origin)
	if text:find(P.ERRORS.ErrorCallingWNS, 1, true) and P.HINT[kind] then
		text = text .. ": " .. P.HINT[kind]
	end
	if kind == "on" and (text:find(P.ERRORS.ErrorCallingWNS, 1, true) or text:find("did not wake", 1, true) or self.cloud_state == "Off") then
		self.env.log("warn",
			"power: wake unreachable (cloud_state=%s) — check Xbox Settings > General > Power options > Sleep (Shutdown/energy-saving drops NIC & Xbox Live WNS)",
			tostring(self.cloud_state or "unknown"))
	end
	note(self, text)
	if self.env.failed then self.env.failed(kind, text, origin) end
end

local function done(self, cmd, text)
	if self.cmd ~= cmd then return end
	self.cmd = nil
	if text and (text:find("^%a+ failed") or text:find("^%a+ dropped") or text:find("^%a+ refused")) then
		failure(self, cmd.kind, text, cmd.origin)
	elseif text then
		note(self, text)
	end
	pump(self)
end

-- Read XCCS console list (with storage devices) and pass raw list to on_devices_loaded.
local function read_list(self, header, cb)
	self.env.http({
		method = "GET",
		url = P.LIST,
		headers = {
			Authorization = header,
			["x-xbl-contract-version"] = "4",
			skillplatform = "RemoteManagement",
			Accept = "application/json",
		},
	}, function(r)
		local j = type(r.json) == "table" and r.json or nil
		if not (r.ok and j and type(j.result) == "table") then return cb(false, r) end
		if self.env.on_devices_loaded then
			self.env.on_devices_loaded(j.result)
		end
		local id = self.env.live_id()
		local found
		self.ids = {}
		for _, d in ipairs(j.result) do
			if type(d) == "table" then
				local did = tostring(d.id or "")
				self.ids[#self.ids + 1] = did .. " (" .. tostring(d.name or "") .. ")"
				if id and did:upper() == id:upper() then found = d end
			end
		end
		if found then
			self.found = true
			self.cloud_id = tostring(found.id or id)
			self.name = type(found.name) == "string" and found.name:gsub("^%s+", "") or nil
			self.remote = util.to_bool(found.remoteManagementEnabled)
			self.cloud_state = type(found.powerState) == "string" and found.powerState or "Unknown"
		else
			self.found, self.cloud_id, self.cloud_state = false, nil, nil
		end
		self.read_at = self.env.now()
		if self.env.changed then self.env.changed() end
		cb(true, r)
	end)
end

local function check_local(self, cb)
	self.env.presence:check(function(st)
		local s = st == "awake" and "On" or st == "asleep" and "Asleep" or "Unknown"
		if s ~= self.state then
			self.state = s
			if self.env.changed then self.env.changed() end
		end
		cb(st)
	end)
end

local start

local function retry(self, cmd, why, wait)
	cmd.tries = cmd.tries + 1
	if cmd.tries >= P.TRIES then
		return done(self, cmd, cmd.kind .. " failed: " .. why .. " (" .. P.TRIES .. " tries)")
	end
	local gap = wait or P.RETRY_GAPS[cmd.tries]
	if self.env.now() + gap > cmd.at + P.EXPIRY then
		return done(self, cmd, cmd.kind .. " dropped: " .. why .. ", no answer within " .. P.EXPIRY .. " s")
	end
	self.env.log("info", "power: %s: %s, retry in %d s", cmd.kind, why, gap)
	cmd.wait = self.env.after(gap, function()
		cmd.wait = nil
		if self.cmd == cmd then start(self, cmd) end
	end)
end

local function failed(self, cmd, r, what)
	if r.err or (r.code and r.code >= 500) then
		return retry(self, cmd, what .. ": " .. (r.err and "cloud unreachable" or ("HTTP " .. tostring(r.code))))
	end
	if r.code == 429 then
		local ra = tonumber(r.retry_after) or P.RETRY_GAPS[1]
		return retry(self, cmd, what .. ": rate limited", math.max(1, math.min(ra, P.RETRY_AFTER_MAX)))
	end
	if r.code == 401 and not cmd.reauth then
		cmd.reauth = true
		self.env.auth:invalidate()
		return start(self, cmd)
	end
	if r.code == 401 then
		return done(self, cmd, cmd.kind .. " failed: sign-in needed (Xbox Live refused the token twice)")
	end
	done(self, cmd, cmd.kind .. " failed: " .. what .. " HTTP " .. tostring(r.code) .. " " .. util.snippet(r.body, 80))
end

local function watch_ended(self)
	local cmd = self.cmd
	if cmd and cmd.deferred then
		cmd.deferred = nil
		start(self, cmd)
	end
end

local function watch(self, kind, origin)
	if self.watch and self.watch.cancel then self.watch.cancel() end
	local w = { kind = kind, origin = origin, t0 = self.env.now(), n = 0 }
	self.watch = w
	local function step()
		w.n = w.n + 1
		local delay = P.READS[w.n] - (w.n > 1 and P.READS[w.n - 1] or 0)
		w.cancel = self.env.after(delay, function()
			w.cancel = nil
			if self.watch ~= w then return end
			check_local(self, function(st)
				if self.watch ~= w then return end
				if (kind == "off" and st == "asleep") or (kind == "on" and st == "awake") then
					self.watch = nil
					note(self, kind == "off" and "console is asleep (confirmed on the LAN)" or "console is on (confirmed on the LAN)")
					return watch_ended(self)
				end
				if w.n < #P.READS then return step() end
				self.watch = nil
				local last = P.READS[#P.READS]
				local wake_msg = "console did not wake (no answer on the LAN after " .. last .. " s)"
				if self.cloud_state == "Off" then
					wake_msg = wake_msg .. "; console reports Off — check Xbox Settings > General > Power options > Sleep"
				end
				failure(self, kind,
					kind == "off" and ("console did not go to sleep (still answering after " .. last .. " s)")
						or wake_msg,
					w.origin)
				watch_ended(self)
			end)
		end)
	end
	step()
end

local function send(self, cmd, header)
	if self.env.now() > cmd.at + P.EXPIRY then
		return done(self, cmd, cmd.kind .. " dropped: older than " .. P.EXPIRY .. " s")
	end
	if cmd.kind == "off" and cmd.origin == "room" and self:room_count() > 0 then
		return done(self, cmd, "room off: console left on, " .. self:room_count() .. " other room(s) still use it")
	end
	if cmd.kind == "off" and self.watch and self.watch.kind == "on" then
		if self.watch.cancel then self.watch.cancel() end
		self.watch = nil
	end
	local id = self.env.live_id()
	local xccs_id = self.cloud_id or (type(id) == "string" and id:upper() or id)
	local name = cmd.kind == "off" and "TurnOff" or (cmd.kind == "reboot" and "Reboot" or "WakeUp")
	local body = util.json_encode({
		destination = "Xbox",
		type = "Power",
		command = name,
		sessionId = self.env.session_id(),
		sourceId = "com.microsoft.smartglass",
		parameters = { {} },
		linkedXboxId = xccs_id,
	})
	self.last_send = self.env.now()
	cmd.sent = (cmd.sent or 0) + 1
	if self.env.sent and (cmd.kind == "on" or cmd.kind == "off") then
		self.env.sent(cmd.kind, cmd.origin)
	end
	self.env.http({
		method = "POST",
		url = P.COMMANDS,
		body = body,
		headers = {
			Authorization = header,
			["x-xbl-contract-version"] = "4",
			skillplatform = "RemoteManagement",
			["Content-Type"] = "application/json",
			Accept = "application/json",
		},
	}, function(r)
		if self.cmd ~= cmd then return end
		local j = type(r.json) == "table" and r.json or {}
		local ec = type(j.status) == "table" and j.status.errorCode or nil
		local em = type(j.status) == "table" and j.status.errorMessage or nil
		if r.ok and (ec == nil or ec == "OK") then
			self.cmd = nil
			if cmd.kind == "reboot" then
				note(self, "Reboot accepted")
				return pump(self)
			end
			note(self, name .. " accepted, checking the console")
			watch(self, cmd.kind, cmd.origin)
			return pump(self)
		end
		self.env.log("warn", "power: XCCS Power/%s failed (HTTP %s, errorCode=%s, errorMessage=%s)",
			name, tostring(r.code), tostring(ec), util.snippet(em or r.err or "", 80))
		if self.env.unsent and (cmd.kind == "on" or cmd.kind == "off") then
			self.env.unsent(cmd.kind, cmd.origin)
		end
		if r.ok and P.RETRY_ERRORS[ec] then
			return retry(self, cmd, name .. ": " .. P.ERRORS[ec])
		end
		if r.ok then
			return done(self, cmd, cmd.kind .. " refused: " .. (P.ERRORS[ec] or tostring(ec)))
		end
		failed(self, cmd, r, name)
	end)
end

start = function(self, cmd)
	if self.env.now() > cmd.at + P.EXPIRY then
		return done(self, cmd, cmd.kind .. " dropped: older than " .. P.EXPIRY .. " s")
	end
	local wait = self.last_send + P.MIN_GAP - self.env.now()
	if wait > 0 then
		cmd.wait = self.env.after(wait, function()
			cmd.wait = nil
			if self.cmd == cmd then start(self, cmd) end
		end)
		return
	end
	local id = self.env.live_id()
	if not id then
		return done(self, cmd, cmd.kind .. " failed: Live ID is empty")
	end

	-- A WakeUp right behind a TurnOff waits for the off watch to finish so it is not ignored.
	if cmd.kind == "on" and self.watch and self.watch.kind == "off" then
		cmd.deferred = true
		return
	end

	-- Hybrid Power On handling
	if cmd.kind == "on" then
		local method = power_on_method(self)
		if not cmd.local_fired then
			cmd.local_fired = true
			if method == "Network and Cloud" or method == "Network only" then
				if self.env.wake_local then self.env.wake_local(id) end
			end
		end
		if method == "Network only" then
			self.last_send = self.env.now()
			cmd.sent = 1
			if self.env.sent then self.env.sent("on", cmd.origin) end
			self.cmd = nil
			note(self, "Local wake sent, checking the console")
			watch(self, "on", cmd.origin)
			return pump(self)
		end
		if method == "Network and Cloud" and not is_signed_in(self) then
			self.last_send = self.env.now()
			cmd.sent = 1
			if self.env.sent then self.env.sent("on", cmd.origin) end
			self.cmd = nil
			note(self, "Local wake sent (not signed in for cloud wake), checking the console")
			watch(self, "on", cmd.origin)
			return pump(self)
		end
	end

	-- Off gate, step 1: check LAN presence. Already asleep -> nothing sent.
	if cmd.kind == "off" and not cmd.awake then
		return check_local(self, function(st)
			if self.cmd ~= cmd then return end
			if st == "asleep" then
				return done(self, cmd, "off: console already asleep (no answer on the LAN), nothing sent")
			end
			cmd.awake = true
			start(self, cmd)
		end)
	end

	-- Off fallback when not signed in: try local SmartGlass PowerOff.
	if cmd.kind == "off" and not is_signed_in(self) then
		if cmd.origin == "room" and self:room_count() > 0 then
			return done(self, cmd, "room off: console left on, " .. self:room_count() .. " other room(s) still use it")
		end
		local local_ok = self.env.local_power_off and self.env.local_power_off(id)
		if local_ok then
			self.last_send = self.env.now()
			cmd.sent = 1
			if self.env.sent then self.env.sent("off", cmd.origin) end
			self.cmd = nil
			note(self, "Local PowerOff sent, checking the console")
			watch(self, "off", cmd.origin)
			return pump(self)
		end
	end

	self.env.auth:header(function(ok, header, text)
		if self.cmd ~= cmd then return end
		if not ok then
			if header == "net" then return retry(self, cmd, text) end
			return done(self, cmd, cmd.kind .. " failed: " .. tostring(text))
		end
		if cmd.kind == "off" and not cmd.gated then
			return read_list(self, header, function(rok, r)
				if self.cmd ~= cmd then return end
				if not rok then return failed(self, cmd, r, "list") end
				if not self.found then
					return done(self, cmd, "off refused: console not in this account (Live ID not in the list)")
				end
				if not self.remote then
					return done(self, cmd, "off refused: Remote features are off on the console")
				end
				if self.cloud_state == "SystemUpdate" then
					return done(self, cmd, "off refused: the console is updating")
				end
				cmd.gated = true
				start(self, cmd)
			end)
		end
		send(self, cmd, header)
	end)
end

pump = function(self)
	if self.cmd or not self.queued then return end
	local cmd = self.queued
	self.queued = nil
	self.cmd = cmd
	start(self, cmd)
end

-- kind: "on" | "off" | "reboot"; origin: "room" | "action" | "command" | "ui"
function P:request(kind, origin)
	if kind == "on"
		and ((self.cmd and self.cmd.kind == "on") or (self.watch and self.watch.kind == "on"))
		and not (self.queued and self.queued.kind == "off")
		and not (self.cmd and self.cmd.kind == "off")
	then
		self.env.log("debug", "power: on already in progress")
		return
	end
	self.seq = self.seq + 1
	local cmd = { kind = kind, origin = origin or "action", at = self.env.now(), tries = 0, id = self.seq }
	if self.queued then
		self.env.log("info", "power: %s replaces the queued %s", kind, self.queued.kind)
	end
	self.queued = cmd
	if kind == "on" and self.cmd and self.cmd.kind == "off" then
		local old = self.cmd
		if old.wait then old.wait() old.wait = nil end
		self.cmd = nil
		note(self, "off cancelled: on requested")
		if old.sent and old.sent > 0 then watch(self, "off", old.origin) end
	end
	pump(self)
end

function P:proxy_on()
	if self.settle then self.settle() self.settle = nil end
	self:request("on", "room")
end

function P:proxy_off()
	if self.settle then self.settle() self.settle = nil end
	if not room_off_enabled(self) then
		return note(self, "room off: Room Off Turns Off Xbox is No, console left on")
	end
	self.settle = self.env.after(P.ROOM_SETTLE, function()
		self.settle = nil
		if not room_off_enabled(self) then
			return note(self, "room off: Room Off Turns Off Xbox is No, console left on")
		end
		local n = self:room_count()
		if n > 0 then
			return note(self, "room off: console left on, " .. n .. " other room(s) still use it")
		end
		self:request("off", "room")
	end)
end

function P:room(id, selected)
	self.rooms[id] = selected and true or nil
end

function P:read()
	if self.cmd or self.queued then return end
	if not self.env.live_id() then return end
	check_local(self, function() end)
	if self.name then return end
	if not is_signed_in(self) then return end
	self.env.auth:header(function(ok, header)
		if not ok then return end
		read_list(self, header, function() end)
	end)
end

return P
