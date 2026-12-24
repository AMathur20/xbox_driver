-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
--
-- Clean-room multi-room automation, volume routing, and Watch/Navigator visibility manager.
-- Zero direct C4 calls (injected env); strict Lua 5.1.
--
-- Responsibilities:
--   * Auto Room On ("Off"/"On"): selects Xbox in configured rooms when console wakes externally
--     (with own-command suppression so Control4-initiated wakes do not double-select).
--   * Auto Room Off ("Disabled"|"Immediately"|"30 seconds"|"1 minute"|"5 minutes"|"10 minutes"):
--     when console sleeps, turns off only configured rooms STILL watching the Xbox when timer fires.
--   * Opening Controls Turns On Room ("Yes"/"No"): selects Xbox in active/own room when WebView opens
--     (never in Composer Preview mode).
--   * Show Controller In Watch ("Yes"/"No"): ensures proxy 5002 is visible once per room containing
--     proxy 5001; toggling No -> Yes resets tracking and re-applies.
--   * Virtual Switcher (5003) Auto-Hide: hidden in every room at init & Refresh Navigators.
--   * Room Volume Control & Live Feedback: tracks CURRENT_VOLUME, IS_MUTED, POWER_STATE,
--     CURRENT_SELECTED_DEVICE across watched rooms and routes volume/mute commands.

local num = require("common.num")

local Room = {}
Room.__index = Room

Room.OWN_COMMAND_GUARD_SEC = 20

Room.OFF_DELAY_SECONDS = {
	["Disabled"] = nil,
	["Immediately"] = 0,
	["30 seconds"] = 30,
	["1 minute"] = 60,
	["5 minutes"] = 300,
	["10 minutes"] = 600,
}

-- env:
--   now() -> epoch seconds
--   after(sec, fn) -> cancel_fn
--   log(level, fmt, ...)
--   select_device(room_id, device_id)
--   room_off(room_id)
--   send_room_cmd(room_id, cmd, params)
--   set_room_device_hidden(room_id, device_id, hidden_bool) -- optional visibility API
--   is_device_visible_in_room(room_id, device_id) -> bool   -- optional visibility query
--   all_room_ids() -> { id1, id2, ... }
--   get_room_name(room_id) -> string
--   own_room_id() -> number|nil
--   proxy_ids() -> { msp = id, uibutton = id, switcher = id }
--   store { get(k), set(k, v) }
--   on_room_state_changed(active_room_state)
--   on_xbox_selected(room_id)
function Room.new(env)
	local self = setmetatable({
		env = env,
		rooms = {},              -- [room_id] = { id, name, power_on, selected_device, volume, muted }
		auto_rooms = {},         -- ordered list of room IDs from Auto Room(s) Select
		auto_room_on = false,
		auto_room_off_delay = nil, -- nil = Disabled, else seconds >= 0
		opening_controls_turns_on = true,
		show_controller_in_watch = true,
		last_show_controller = nil,
		power_state = nil,       -- "awake" | "asleep" | nil
		own_cmd_until = 0,
		own_cmd_kind = nil,
		off_timer = nil,
		last_active_room = nil,
		controller_shown_rooms = {}, -- persisted map of room_ids already initialized
	}, Room)
	return self
end

