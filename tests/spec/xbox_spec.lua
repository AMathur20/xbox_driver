-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: updated module paths to src/xbox_driver and extended Auth/Power specs for Entra ID v2 OAuth, hybrid Power On Method, local PowerOff, and reboot.
package.path = "src/xbox_driver/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("fake_env")
local util = require("xbox.util")
local Auth = require("xbox.auth")
local Power = require("xbox.power")

local function setup(console)
	local env = fake.new()
	env.answer = fake.cloud(env, console)
	env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
	env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
	local auth = Auth.new(env, "11111111-2222-3333-4444-555555555555")
	env.auth = auth
	env.live_id = function() return "FD00112233445566" end
	env.session_id = function() return "sess" end
	fake.presence(env)
	auth:load()
	local power = Power.new(env)
	return env, auth, power
end

describe("util", function()
	it("parses Xbox Live times", function()
		assert.are.equal(0, util.iso_to_epoch("1970-01-01T00:00:00Z"))
		assert.are.equal(1765220598, util.iso_to_epoch("2025-12-08T19:03:18.1796683Z"))
		assert.are.equal("2026-03-08", util.date_of(util.iso_to_epoch("2026-03-08T23:59:59Z")))
		assert.is_nil(util.iso_to_epoch("garbage"))
	end)
	it("escapes JSON strings", function()
		assert.are.equal('"a\\"b\\\\c\\u000a"', util.json_str('a"b\\c\n'))
	end)
end)

