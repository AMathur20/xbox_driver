-- Integration tests for src/xbox_driver/driver.lua against fake_c4 (3 proxies, WebView, MSP).
package.path = "src/xbox_driver/?.lua;tests/?.lua;" .. package.path
local fake = require("helpers.fake_c4")
local util = require("xbox.util")

describe("xbox_driver integration", function()
	local real_print

	before_each(function()
		real_print = _G.print
		_G.print = function() end
	end)

	after_each(function()
		_G.print = real_print
	end)

	it("initializes cleanly, registers variables, handles WebView OPEN with preview guard, and cleans up on destroy", function()
		local env, c4 = fake.load_driver("xbox_driver", {
			["Xbox IP Address"] = "192.168.1.50",
			["Live ID"] = "FD00112233445566",
			["Debug Mode"] = "Off",
		})
		if type(env.OnDriverInit) == "function" then
			fake.as(env, env.OnDriverInit)
		end
		if type(env.OnDriverLateInit) == "function" then
			fake.as(env, env.OnDriverLateInit)
		end

		assert.is_table(c4.variables["POWER_STATE"])
		assert.is_table(c4.variables["AWAKE"])
		assert.is_table(c4.variables["LIVE_ID"])

		-- WebView OPEN in preview mode MUST push SNAPSHOT but MUST NOT fire Controls Tab Pressed
		local open_preview = util.b64_encode(util.json_encode({
			action = "OPEN",
			session = "prev-1",
			preview = true,
			payload = { tab = "remote" },
		}))
		fake.as(env, env.ExecuteCommand, "XBOX_CMD", { DATA = open_preview })

		local saw_snapshot = false
		for _, m in ipairs(c4.ui_messages) do
			if m.command == "XBOX_UI" and m.params and m.params.SNAPSHOT then
				saw_snapshot = true
			end
		end
		assert.is_true(saw_snapshot)
		for _, ev in ipairs(c4.events_fired) do
			assert.are_not.equal("Controls Tab Pressed", ev)
		end

		-- Non-preview OPEN fires Controls Tab Pressed
		local open_nav = util.b64_encode(util.json_encode({
			action = "OPEN",
			session = "nav-1",
			preview = false,
			payload = { tab = "remote" },
		}))
		fake.as(env, env.ExecuteCommand, "XBOX_CMD", { DATA = open_nav })
		local saw_controls_event = false
		for _, ev in ipairs(c4.events_fired) do
			if ev == "Controls Tab Pressed" then saw_controls_event = true end
		end
		assert.is_true(saw_controls_event)

		-- Power Toggle and LS/RS Press Button commands execute cleanly without error
		fake.as(env, env.ExecuteCommand, "Power Toggle", {})
		fake.as(env, env.ExecuteCommand, "Press Button", { Button = "LS" })
		fake.as(env, env.ExecuteCommand, "Press Button", { Button = "RS" })

		-- Clean teardown
		if type(env.OnDriverDestroyed) == "function" then
			fake.as(env, env.OnDriverDestroyed)
		end
	end)
end)