local function parse_csv_ids(csv)
	local out, seen = {}, {}
	if type(csv) ~= "string" then return out end
	for tok in csv:gmatch("[^,%s]+") do
		local id = num.int(tok, 1, 2147483647)
		if id and not seen[id] then
			seen[id] = true
			out[#out + 1] = id
		end
	end
	return out
end

function Room:load_persisted()
	if not self.env.store then return end
	local raw = self.env.store.get("ctrl_shown_rooms")
	self.controller_shown_rooms = {}
	for _, id in ipairs(parse_csv_ids(raw or "")) do
		self.controller_shown_rooms[id] = true
	end
end

local function save_shown_rooms(self)
	if not self.env.store then return end
	local ids = {}
	for id, v in pairs(self.controller_shown_rooms) do
		if v then ids[#ids + 1] = tostring(id) end
	end
	table.sort(ids)
	self.env.store.set("ctrl_shown_rooms", table.concat(ids, ","))
end

function Room:is_xbox_device(dev_id)
	local d = tonumber(dev_id)
	if not d or d == 0 then return false end
	local p = self.env.proxy_ids and self.env.proxy_ids() or {}
	return d == tonumber(p.msp) or d == tonumber(p.uibutton) or d == tonumber(p.switcher)
end

local function ensure_room(self, room_id)
	local rid = tonumber(room_id)
	if not rid then return nil end
	local r = self.rooms[rid]
	if not r then
		local name = self.env.get_room_name and self.env.get_room_name(rid) or ("Room " .. tostring(rid))
		r = {
			id = rid,
			name = name,
			power_on = false,
			power_known = false,
			selected_device = 0,
			volume = 0,
			muted = false,
			has_volume_control = true,
		}
		self.rooms[rid] = r
	end
	return r
end

-- Configure from Composer properties.
-- cfg = { auto_room_on, auto_room_off, auto_rooms_csv, opening_controls_turns_on, show_controller_in_watch }
function Room:configure(cfg)
	cfg = cfg or {}
	self.auto_room_on = (cfg.auto_room_on == true or cfg.auto_room_on == "On")
	if type(cfg.auto_room_off) == "string" then
		self.auto_room_off_delay = Room.OFF_DELAY_SECONDS[cfg.auto_room_off]
	else
		self.auto_room_off_delay = nil
	end
	self.auto_rooms = parse_csv_ids(cfg.auto_rooms_csv or "")
	self.opening_controls_turns_on = not (cfg.opening_controls_turns_on == false or cfg.opening_controls_turns_on == "No")

	local want_show = not (cfg.show_controller_in_watch == false or cfg.show_controller_in_watch == "No")
	local toggled_on = (self.last_show_controller == false and want_show == true)
	self.show_controller_in_watch = want_show
	self.last_show_controller = want_show

	if toggled_on then
		self.controller_shown_rooms = {}
		save_shown_rooms(self)
		self:sync_navigator_visibility()
	elseif not want_show then
		self:sync_navigator_visibility()
	end
end

function Room:target_auto_rooms()
	if #self.auto_rooms > 0 then return self.auto_rooms end
	local own = self.env.own_room_id and self.env.own_room_id()
	if own then return { own } end
	return {}
end

function Room:note_own_command(kind)
	self.own_cmd_kind = kind
	self.own_cmd_until = self.env.now() + Room.OWN_COMMAND_GUARD_SEC
end

function Room:clear_own_command(kind)
	if not kind or self.own_cmd_kind == kind then
		self.own_cmd_kind = nil
		self.own_cmd_until = 0
	end
end

local function cancel_off_timer(self)
	if self.off_timer then
		self.off_timer()
		self.off_timer = nil
	end
end

local function execute_auto_room_off(self)
	self.off_timer = nil
	if self.power_state == "awake" then return end
	local targets = self:target_auto_rooms()
	for _, rid in ipairs(targets) do
		local r = self.rooms[rid]
		if r and self:is_xbox_device(r.selected_device) then
			self.env.log("info", "room: auto room off -> turning off room %d (%s)", rid, r.name)
			pcall(self.env.room_off, rid)
		end
	end
end

-- Called when console power state transitions ("awake" | "asleep" | nil).
function Room:on_console_power(state, is_baseline)
	local prev = self.power_state
	self.power_state = state

	if is_baseline or prev == nil then return end

	if state == "awake" then
		cancel_off_timer(self)
		if prev == "asleep" and self.auto_room_on then
			local own_wake = (self.own_cmd_kind == "on" and self.env.now() <= self.own_cmd_until)
			if own_wake then
				self.env.log("debug", "room: ignoring own wake for Auto Room On")
			else
				local p = self.env.proxy_ids and self.env.proxy_ids() or {}
				local target_dev = tonumber(p.msp) or tonumber(p.uibutton)
				if target_dev then
					for _, rid in ipairs(self:target_auto_rooms()) do
						self.env.log("info", "room: auto room on -> selecting Xbox in room %d", rid)
						pcall(self.env.select_device, rid, target_dev)
					end
				end
			end
		end
	elseif state == "asleep" then
		if prev == "awake" and self.auto_room_off_delay ~= nil then
			cancel_off_timer(self)
			if self.auto_room_off_delay <= 0 then
				execute_auto_room_off(self)
			else
				self.env.log("info", "room: auto room off scheduled in %d s", self.auto_room_off_delay)
				self.off_timer = self.env.after(self.auto_room_off_delay, function()
					execute_auto_room_off(self)
				end)
			end
		end
	end
end

-- Room variable update handler (from OnWatchedVariableChanged / initial GetDeviceVariable baseline).
-- var_name: "CURRENT_SELECTED_DEVICE" | "POWER_STATE" | "CURRENT_VOLUME" | "IS_MUTED"
function Room:on_room_var(room_id, var_name, value, is_baseline)
	local r = ensure_room(self, room_id)
	if not r then return end
	local changed = false

	if var_name == "CURRENT_SELECTED_DEVICE" then
		local dev = tonumber(value) or 0
		local was_xbox = self:is_xbox_device(r.selected_device)
		local is_xbox = self:is_xbox_device(dev)
		if r.selected_device ~= dev then
			r.selected_device = dev
			changed = true
		end
		if is_xbox then
			self.last_active_room = r.id
			if not was_xbox and not is_baseline and self.env.on_xbox_selected then
				self.env.on_xbox_selected(r.id)
			end
		end
	elseif var_name == "POWER_STATE" then
		local on = (tostring(value) == "1" or tostring(value):lower() == "true")
		r.power_known = true
		if r.power_on ~= on then
			r.power_on = on
			changed = true
		end
	elseif var_name == "CURRENT_VOLUME" then
		local vol = num.clamp(value, 0, 100, r.volume)
		if r.volume ~= vol then
			r.volume = vol
			changed = true
		end
	elseif var_name == "IS_MUTED" then
		local muted = (tostring(value) == "1" or tostring(value):lower() == "true")
		if r.muted ~= muted then
			r.muted = muted
			changed = true
		end
	elseif var_name == "HAS_VOLUME_CONTROL" then
		local has_vol = (tostring(value) == "1" or tostring(value):lower() == "true")
		if r.has_volume_control ~= has_vol then
			r.has_volume_control = has_vol
			changed = true
		end
	end

	if changed and self.env.on_room_state_changed then
		self.env.on_room_state_changed(self:get_active_room_state())
	end
end

-- Determine which room should be controlled for Volume & Controls UI.
function Room:active_room_id(preferred_room_id)
	local pref = tonumber(preferred_room_id)
	if pref and self.rooms[pref] then return pref end
	-- 1. Any room currently watching the Xbox.
	if self.last_active_room and self.rooms[self.last_active_room]
		and self:is_xbox_device(self.rooms[self.last_active_room].selected_device) then
		return self.last_active_room
	end
	for rid, r in pairs(self.rooms) do
		if self:is_xbox_device(r.selected_device) then return rid end
	end
	-- 2. First configured Auto Room, else own room.
	if #self.auto_rooms > 0 then return self.auto_rooms[1] end
	return self.env.own_room_id and self.env.own_room_id() or nil
end

function Room:get_active_room_state(preferred_room_id)
	local rid = self:active_room_id(preferred_room_id)
	if not rid then
		return {
			roomId = 0,
			name = "Room",
			roomName = "",
			volume = 0,
			level = 0,
			muted = false,
			powerOn = false,
			enabled = false,
			xboxSelected = false,
			hasVolumeControl = false,
			disabledReason = "The Xbox isn't selected in this room",
		}
	end
	local r = ensure_room(self, rid)
	local xbox_selected = self:is_xbox_device(r.selected_device) and (not r.power_known or r.power_on)
	local has_vol = (r.has_volume_control ~= false)
	local enabled = xbox_selected and has_vol
	local reason = ""
	if not xbox_selected then
		reason = "The Xbox isn't selected in this room"
	elseif not has_vol then
		reason = "No Volume Control"
	end
	return {
		roomId = r.id,
		name = r.name,
		roomName = r.name,
		volume = r.volume,
		level = r.volume,
		muted = r.muted,
		powerOn = r.power_on,
		enabled = enabled,
		xboxSelected = xbox_selected,
		hasVolumeControl = has_vol,
		disabledReason = reason,
	}
end

function Room:rooms_watching_xbox()
	local count = 0
	for _, r in pairs(self.rooms) do
		if self:is_xbox_device(r.selected_device) then count = count + 1 end
	end
	return count
end

-- Called when a Navigator user opens the Controls WebView (never called in Preview mode).
function Room:on_controls_opened(preferred_room_id)
	if not self.opening_controls_turns_on then return end
	local rid = self:active_room_id(preferred_room_id)
	if not rid then return end
	local r = ensure_room(self, rid)
	if self:is_xbox_device(r.selected_device) then return end
	local p = self.env.proxy_ids and self.env.proxy_ids() or {}
	local target_dev = tonumber(p.msp) or tonumber(p.uibutton)
	if target_dev then
		self.env.log("info", "room: opening controls -> selecting Xbox in room %d (%s)", rid, r.name)
		pcall(self.env.select_device, rid, target_dev)
	end
end

-- Route WebView volume commands to the active Control4 room.
function Room:volume_command(cmd, level, preferred_room_id)
	local st = self:get_active_room_state(preferred_room_id)
	if not st or not st.roomId or st.roomId == 0 then
		return false, (st and st.disabledReason and st.disabledReason ~= "") and st.disabledReason or "No active room"
	end
	if not st.enabled then
		return false, st.disabledReason ~= "" and st.disabledReason or "Volume unavailable"
	end
	local rid = st.roomId
	if cmd == "up" then
		self.env.send_room_cmd(rid, "PULSE_VOL_UP", {})
	elseif cmd == "down" then
		self.env.send_room_cmd(rid, "PULSE_VOL_DOWN", {})
	elseif cmd == "mute" then
		self.env.send_room_cmd(rid, "MUTE_TOGGLE", {})
	elseif cmd == "set" then
		local v = num.int(level, 0, 100)
		if not v then return false, "Invalid volume level" end
		self.env.send_room_cmd(rid, "SET_VOLUME_LEVEL", { LEVEL = v })
	else
		return false, "Unknown volume command: " .. tostring(cmd)
	end
	return true
end

-- Hide Virtual Switcher (5003) in all rooms and manage Xbox Controller (5002) Watch visibility.
function Room:sync_navigator_visibility()
	if not self.env.all_room_ids or not self.env.set_room_device_hidden then return end
	local p = self.env.proxy_ids and self.env.proxy_ids() or {}
	local rooms = self.env.all_room_ids() or {}
	local dirty = false

	for _, rid in ipairs(rooms) do
		-- Always hide Virtual Switcher (5003).
		if p.switcher then
			pcall(self.env.set_room_device_hidden, rid, p.switcher, true)
		end
		-- Manage Xbox Controller (5002) visibility.
		if p.uibutton then
			if self.show_controller_in_watch then
				local msp_visible = true
				if p.msp and self.env.is_device_visible_in_room then
					local ok, vis = pcall(self.env.is_device_visible_in_room, rid, p.msp)
					if ok then msp_visible = vis end
				end
				if msp_visible and not self.controller_shown_rooms[rid] then
					pcall(self.env.set_room_device_hidden, rid, p.uibutton, false)
					self.controller_shown_rooms[rid] = true
					dirty = true
				end
			else
				pcall(self.env.set_room_device_hidden, rid, p.uibutton, true)
			end
		end
	end

	if dirty then save_shown_rooms(self) end
end

function Room:stop()
	cancel_off_timer(self)
end

return Room