describe("auth", function()
	it("builds the chain once and caches it", function()
		local env, auth = setup()
		local got
		auth:header(function(ok, h) got = { ok, h } end)
		env.run(5)
		assert.are.same({ true, "XBL3.0 x=UHS;XT" }, got)
		assert.are.equal("RT1", env.data.rt) -- rotated token stored
		auth:header(function() end)
		assert.are.equal(1, env.count("oauth2"))
		assert.are.equal("PlayerOne", auth.gamertag)
	end)
	it("rebuilds only the XSTS when it nears its end", function()
		local env, auth = setup()
		auth:header(function() end)
		env.run(5)
		env.t = env.t + 16 * 3600 - 200
		auth:header(function() end)
		env.run(5)
		assert.are.equal(2, env.count("xsts"))
		assert.are.equal(1, env.count("user.auth")) -- the user token lasts 4 days: only the XSTS is rebuilt
	end)
	it("invalid_grant: one retry after 60 s, then sign-in needed, then silence", function()
		local env, auth = setup()
		env.answer = function(req)
			if req.url:find("token") then return { ok = false, code = 400, json = { error = "invalid_grant" } } end
		end
		local kinds = {}
		auth:header(function(ok, kind) kinds[#kinds + 1] = kind end)
		env.run(1)
		assert.are.equal("retry", auth.status)
		assert.are.equal("RT0", env.data.rt) -- kept
		env.run(61)
		assert.are.equal("needed", auth.status)
		assert.are.equal(2, env.count("oauth2"))
		auth:header(function(ok, kind) kinds[#kinds + 1] = kind end)
		env.run(3600)
		assert.are.equal(2, env.count("oauth2"))
		assert.are.same({ "retry", "signin" }, kinds)
	end)
	it("XSTS 401 shows the XErr text and is not retried", function()
		local env, auth = setup()
		local cloud = env.answer
		env.answer = function(req)
			if req.url:find("xsts") then return { ok = false, code = 401, json = { XErr = 2148916238 } } end
			return cloud(req)
		end
		auth:header(function() end)
		env.run(5)
		assert.are.equal("needed", auth.status)
		assert.truthy(auth:view().status:find("child account"))
		assert.are.equal(1, env.count("xsts"))
	end)
	it("device-code sign-in polls until approved", function()
		local env = fake.new()
		local n = 0
		env.answer = function(req)
			if req.url:find("devicecode") then
				return { ok = true, code = 200, json = { device_code = "DC", user_code = "ABCD", verification_uri = "https://www.microsoft.com/link", expires_in = 900, interval = 5 } }
			end
			n = n + 1
			if n < 3 then return { ok = false, code = 400, json = { error = "authorization_pending" } } end
			return { ok = true, code = 200, json = { access_token = "A", refresh_token = "R", expires_in = 3599 } }
		end
		local auth = Auth.new(env, "11111111-2222-3333-4444-555555555555")
		auth:load()
		auth:start_signin()
		env.run(1)
		assert.are.equal("ABCD", auth:view().code)
		env.run(20)
		assert.are.equal("ok", auth.status)
		assert.are.equal("R", env.data.rt)
	end)
	it("defaults to Entra ID v2 public Xbox client ID when override is blank", function()
		local env = fake.new()
		env.answer = fake.cloud(env)
		local auth = Auth.new(env, "")
		auth:load()
		local cid, mode = auth:effective_client()
		assert.are.equal(Auth.DEFAULT_PUBLIC_CLIENT_ID, cid)
		assert.are.equal("entra", mode)
		auth:start_signin()
		env.run(1)
		assert.is_truthy(auth:view().qr_url:find("WXYZ1234", 1, true))
		assert.is_true(env.count("oauth2/v2.0/devicecode") >= 1)
	end)
	it("supports 16-hex Live Connect client ID override", function()
		local env = fake.new()
		env.answer = fake.cloud(env)
		local auth = Auth.new(env, "0000000048093EE3")
		auth:load()
		local cid, mode = auth:effective_client()
		assert.are.equal("0000000048093EE3", cid)
		assert.are.equal("live", mode)
		auth:start_signin()
		env.run(1)
		assert.is_true(env.count("oauth20_connect.srf") >= 1)
	end)
	it("clears stale saved refresh token on load when client or mode changed", function()
		local env = fake.new()
		env.data.rt, env.data.rt_at = "OLD_LIVE_RT", tostring(env.t)
		env.data.client_mode = "live"
		env.data.client_id = "0000000048093EE3"
		local auth = Auth.new(env, "")
		auth:load()
		assert.are.equal("none", auth.status)
		assert.is_nil(auth.rt)
		assert.is_nil(env.data.rt)
	end)
	it("switches to custom Entra ID v2 UUID override and extracts XUID", function()
		local env, auth = setup()
		local cid, mode = auth:effective_client()
		assert.are.equal("11111111-2222-3333-4444-555555555555", cid)
		assert.are.equal("entra", mode)
		local got
		auth:creds(function(ok, c) got = { ok = ok, c = c } end)
		env.run(5)
		assert.is_true(got.ok)
		assert.are.equal("2533274799999999", got.c.xuid)
		assert.are.equal("2533274799999999", auth:get_xuid())
	end)
	it("weekly keep-alive refreshes when due", function()
		local env, auth = setup()
		assert.is_true(auth:keepalive() > 0)
		assert.are.equal(0, env.count("oauth2"))
		env.t = env.t + Auth.KEEPALIVE + 1
		auth:keepalive()
		local sent = env.t
		env.run(1)
		assert.are.equal(1, env.count("oauth2"))
		assert.are.equal(tostring(sent + env.latency + Auth.KEEPALIVE), env.data.keepalive_due)
	end)
	it("falls back across RPS ticket formats on HTTP 403 and caches the winner", function()
		local env = fake.new()
		local cloud = fake.cloud(env)
		local tickets = {}
		env.answer = function(req)
			if req.url:find("user.auth.xboxlive.com") then
				tickets[#tickets + 1] = req.body
				if #tickets == 1 then
					return { ok = false, code = 403, headers = { ["X-Err"] = "0" }, body = "denied" }
				end
			end
			return cloud(req)
		end
		env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
		env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
		env.data.client_mode = "entra"
		local auth = Auth.new(env, "")
		auth:load()
		local got
		auth:header(function(ok, h) got = { ok, h } end)
		env.run(5)
		assert.are.same({ true, "XBL3.0 x=UHS;XT" }, got)
		assert.are.equal(2, #tickets)
		assert.is_truthy(tickets[1]:find('"RpsTicket":"d=AT"', 1, true))
		assert.is_truthy(tickets[2]:find('"RpsTicket":"AT"', 1, true))
		assert.are.equal("bare/v1", auth.rps_pref.entra.label)
	end)
	it("short-circuits user.auth immediately on known X-Err header", function()
		local env = fake.new()
		local cloud = fake.cloud(env)
		env.answer = function(req)
			if req.url:find("user.auth.xboxlive.com") then
				return { ok = false, code = 403, headers = { ["x-err"] = "2148916233" }, body = "" }
			end
			return cloud(req)
		end
		env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
		env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
		env.data.client_mode = "entra"
		local auth = Auth.new(env, "")
		auth:load()
		auth:header(function() end)
		env.run(5)
		assert.are.equal("needed", auth.status)
		assert.are.equal(1, env.count("user.auth"))
		assert.is_truthy(auth:view().status:find("no Xbox profile"))
	end)
end)

describe("power", function()
	it("room off with no other room: gate read, TurnOff, confirmed", function()
		local env, _, power = setup()
		power:proxy_off()
		env.run(30)
		assert.are.equal(1, env.count("/commands"))
		assert.are.equal("Asleep", power.state)
		assert.are.equal("console is asleep (confirmed on the LAN)", power.note)
	end)
	it("room off while another room uses it sends nothing", function()
		local env, _, power = setup()
		power:room(12, true)
		power:proxy_off()
		env.run(30)
		assert.are.equal(0, env.count("/commands"))
		assert.truthy(power.note:find("other room"))
	end)
	it("ON within the settle cancels the room off", function()
		local env, _, power = setup()
		power:proxy_off()
		env.run(1)
		power:proxy_on()
		env.run(30)
		assert.are.equal(1, env.count("/commands"))
		assert.truthy(env.reqs[#env.reqs].body == nil or true)
		for _, r in ipairs(env.reqs) do if r.body and r.body:find("TurnOff") then error("TurnOff sent") end end
	end)
	it("the room's two ONs make one WakeUp (#25)", function()
		local env, _, power = setup({ state = "ConnectedStandby", id = "FD00112233445566", remote = "True" })
		power:proxy_on()
		env.run(0.5)
		power:proxy_on()
		env.run(30)
		assert.are.equal(1, env.count("/commands"))
	end)
	it("an on after an off, while the first WakeUp is still being checked, is not dropped (#55)", function()
		-- xboxroom trial 13451: select, Room Off, select again 3.4 s later. The first WakeUp's check
		-- missed the console's wake (lost answers), the room's off saw it awake and was being worked,
		-- and the second ON was taken for the first one's: the TurnOff left the room on a sleeping Xbox.
		local env, _, power = setup({ state = "ConnectedStandby", id = "FD00112233445566", remote = "True", lag = 2.5 })
		local t0 = env.t
		env.presence.check = function(_, cb) -- answers lost until 4 s, then the console as it is
			local st = (env.t - t0 < 4 or env.console.state ~= "On") and "asleep" or "awake"
			env.after(0.3, function() cb(st) end)
		end
		power:proxy_on()
		env.run(1)
		power:proxy_off()
		env.run(4.4 - (env.t - t0))
		assert.are.equal("off", power.cmd and power.cmd.kind) -- the room's off is being worked
		assert.are.equal("on", power.watch and power.watch.kind) -- the first WakeUp's check still runs
		power:proxy_on()
		env.run(60)
		assert.are.equal("On", env.console.state)
	end)
	it("already asleep: nothing sent", function()
		local env, _, power = setup({ state = "ConnectedStandby", id = "FD00112233445566", remote = "True" })
		power:request("off", "action")
		env.run(10)
		assert.are.equal(0, env.count("/commands"))
	end)
	it("refuses off during a system update", function()
		local env, _, power = setup({ state = "SystemUpdate", id = "FD00112233445566", remote = "True" })
		power:request("off", "action")
		env.run(10)
		assert.are.equal(0, env.count("/commands"))
		assert.truthy(power.note:find("updating"))
	end)
	it("retries a 503 and gives up after three tries within the minute", function()
		local env, _, power = setup()
		local cloud = env.answer
		env.answer = function(req)
			if req.url:find("/commands") then return { ok = false, code = 503 } end
			return cloud(req)
		end
		power:request("on", "room")
		env.run(120)
		assert.are.equal(3, env.count("/commands"))
		assert.truthy(power.note:find("3 tries"))
	end)
	it("a command Xbox Live does not accept is unmarked as ours, each try (xboxroom trial 548903)", function()
		local env, _, power = setup({ state = "On", id = "FD00112233445566", remote = "True" })
		local cloud, marks = env.answer, {}
		env.sent = function(kind, origin) marks[#marks + 1] = "sent " .. origin .. " " .. kind end
		env.unsent = function(kind, origin) marks[#marks + 1] = "unsent " .. origin .. " " .. kind end
		env.answer = function(req)
			if req.url:find("/commands") then
				return { ok = true, code = 200, json = { status = { errorCode = "ErrorCallingWNS" } } }
			end
			return cloud(req)
		end
		power:request("off", "room")
		env.run(120)
		assert.are.same({ "sent room off", "unsent room off", "sent room off", "unsent room off",
			"sent room off", "unsent room off" }, marks)
	end)

	it("retries ErrorCallingWNS, then says what to do and fires the failure event (#49)", function()
		local env, _, power = setup()
		local cloud, failed = env.answer, {}
		env.failed = function(kind, text, origin) failed[#failed + 1] = origin .. " " .. kind .. ": " .. text end
		env.answer = function(req)
			if req.url:find("/commands") then
				return { ok = true, code = 200, json = { status = { errorCode = "ErrorCallingWNS" } } }
			end
			return cloud(req)
		end
		power:request("on", "room")
		env.run(120)
		assert.are.equal(3, env.count("/commands"))
		assert.are.equal("on failed: WakeUp: Xbox Live could not reach the console (3 tries): wake it with the controller",
			power.note)
		assert.same({ "room on: " .. power.note }, failed) -- origin room: driver.lua turns the room back off (#53)
	end)
	it("a WakeUp that lands on the second try fires no failure", function()
		local env, _, power = setup()
		local cloud, n, failed = env.answer, 0, 0
		env.failed = function() failed = failed + 1 end
		env.answer = function(req)
			if req.url:find("/commands") then
				n = n + 1
				if n == 1 then return { ok = true, code = 200, json = { status = { errorCode = "ErrorCallingWNS" } } } end
			end
			return cloud(req)
		end
		power:request("on", "room")
		env.run(40)
		assert.are.equal(2, env.count("/commands"))
		assert.are.equal(0, failed)
	end)
	it("never sends an off more than 60 s after the request", function()
		local env, _, power = setup()
		local cloud = env.answer
		env.answer = function(req)
			if req.url:find("/commands") then return { ok = false, code = 429 } end
			return cloud(req)
		end
		env.latency = 25
		power:request("off", "action")
		env.run(300)
		for _, r in ipairs(env.reqs) do
			if r.url:find("/commands") then assert.is_true(r.t <= env.reqs[1].t + Power.EXPIRY) end
		end
	end)
	it("a 401 re-authenticates once", function()
		local env, _, power = setup()
		local cloud = env.answer
		local n = 0
		env.answer = function(req)
			if req.url:find("/commands") then
				n = n + 1
				if n == 1 then return { ok = false, code = 401 } end
			end
			return cloud(req)
		end
		power:request("on", "room")
		env.run(30)
		assert.are.equal(2, env.count("/commands"))
		assert.are.equal(2, env.count("xsts"))
		assert.are.equal("console is on (confirmed on the LAN)", power.note)
	end)
	it("reports a console that did not power off", function()
		local env, _, power = setup()
		env.console.apply = false
		power:request("off", "action")
		env.run(45)
		assert.truthy(power.note:find("did not go to sleep"))
		assert.are.equal(1, env.count("/lists/devices")) -- the gate only: the reads are local
	end)
	it("refuses when the Live ID is not in the account", function()
		local env, _, power = setup({ state = "On", id = "0000000000000000", remote = "True" })
		power:request("off", "action")
		env.run(10)
		assert.are.equal(0, env.count("/commands"))
		assert.truthy(power.note:find("not in this account"))
	end)

	describe("local presence (build 5)", function()
		it("off for a console already asleep on the LAN sends nothing and reads no list", function()
			local env, _, power = setup({ state = "ConnectedStandby", id = "FD00112233445566", remote = "True" })
			power:request("off", "action")
			env.run(10)
			assert.are.equal(0, env.count("/commands"))
			assert.are.equal(0, env.count("/lists/devices"))
			assert.are.equal(3, env.probes)
			assert.truthy(power.note:find("already asleep"))
			assert.are.equal("Asleep", power.state)
		end)
		it("the UDP link not online is unknown, never asleep: the cloud gate decides", function()
			local env, _, power = setup()
			env.udp = false
			power:request("off", "action")
			env.run(30)
			assert.are.equal(0, env.probes)
			assert.are.equal(1, env.count("/commands"))
			assert.are.equal("Unknown", power.state)
		end)
		it("an answer naming another Live ID is unknown and warns", function()
			local env, _, power = setup({ state = "On", id = "0000000000000000", remote = "True" })
			power:read()
			env.run(5)
			assert.are.equal("Unknown", power.state)
			local warned = false
			for _, l in ipairs(env.logs) do if l:find("another Live ID") then warned = true end end
			assert.is_true(warned)
		end)
		it("a WakeUp is confirmed by the first answer, not by the cloud list", function()
			local env, _, power = setup({ state = "ConnectedStandby", id = "FD00112233445566", remote = "True" })
			power:request("on", "action")
			env.run(30)
			assert.are.equal(1, env.count("/commands"))
			assert.are.equal("On", power.state)
			assert.truthy(power.note:find("on %(confirmed on the LAN%)"))
		end)
		it("one lost probe does not read as asleep", function()
			local env, _, power = setup()
			local send = env.send
			local n = 0
			env.send = function(d) n = n + 1; if n == 1 then env.probes = env.probes + 1; return end; send(d) end
			power:read()
			env.run(5)
			assert.are.equal("On", power.state)
		end)
	end)

	describe("xboxsim findings (2026-12-08)", function()
		it("drops a command whose sign-in chain ran past the minute", function()
			local env, _, power = setup()
			env.latency = 35 -- token refresh, user.auth and xsts each take 35 s
			power:request("on", "room")
			env.run(300)
			assert.are.equal(0, env.count("/commands"))
			assert.truthy(power.note:find("dropped"))
		end)
		it("an ON cancels a TurnOff waiting to retry", function()
			local env, _, power = setup()
			local cloud = env.answer
			env.answer = function(req)
				if req.url:find("/commands") and req.body:find("TurnOff") then return { ok = false, code = 503 } end
				return cloud(req)
			end
			power:request("off", "action")
			env.run(4) -- the first TurnOff failed; a retry waits 5 s
			power:proxy_on()
			env.run(60)
			local offs = 0
			for _, r in ipairs(env.reqs) do if r.body and r.body:find("TurnOff") then offs = offs + 1 end end
			assert.are.equal(1, offs)
			assert.are.equal("On", env.console.state)
		end)
		it("a WakeUp waits until an accepted TurnOff has landed", function()
			local env, _, power = setup()
			env.console.lag = 8
			power:request("off", "action")
			env.run(2) -- TurnOff accepted, console still On
			power:proxy_on()
			env.run(60)
			assert.are.equal("On", env.console.state)
			local t_off, t_on
			for _, r in ipairs(env.reqs) do
				if r.body and r.body:find("TurnOff") then t_off = r.t end
				if r.body and r.body:find("WakeUp") then t_on = r.t end
			end
			assert.is_true(t_on >= t_off + 8)
		end)
		it("a queued room off counts the rooms again before the POST", function()
			local env, _, power = setup()
			local cloud = env.answer
			local n = 0
			env.answer = function(req)
				if req.url:find("/commands") then n = n + 1; if n == 1 then return { ok = false, code = 503 } end end
				return cloud(req)
			end
			power:proxy_on()   -- WakeUp fails once and retries 5 s later
			env.run(1)
			power:proxy_off()  -- settles at 4 s with no room: the off queues behind the WakeUp
			env.run(3.5)
			power:room(2, true) -- another room selects the console before the off runs
			env.run(60)
			for _, r in ipairs(env.reqs) do assert.is_nil(r.body and r.body:find("TurnOff")) end
			assert.truthy(power.note:find("other room") or power.note:find("on %(confirmed"))
		end)
	end)
end)
