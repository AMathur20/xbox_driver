-- Unit tests for xbox/xccs.lua (devices, storage hysteresis, installedApps, Shell/Media/Power commands).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Auth = require("xbox.auth")
local Xccs = require("xbox.xccs")

describe("xbox.xccs", function()
	local function setup(console)
		local env = fake.new()
		env.answer = fake.cloud(env, console)
		env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
		env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
		local auth = Auth.new(env)
		auth:load()
		env.auth = auth
		env.live_id = function() return "FD00112233445566" end
		env.session_id = function() return "sess-1" end
		local events = { low = 0, ok = 0, changes = 0 }
		env.on_storage_change = function() events.changes = events.changes + 1 end
		env.on_storage_low = function() events.low = events.low + 1 end
		env.on_storage_ok = function() events.ok = events.ok + 1 end
		local xccs = Xccs.new(env)
		return env, xccs, events
	end

	it("lists devices, normalizes consoleType, and parses storage", function()
		local env, xccs = setup()
		local got
		xccs:list_devices(function(ok, devs) got = { ok = ok, devs = devs } end)
		env.run(5)
		assert.is_true(got.ok)
		assert.are.equal(1, #got.devs)
		assert.are.equal("Xbox Series X", got.devs[1].console_type)
		assert.are.equal("xbox_series_x", got.devs[1].console_model_key)
		local st = xccs:get_storage()
		assert.is_true(st.default_free_gb > 180)
		assert.is_false(st.low)
	end)

	it("triggers edge-based Storage Low and +5 GB hysteresis Storage OK", function()
		local gb = 1024 * 1024 * 1024
		local env, xccs, events = setup({
			state = "On",
			id = "FD00112233445566",
			remote = "True",
			freeBytes = 40 * gb,
			totalBytes = 800 * gb,
		})
		xccs:set_storage_threshold_gb(50)
		xccs:poll_storage()
		env.run(5)
		assert.are.equal(1, events.low)
		assert.are.equal(0, events.ok)

		-- 52 GB is above 50 GB, but below 50 + 5 GB hysteresis -> still low, no Storage OK yet
		env.console.freeBytes = 52 * gb
		xccs:poll_storage()
		env.run(5)
		assert.are.equal(1, events.low)
		assert.are.equal(0, events.ok)

		-- 56 GB >= 50 + 5 GB -> fires Storage OK once
		env.console.freeBytes = 56 * gb
		xccs:poll_storage()
		env.run(5)
		assert.are.equal(1, events.ok)
	end)

	it("lists installed apps separated into games and apps, and launches/terminates/goes home", function()
		local env, xccs = setup()
		local apps
		xccs:list_installed_apps(function(ok, res) if ok then apps = res end end)
		env.run(5)
		assert.is_table(apps)
		assert.are.equal(1, #apps.games)
		assert.are.equal(1, #apps.apps)
		assert.are.equal("Halo Infinite", apps.games[1].name)

		local launched, homed, media_ok
		xccs:launch_app("9PP5G1F0C2B6", function(ok) launched = ok end)
		xccs:go_home(function(ok) homed = ok end)
		xccs:media_command("Play", function(ok) media_ok = ok end)
		env.run(5)
		assert.is_true(launched)
		assert.is_true(homed)
		assert.is_true(media_ok)
		assert.are.equal(3, env.count("/commands"))
	end)
end)
