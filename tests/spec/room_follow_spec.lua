-- Unit tests for xbox/room.lua (multi-room Auto Room On/Off, WebView turn-on, Watch visibility, volume).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Room = require("xbox.room")

describe("xbox.room", function()
	local function setup(opts)
		opts = opts or {}
		local env = fake.new()
		local cmds = {}
		local hidden = {}
		env.send_room_cmd = function(room_id, cmd, params)
			cmds[#cmds + 1] = { room = room_id, cmd = cmd, params = params }
		end
		env.select_device = function(room_id, dev_id)
			cmds[#cmds + 1] = { room = room_id, cmd = "SELECT_VIDEO_DEVICE", deviceid = dev_id }
		end
		env.room_off = function(room_id)
			cmds[#cmds + 1] = { room = room_id, cmd = "ROOM_OFF" }
		end
		env.set_room_device_hidden = function(room_id, dev_id, is_hidden)
			hidden[#hidden + 1] = { room = room_id, dev = dev_id, hidden = is_hidden }
		end
		env.all_room_ids = function() return { 7, 8 } end
		env.is_device_visible_in_room = function(rid, dev_id)
			return rid == 7 and dev_id == 5001
		end
		env.own_room_id = function() return 7 end
		env.proxy_ids = function() return { msp = 5001, uibutton = 5002, switcher = 5003 } end
		local room = Room.new(env)
		return env, room, cmds, hidden
	end

	it("reports exact disabled reasons when Xbox is not selected or room lacks volume control", function()
		local _, room, cmds = setup()
		-- Room 7 watching another source -> disabled with exact reason
		room:on_room_var(7, "POWER_STATE", "1", true)
		room:on_room_var(7, "CURRENT_SELECTED_DEVICE", "9999", true)
		room:on_room_var(7, "HAS_VOLUME_CONTROL", "1", true)
		local st1 = room:get_active_room_state(7)
		assert.is_false(st1.enabled)
		assert.is_false(st1.xboxSelected)
		assert.are.equal("The Xbox isn't selected in this room", st1.disabledReason)
		local ok1 = room:volume_command("up", nil, 7)
		assert.is_false(ok1)

		-- Room 7 selects Xbox (5001) but has no volume control -> "No Volume Control"
		room:on_room_var(7, "CURRENT_SELECTED_DEVICE", "5001", false)
		room:on_room_var(7, "HAS_VOLUME_CONTROL", "0", false)
		local st2 = room:get_active_room_state(7)
		assert.is_false(st2.enabled)
		assert.is_true(st2.xboxSelected)
		assert.is_false(st2.hasVolumeControl)
		assert.are.equal("No Volume Control", st2.disabledReason)

		-- Room 7 has volume control -> enabled & forwards commands
		room:on_room_var(7, "HAS_VOLUME_CONTROL", "1", false)
		room:on_room_var(7, "CURRENT_VOLUME", "45", false)
		local st3 = room:get_active_room_state(7)
		assert.is_true(st3.enabled)
		assert.are.equal(45, st3.level)
		assert.are.equal("", st3.disabledReason)
		local ok3 = room:volume_command("set", 50, 7)
		assert.is_true(ok3)
		assert.is_true(#cmds >= 1)
	end)

	it("only unhides Xbox Controller (5002) in rooms where MSP (5001) is visible", function()
		local _, room, _, hidden = setup()
		room:sync_navigator_visibility()
		local shown_5002_rooms = {}
		for _, h in ipairs(hidden) do
			if h.dev == 5002 and h.hidden == false then
				shown_5002_rooms[h.room] = true
			end
		end
		assert.is_true(shown_5002_rooms[7])
		assert.is_nil(shown_5002_rooms[8])
	end)
end)
