-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: rewritten for xbox_driver v2.0 IP-only 3-proxy manifest (5001/5002/5003, 11 connections, WebView/Preview, 10 actions/commands, 31 events, runtime variables).
--
-- Frozen manifest & contract spec for src/xbox_driver/driver.xml and src/xbox_driver/driver.lua.
local function read(path)
	local f = assert(io.open(path, "rb"))
	local s = f:read("*a")
	f:close()
	return s
end

local xml = read("src/xbox_driver/driver.xml")
local lua = read("src/xbox_driver/driver.lua")

local function block(tag)
	return assert(xml:match("<" .. tag .. ">(.-)</" .. tag .. ">"), "no <" .. tag .. ">")
end

describe("xbox_driver v2.0 manifest frame", function()
	it("declares all 3 proxies (5001 media_service, 5002 uibutton, 5003 avswitch)", function()
		assert.truthy(xml:find('<proxy[^>]*proxybindingid="5001"[^>]*>media_service</proxy>'))
		assert.truthy(xml:find('<proxy[^>]*proxybindingid="5002"[^>]*>uibutton</proxy>'))
		assert.truthy(xml:find('<proxy[^>]*proxybindingid="5003"[^>]*>avswitch</proxy>'))
	end)

	it("declares web_view_url on 5002, mobile_web_view_enabled, and Composer preview tab", function()
		assert.truthy(xml:find("controller://driver/xbox_driver/remote/index.html%?tab=remote"))
		assert.truthy(xml:find("<mobile_web_view_enabled>True</mobile_web_view_enabled>"))
		assert.truthy(xml:find('file="remote/preview.html"', 1, true))
	end)

	it("declares all 11 IP-only connections (proxies 5001-5003, autobinds, outputs; no IR binding)", function()
		local seen = {}
		local count = 0
		for c in block("connections"):gmatch("<connection[^>]*>(.-)</connection>") do
			local id = c:match("<id>(%d+)</id>")
			if id then
				seen[tonumber(id)] = true
				count = count + 1
			end
		end
		assert.are.equal(11, count)
		assert.is_nil(seen[2], "unexpected legacy IR connection 2")
		for _, id in ipairs({ 5001, 5002, 5003, 2002, 1002, 4002, 3002, 3105, 3300, 2000, 4000 }) do
			assert.is_true(seen[id] == true, "missing connection " .. tostring(id))
		end
	end)

	it("declares all 31 programming events", function()
		local events = {}
		for body in block("events"):gmatch("<event>(.-)</event>") do
			local id = tonumber(body:match("<id>%s*(%d+)%s*</id>"))
			local name = body:match("<name>(.-)</name>")
			if id then events[id] = name end
		end
		assert.are.equal("Console Woke", events[1])
		assert.are.equal("Console Slept", events[2])
		assert.are.equal("Achievement Unlocked", events[13])
		assert.are.equal("Storage Low", events[14])
		assert.are.equal("Storage OK", events[15])
		assert.are.equal("Gamer 1 Came Online", events[16])
		assert.are.equal("Gamer 4 Stopped Gaming", events[31])
	end)

	it("declares all 10 Composer actions and 10 programming commands", function()
		local actions_block = block("actions")
		for _, name in ipairs({
			"Discover Consoles", "Sign In", "Sign Out", "Reconnect",
			"Refresh Games and Apps", "Display Games and Apps", "Display Status",
			"Display Diagnostics", "Display Extended Diagnostics", "Display Related Diagnostics",
		}) do
			assert.truthy(actions_block:find(name, 1, true), "missing action " .. name)
		end

		local cmds_block = block("commands")
		for _, name in ipairs({
			"Power On", "Power Off", "Power Toggle", "Restart", "Go Home", "Press Button",
			"Media Command", "Launch App", "Send Text", "Reconnect",
		}) do
			assert.truthy(cmds_block:find(name, 1, true), "missing command " .. name)
		end
		assert.is_nil(cmds_block:find("Send IR Code", 1, true))
		assert.is_nil(xml:find("<ircodes>", 1, true))
		assert.is_nil(xml:find("IR_OUT", 1, true))
	end)

	it("registers all required runtime device variables in driver.lua", function()
		for _, var in ipairs({
			"POWER_STATE", "AWAKE", "LIVE_ID", "CURRENT_APP", "IS_GAMING", "PLAYBACK_STATE", "MEDIA_TITLE",
			"GAMERSCORE", "LAST_ACHIEVEMENT", "STORAGE_FREE_GB", "STORAGE_FREE_PERCENT", "STORAGE_LOW",
			"GAMER_1_GAMERTAG", "GAMER_1_ONLINE", "GAMER_4_GAMING",
		}) do
			assert.truthy(lua:find('"' .. var .. '"', 1, true), "missing variable " .. var)
		end
	end)
end)
