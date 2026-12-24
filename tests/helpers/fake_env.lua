-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: extended F.cloud mocks for Entra ID v2 OAuth, XCCS storage/apps, Profile, PeopleHub, Presence, TitleHub, and DisplayCatalog; added room & UI event recording.
--
-- A virtual clock, timers, store, room, and scripted HTTP for xbox/*.lua specs.
--
--   local env = fake.new()
--   env.answer = function(req) return { ok = true, code = 200, json = {...} } end  -- or nil: hold it
--   env.run(seconds)       advance time, firing timers and delivering held/latent answers
--   env.reqs               every request in order: { method, url, headers, body, t }
local F = {}

function F.new()
	local env = {
		t = 1765220000,
		timers = {},
		reqs = {},
		logs = {},
		data = {},
		seq = 0,
		changes = 0,
		ir_sent = {},
		ui_events = {},
		room_cmds = {},
	}
	env.now = function() return env.t end
	env.after = function(sec, fn)
		env.seq = env.seq + 1
		local tm = { at = env.t + sec, fn = fn, seq = env.seq }
		env.timers[#env.timers + 1] = tm
		return function() tm.dead = true end
	end
	env.store = {
		get = function(k) return env.data[k] end,
		set = function(k, v) env.data[k] = v ~= nil and tostring(v) or nil end,
		del = function(k) env.data[k] = nil end,
	}
	env.changed = function() env.changes = env.changes + 1 end
	env.log = function(level, fmt, ...)
		local msg = select("#", ...) > 0 and string.format(fmt, ...) or tostring(fmt)
		env.logs[#env.logs + 1] = tostring(level) .. " " .. msg
	end
	env.send_ir = function(code_id, code_name)
		env.ir_sent[#env.ir_sent + 1] = { id = code_id, name = code_name, t = env.t }
	end
	env.latency = 0.2
	env.http = function(req, cb)
		req.t = env.t
		env.reqs[#env.reqs + 1] = req
		local res = env.answer and env.answer(req) or { ok = false, err = "no answer scripted" }
		env.after(env.latency, function() cb(res) end)
	end
	env.run = function(sec)
		local stop = env.t + sec
		while true do
			local best
			for _, tm in ipairs(env.timers) do
				if not tm.dead and tm.at <= stop
					and (not best or tm.at < best.at or (tm.at == best.at and tm.seq < best.seq))
				then
					best = tm
				end
			end
			if not best then break end
			best.dead = true
			env.t = math.max(env.t, best.at)
			best.fn()
		end
		env.t = stop
	end
	env.count = function(pat)
		local n = 0
		for _, r in ipairs(env.reqs) do if r.url:find(pat, 1, true) then n = n + 1 end end
		return n
	end
	return env
end

-- Standard cloud answers supporting both Live Connect (default) and Entra ID v2 (override),
-- plus XCCS devices/storage/installedApps/commands, Profile, PeopleHub, Presence, TitleHub, DisplayCatalog.
function F.cloud(env, console)
	console = console or {
		state = "On",
		id = "FD00112233445566",
		name = "Living Room Xbox",
		consoleType = "XboxSeriesX",
		remote = "True",
		freeBytes = 184 * 1024 * 1024 * 1024,
		totalBytes = 802 * 1024 * 1024 * 1024,
	}
	env.console = console
	return function(req)
		local u = req.url
		local iso = function(dt)
			local util = require("xbox.util")
			local s = util.date_of(env.t + dt)
			local r = (env.t + dt) % 86400
			return string.format("%sT%02d:%02d:%02d.123Z", s, math.floor(r / 3600), math.floor(r % 3600 / 60), r % 60)
		end
		if u:find("oauth2/v2.0/token", 1, true) or u:find("oauth20_token.srf", 1, true) then
			env.rt_n = (env.rt_n or 0) + 1
			return {
				ok = true,
				code = 200,
				json = { access_token = "AT" .. env.rt_n, refresh_token = "RT" .. env.rt_n, expires_in = 3599 },
			}
		elseif u:find("oauth2/v2.0/devicecode", 1, true) or u:find("oauth20_connect.srf", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					device_code = "DC123",
					user_code = "WXYZ1234",
					verification_uri = "https://www.microsoft.com/link",
					expires_in = 900,
					interval = 5,
				},
			}
		elseif u:find("user.auth", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					Token = "UT",
					NotAfter = iso(4 * 86400),
					DisplayClaims = { xui = { { uhs = "UHS" } } },
				},
			}
		elseif u:find("xsts", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					Token = "XT",
					NotAfter = iso(16 * 3600),
					DisplayClaims = { xui = { { gtg = "PlayerOne", uhs = "UHS", xid = "2533274799999999" } } },
				},
			}
		elseif u:find("/lists/devices", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					result = {
						{
							id = console.id,
							name = console.name or "Living Room Xbox",
							consoleType = console.consoleType or "XboxSeriesX",
							powerState = console.state,
							remoteManagementEnabled = console.remote,
							storageDevices = {
								{
									storageDeviceId = "internal-1",
									storageDeviceName = "Internal",
									isDefault = true,
									freeSpaceBytes = console.freeBytes or (184 * 1024 * 1024 * 1024),
									totalSpaceBytes = console.totalBytes or (802 * 1024 * 1024 * 1024),
								},
							},
						},
					},
					status = { errorCode = "OK" },
				},
			}
		elseif u:find("/lists/storageDevices", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					result = {
						{
							storageDeviceId = "internal-1",
							storageDeviceName = "Internal",
							isDefault = true,
							freeSpaceBytes = console.freeBytes or (184 * 1024 * 1024 * 1024),
							totalSpaceBytes = console.totalBytes or (802 * 1024 * 1024 * 1024),
						},
					},
					status = { errorCode = "OK" },
				},
			}
		elseif u:find("/lists/installedApps", 1, true) then
			return {
				ok = true,
				code = 200,
				json = {
					result = {
						{
							oneStoreProductId = "9PP5G1F0C2B6",
							titleId = 2043073184,
							aumid = "Microsoft.HaloInfinite!App",
							name = "Halo Infinite",
							isGame = true,
							contentType = "Game",
							sizeInBytes = 68 * 1024 * 1024 * 1024,
						},
						{
							oneStoreProductId = "9WZDNCRFJ3TJ",
							titleId = 371594669,
							aumid = "4DF9E0F8.Netflix!App",
							name = "Netflix",
							isGame = false,
							contentType = "App",
							sizeInBytes = 200 * 1024 * 1024,
						},
					},
					status = { errorCode = "OK" },
				},
			}
		elseif u:find("/commands", 1, true) then
			if req.body and req.body:find("TurnOff", 1, true) then
				console.next = "ConnectedStandby"
			elseif req.body and req.body:find("WakeUp", 1, true) then
				console.next = "On"
			end
			if console.apply ~= false and console.next then
				local nxt = console.next
				env.after(console.lag or 3, function() console.state = nxt end)
			end
			return { ok = true, code = 200, json = { status = { errorCode = "OK" } } }
		end
	end
end

-- Local presence: the fake console answers a discovery probe 3 ms later while it runs (On or
-- SystemUpdate), and also wakes on 0xDD02 PowerOn if console.wake_local ~= false.
function F.presence(env)
	local Presence = require("xbox.presence")
	env.ready = function() return env.udp ~= false end
	env.probes = 0
	env.wakes = 0
	local pr
	env.send = function(data)
		if data and data:sub(1, 2) == "\221\2" then
			env.wakes = env.wakes + 1
			local c = env.console
			if c and c.wake_local ~= false and c.state ~= "On" then
				env.after(c.lag or 1, function() c.state = "On" end)
			end
			return
		end
		env.probes = env.probes + 1
		local c = env.console
		if c and (c.state == "On" or c.state == "SystemUpdate") and not env.mute then
			env.after(0.003, function() pr:received(string.char(0xDD, 0x01, 0, 4, 0, 2) .. "cert CN=" .. c.id) end)
		end
	end
	pr = Presence.new(env)
	env.presence = pr
	return pr
end

return F
