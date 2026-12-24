-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0).
-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
-- Modified 2026 by amathur20: rewritten for IP-only 3-proxy architecture (5001 media_service,
-- 5002 uibutton WebView, 5003 avswitch), HTML5 WebView XBOX_CMD/XBOX_UI bridge, multi-room volume
-- & Watch visibility, broadcast 0xDD02 wake, and Xbox Live social/achievements/XCCS/catalog modules.
--
-- Control4 Xbox Driver (3-proxy architecture: 5001 media_service, 5002 uibutton, 5003 avswitch).
-- Strict Lua 5.1; all protocol/cloud/room logic lives in modular xbox/*.lua files.

local PROXY_MSP = 5001
local PROXY_UI = 5002
local PROXY_SWITCH = 5003
local BINDING_UDP = 6001
local BINDING_BCAST = 6004
local SG_PORT = 5050
local DRIVER_VERSION = "2.0.0"

local util = require("xbox.util")
local http = require("xbox.http")
local Auth = require("xbox.auth")
local Power = require("xbox.power")
local Presence = require("xbox.presence")
local Finder = require("xbox.finder")
local Follow = require("xbox.follow")
local Monitor = require("xbox.monitor")
local Remote = require("xbox.remote")
local Room = require("xbox.room")
local Xccs = require("xbox.xccs")
local Catalog = require("xbox.xbl_catalog")
local Social = require("xbox.xbl_social")
local Achievements = require("xbox.xbl_achievements")

-- Single state table keeps main-chunk locals and function upvalues far below Lua 5.1 limits.
local S = {
	debug_mode = "Off",
	debug_level = 3, -- 1=Error, 2=Warn, 3=Info, 4=Debug, 5=Trace
	debug_timer = nil,
	udp_online = false,
	udp_address = nil,
	bcast_connected = false,
	first_online = true,
	last_discovery = nil,
	parsed_from = nil,
	parsed_info = nil,
	proxy_ids = {},
	own_room = nil,
	room_var_map = {}, -- [room_id] = { [var_id] = var_name }
	ui_sessions = {},  -- [session_id] = { preview = bool, last_seen = epoch }
	ui_prune_timer = nil,
	keepalive_cancel = nil,
	icon_model = "xbox",
	last_app_name = "",
	last_title_id = nil,
	last_is_game = false,
	last_playback = "stopped",
	last_media_title = "",
	last_error = "",
	os_version = "",
	console_model = "",
	console_name = "",
	now_playing = {
		appName = "",
		titleId = 0,
		isGame = false,
		art = "",
		playbackStatus = "stopped",
		mediaType = "none",
		title = "",
		subtitle = "",
		positionSec = 0,
		durationSec = 0,
		rate = 1.0,
		updatedAt = 0,
	},
	keyboard = { active = false, prompt = "", maxLength = 256 },
	media_state = nil,
}

local LEVEL_RANK = { error = 1, warn = 2, info = 3, debug = 4, trace = 5 }
local LEVEL_PROP = { Error = 1, Warn = 2, Info = 3, Debug = 4, Trace = 5 }

local function redact(line)
	if type(line) ~= "string" then return "" end
	line = line:gsub("XBL3%.0 x=%S+", "XBL3.0 x=<redacted>")
	line = line:gsub("([\"']?[Rr]efresh_[Tt]oken[\"']?%s*[:=]%s*[\"']?)[^\"'%s&,}%]]+", "%1<redacted>")
	line = line:gsub("([\"']?[Aa]ccess_[Tt]oken[\"']?%s*[:=]%s*[\"']?)[^\"'%s&,}%]]+", "%1<redacted>")
	line = line:gsub("([\"']?[Rr]ps[Tt]icket[\"']?%s*[:=]%s*[\"']?)[^\"'%s&,}%]]+", "%1<redacted>")
	return (line:gsub("[%w%-_%.%+/=]+", function(w)
		if #w >= 48 then return "<redacted>" end
	end))
end

local function log(level, fmt, ...)
	local rank = LEVEL_RANK[level] or 3
	if S.debug_mode == "Off" and rank > 1 then return end
	if S.debug_mode ~= "Off" and rank > S.debug_level then return end
	local ok, text = pcall(string.format, fmt, ...)
	local msg = redact(string.format("[xbox %s] %s", level, ok and text or tostring(fmt)))
	if S.debug_mode == "Print" or S.debug_mode == "Print and Log" or (S.debug_mode == "Off" and rank == 1) then
		print(msg)
	end
	if (S.debug_mode == "Log" or S.debug_mode == "Print and Log" or rank == 1) and C4 and C4.ErrorLog then
		pcall(C4.ErrorLog, C4, msg)
	end
end

local function now_sec()
	if C4 and C4.GetTime then
		local ok, ms = pcall(C4.GetTime, C4)
		if ok and tonumber(ms) then return tonumber(ms) / 1000 end
	end
	return os.time()
end

local function after(sec, fn)
	local ms = math.max(1, math.floor((tonumber(sec) or 0) * 1000 + 0.5))
	local t = C4:SetTimer(ms, function()
		local ok, err = pcall(fn)
		if not ok then log("error", "timer: %s", tostring(err)) end
	end, false)
	return function()
		if t then
			t:Cancel()
			t = nil
		end
	end
end

local function prop(name)
	return (type(Properties) == "table" and Properties[name]) or ""
end

local function set_prop(name, value)
	local s = tostring(value or "")
	if type(Properties) ~= "table" or Properties[name] ~= s then
		pcall(C4.UpdateProperty, C4, name, s)
	end
end

local function set_var(name, value)
	if type(value) == "boolean" then value = value and "1" or "0" end
	pcall(C4.SetVariable, C4, name, tostring(value == nil and "" or value))
end

local function fire_event(name)
	log("info", "event: %s", name)
	pcall(C4.FireEvent, C4, name)
end

local function set_last_error(msg)
	S.last_error = redact(tostring(msg or ""))
	set_prop("Last Error", S.last_error)
end

local function b64_enc(str)
	if C4 and C4.Base64Encode then
		local ok, out = pcall(C4.Base64Encode, C4, str)
		if ok and type(out) == "string" then return out end
	end
	return util.b64_encode(str)
end

local function b64_dec(str)
	if C4 and C4.Base64Decode then
		local ok, out = pcall(C4.Base64Decode, C4, str)
		if ok and type(out) == "string" then return out end
	end
	return util.b64_decode(str)
end

local store = {
	get = function(k)
		local ok, v = pcall(C4.PersistGetValue, C4, "xbox_" .. k, true)
		if not ok or v == nil or v == "" then return nil end
		return v
	end,
	set = function(k, v)
		if v == nil then
			pcall(C4.PersistDeleteValue, C4, "xbox_" .. k)
		else
			pcall(C4.PersistSetValue, C4, "xbox_" .. k, tostring(v), true)
		end
	end,
	del = function(k)
		pcall(C4.PersistDeleteValue, C4, "xbox_" .. k)
	end,
}

local function live_id()
	local id = util.trim(prop("Live ID")):upper()
	return id:match("^%x+$") and #id == 16 and id or nil
end

local function ip_address()
	local ip = util.trim(prop("Xbox IP Address"))
	return ip:match("^%d+%.%d+%.%d+%.%d+$") and ip or nil
end

local function session_id()
	local s = store.get("session_id")
	if not s then
		s = util.uuid(function(n) return math.random(0, n - 1) end)
		store.set("session_id", s)
	end
	return s
end

local function parse_storage_threshold(label)
	local n = tostring(label or ""):match("^(%d+)")
	return n and tonumber(n) or nil
end

--------------------------------------------------------------------------------
-- WebView UI Bridge (Driver -> UI via C4:SendDataToUI)
--------------------------------------------------------------------------------

local function has_active_ui_sessions()
	local t = now_sec()
	local any = false
	for sid, info in pairs(S.ui_sessions) do
		if t - (info.last_seen or 0) > 120 then
			S.ui_sessions[sid] = nil
		else
			any = true
		end
	end
	return any
end

local function stop_ui_prune_timer()
	if S.ui_prune_timer then
		S.ui_prune_timer()
		S.ui_prune_timer = nil
	end
end

local function ensure_ui_prune_timer()
	if S.ui_prune_timer then return end
	local function tick()
		S.ui_prune_timer = nil
		if has_active_ui_sessions() then
			S.ui_prune_timer = after(30, tick)
		else
			if S.remote and S.remote.set_keep_open then S.remote:set_keep_open(false) end
			if S.social then S.social:set_people_tab_open(false) end
		end
	end
	S.ui_prune_timer = after(30, tick)
end

local function build_device_view()
	local conn = "Disconnected"
	if S.remote and S.remote.is_ready and S.remote:is_ready() then
		conn = "Connected"
	elseif S.remote and (S.remote.state == "connecting" or S.remote.state == "joining" or S.remote.state == "settling") then
		conn = "Connecting"
	elseif S.power and S.power.state == "Asleep" then
		conn = "Asleep"
	end
	local accepts = true
	if S.parsed_info and S.parsed_info.accepts_anonymous ~= nil then
		accepts = S.parsed_info.accepts_anonymous
	end
	return {
		name = S.console_name ~= "" and S.console_name or (S.power and S.power.name or "Xbox"),
		model = S.console_model ~= "" and S.console_model or "Xbox",
		modelKey = S.icon_model or "xbox",
		osVersion = S.os_version or "",
		ip = ip_address() or "",
		liveId = live_id() or "",
		powerState = (S.power and S.power.state) or "Unknown",
		connection = conn,
		acceptsAnonymous = accepts,
		lastError = S.last_error or "",
	}
end

local function build_storage_view()
	local st = S.xccs and S.xccs.get_storage and S.xccs:get_storage() or nil
	if not st then
		return { freeGb = 0, totalGb = 0, freePct = 0, low = false, text = "", drives = util.EMPTY_ARRAY }
	end
	local drives = {}
	for i, d in ipairs(st.drives or {}) do
		drives[i] = {
			id = d.id or "",
			name = d.name or "Drive",
			isDefault = d.is_default == true,
			freeGb = d.free_gb or 0,
			totalGb = d.total_gb or 0,
			freePct = d.free_pct or 0,
		}
	end
	return {
		freeGb = st.default_free_gb or 0,
		totalGb = st.default_total_gb or 0,
		freePct = st.default_free_pct or 0,
		low = st.low == true,
		text = st.text or "",
		drives = #drives > 0 and drives or util.EMPTY_ARRAY,
	}
end

local function build_library_view()
	local lib = S.xccs and S.xccs.get_installed_apps and S.xccs:get_installed_apps() or nil
	local function map_list(src)
		if type(src) ~= "table" or #src == 0 then return util.EMPTY_ARRAY end
		local out = {}
		for i, item in ipairs(src) do
			local art = item.art or (S.catalog and S.catalog.get_cached_art and S.catalog:get_cached_art(item.id)) or ""
			out[i] = {
				id = item.id or "",
				name = item.name or "",
				art = art,
				isGame = item.is_game == true,
				sizeGb = item.size_bytes and math.floor((item.size_bytes / 1073741824) * 10 + 0.5) / 10 or 0,
			}
		end
		return out
	end
	return {
		loading = S.library_loading == true,
		updatedAt = lib and lib.updated_at or 0,
		games = map_list(lib and lib.games),
		apps = map_list(lib and lib.apps),
	}
end

local function build_people_view()
	local st = S.social and S.social.get_state and S.social:get_state() or nil
	local ach = S.achievements and S.achievements.get_last and S.achievements:get_last() or nil
	local gamers = {}
	for i = 1, 4 do
		local g = st and st.gamers and st.gamers[i] or nil
		gamers[i] = {
			slot = i,
			enabled = g and g.enabled == true or false,
			gamertag = g and g.gamertag or "",
			online = g and g.online == true or false,
			gaming = g and g.gaming == true or false,
			playing = g and g.playing or "",
			device = g and g.device or "",
			statusText = g and g.status_text or "",
		}
	end
	local function map_friends(list)
		if type(list) ~= "table" or #list == 0 then return util.EMPTY_ARRAY end
		local out = {}
		for i, f in ipairs(list) do
			out[i] = {
				xuid = f.xuid or "",
				gamertag = f.gamertag or "",
				gamerpic = f.gamerpic or "",
				state = f.state or "Offline",
				statusText = f.status_text or "",
				presenceText = f.status_text or "",
				lastSeen = f.last_seen or "",
				lastSeenText = f.last_seen_text or "",
				device = f.device or "",
			}
		end
		return out
	end
	local prof = st and st.profile or {}
	return {
		profile = {
			xuid = prof.xuid or (S.auth and S.auth.get_xuid and S.auth:get_xuid()) or "",
			gamertag = prof.gamertag or (S.auth and S.auth.get_gamertag and S.auth:get_gamertag()) or "",
			gamerpic = prof.gamerpic or "",
			gamerscore = tonumber(prof.gamerscore) or 0,
		},
		lastAchievement = ach and {
			name = ach.name or "",
			game = ach.game or "",
			description = ach.description or "",
			gamerscore = tonumber(ach.gamerscore) or 0,
			rarity = ach.rarity or "",
			iconUrl = ach.icon_url or "",
		} or nil,
		gamers = gamers,
		friends = {
			online = map_friends(st and st.friends and st.friends.online),
			offline = map_friends(st and st.friends and st.friends.offline),
			offlineMoreCount = (st and st.friends and st.friends.offline_more_count) or 0,
		},
	}
end

local function build_auth_view()
	local v = S.auth and S.auth:view() or {}
	return {
		status = v.raw_status or (S.auth and S.auth.status) or "none",
		statusText = v.status or "Not signed in",
		reason = v.reason or "",
		userCode = v.code or "",
		verificationUri = v.url or "",
		qrUrl = v.qr_url or "",
		expiresAt = v.expires_at or 0,
		mode = v.mode or "live",
	}
end

local function build_snapshot()
	local rstate = S.room and S.room:get_active_room_state() or {
		roomId = 0, name = "Room", roomName = "", volume = 0, level = 0,
		muted = false, powerOn = false, enabled = false,
		xboxSelected = false, hasVolumeControl = false,
		disabledReason = "The Xbox isn't selected in this room",
	}
	return {
		version = DRIVER_VERSION,
		ts = math.floor(now_sec()),
		device = build_device_view(),
		nowPlaying = S.now_playing,
		keyboard = S.keyboard,
		room = rstate,
		volume = rstate,
		storage = build_storage_view(),
		library = build_library_view(),
		people = build_people_view(),
		auth = build_auth_view(),
	}
end

local function push_ui(kind, payload)
	if not (C4 and C4.SendDataToUI) then return end
	local ok, json_str = pcall(util.json_encode, payload)
	if not ok then
		log("error", "ui json encode failed: %s", tostring(json_str))
		return
	end
	local encoded = b64_enc(json_str)
	pcall(C4.SendDataToUI, C4, "XBOX_UI", { [kind] = encoded })
end

local function push_snapshot()
	push_ui("SNAPSHOT", build_snapshot())
end

local function push_patch(patch_tbl)
	if has_active_ui_sessions() then
		push_ui("PATCH", patch_tbl)
	end
end

local function push_result(req_id, ok, message)
	if not req_id or req_id == "" then return end
	push_ui("RESULT", { req = tostring(req_id), ok = ok == true, message = tostring(message or "") })
end

--------------------------------------------------------------------------------
-- Icons, Properties & MSP Now Playing Sync
--------------------------------------------------------------------------------

local function update_icons()
	local base = S.icon_model or "xbox"
	pcall(C4.SendToProxy, C4, PROXY_MSP, "ICON_CHANGED", { icon = base })
	local ui_icon = base
	if S.last_is_game or S.last_playback == "playing" then
		ui_icon = "playing"
	end
	pcall(C4.SendToProxy, C4, PROXY_UI, "ICON_CHANGED", { icon = ui_icon })
end

local function sync_msp_now_playing()
	local np = S.now_playing
	pcall(C4.SendToProxy, C4, PROXY_MSP, "UPDATE_MEDIA_INFO", {
		TITLE = np.title ~= "" and np.title or np.appName,
		SUBTITLE = np.subtitle or "",
		IMAGE_URL = np.art or "",
		DURATION = math.floor(tonumber(np.durationSec) or 0),
		ELAPSED = math.floor(tonumber(np.positionSec) or 0),
		STATE = np.playbackStatus or "stopped",
	}, "NOTIFY")
end

local function sync_properties()
	if not S.auth or not S.power then return end
	local v = S.auth:view()
	set_prop("Account", v.status or "Not signed in")
	set_prop("Sign-In Code", v.code or "")
	set_prop("Sign-In URL", v.qr_url or v.url or "")
	pcall(C4.SetPropertyAttribs, C4, "Sign-In Code", v.code and 0 or 1)
	pcall(C4.SetPropertyAttribs, C4, "Sign-In URL", v.code and 0 or 1)

	local dev = build_device_view()
	set_prop("Power State", dev.powerState)
	set_prop("Connection", dev.connection)
	if dev.name ~= "" then set_prop("Console Name", dev.name) end
	if S.console_model ~= "" then set_prop("Console Model", S.console_model) end
	if S.os_version ~= "" then set_prop("OS Version", S.os_version) end
	set_prop("Current App", S.last_app_name or "")

	set_var("POWER_STATE", dev.powerState)
	set_var("AWAKE", dev.powerState == "On")
	set_var("LIVE_ID", live_id() or "")

	push_patch({ device = dev, auth = build_auth_view() })
end

local function update_console_model(console_type)
	if type(console_type) ~= "string" or console_type == "" then return end
	local t = console_type:lower()
	local pretty, key = console_type, "xbox"
	if t:find("seriesx", 1, true) or t:find("series x", 1, true) then
		pretty, key = "Xbox Series X", "xbox_series_x"
	elseif t:find("seriess", 1, true) or t:find("series s", 1, true) then
		pretty, key = "Xbox Series S", "xbox_series_s"
	elseif t:find("onex", 1, true) or t:find("one x", 1, true) then
		pretty, key = "Xbox One X", "xbox"
	elseif t:find("ones", 1, true) or t:find("one s", 1, true) then
		pretty, key = "Xbox One S", "xbox"
	elseif t:find("one", 1, true) then
		pretty, key = "Xbox One", "xbox"
	end
	S.console_model = pretty
	S.icon_model = key
	set_prop("Console Model", pretty)
	update_icons()
end

--------------------------------------------------------------------------------
-- Active App / Game & MediaState Transitions
--------------------------------------------------------------------------------

local function apply_active_title(name, title_id, is_game, art)
	local clean_name = util.trim(tostring(name or ""))
	local prev_app = S.last_app_name
	local prev_game = S.last_is_game

	S.last_app_name = clean_name
	S.last_title_id = title_id
	S.last_is_game = is_game == true

	S.now_playing.appName = clean_name
	S.now_playing.titleId = tonumber(title_id) or 0
	S.now_playing.isGame = S.last_is_game
	if art and art ~= "" then S.now_playing.art = art end
	if S.now_playing.title == "" or S.last_is_game then
		S.now_playing.title = clean_name
	end
	S.now_playing.updatedAt = math.floor(now_sec())

	set_prop("Current App", clean_name)
	set_var("CURRENT_APP", clean_name)
	set_var("IS_GAMING", S.last_is_game)

	if S.achievements and S.achievements.set_gaming then
		S.achievements:set_gaming(S.last_is_game)
	end
	if S.social and S.social.set_local_console_state then
		S.social:set_local_console_state({
			awake = (S.power and S.power.state == "On") or false,
			title_name = clean_name,
			is_game = S.last_is_game,
			device_name = S.console_model ~= "" and S.console_model or "Xbox",
		})
	end

	if clean_name ~= prev_app and clean_name ~= "" then
		fire_event("App Changed")
	end
	if S.last_is_game and not prev_game then
		fire_event("Game Started")
	elseif not S.last_is_game and prev_game then
		fire_event("Game Ended")
	end

	update_icons()
	sync_msp_now_playing()
	push_patch({ nowPlaying = S.now_playing })
end

local function on_console_status(cs)
	if type(cs) ~= "table" then return end
	if cs.os_version and cs.os_version ~= "" then
		S.os_version = cs.os_version
		set_prop("OS Version", cs.os_version)
	end
	local ft = cs.focus_title
	if not ft then return end

	-- Match against installed apps first for instant name/art/is_game classification.
	local matched
	local lib = S.xccs and S.xccs.get_installed_apps and S.xccs:get_installed_apps() or nil
	for _, item in ipairs(lib and lib.all or {}) do
		if (ft.title_id and item.title_id == ft.title_id) or (ft.aum and ft.aum ~= "" and item.aumid == ft.aum) then
			matched = item
			break
		end
	end

	if matched then
		local is_g = S.catalog and S.catalog.is_game and S.catalog:is_game(matched) or (matched.is_game == true)
		local art = matched.art or (S.catalog and S.catalog.get_cached_art and S.catalog:get_cached_art(matched.id)) or ""
		apply_active_title(matched.name, ft.title_id, is_g, art)
		return
	end

	-- Fallback: classify from AUMID/title_id and optionally query TitleHub.
	local fallback_name = (ft.aum and ft.aum ~= "") and ft.aum or (ft.title_id and tostring(ft.title_id) or "")
	if fallback_name:lower():find("dashboard", 1, true) or ft.title_id == 714681658 then
		apply_active_title("Home", ft.title_id, false, "")
		return
	end

	if S.catalog and S.catalog.resolve_title and ft.title_id and ft.title_id ~= 0 and S.auth and S.auth:signed_in() then
		S.catalog:resolve_title(ft.title_id, function(info)
			if info and info.name then
				apply_active_title(info.name, ft.title_id, info.is_game == true, info.art or "")
			else
				local is_g = S.catalog and S.catalog:is_game({ name = fallback_name, aumid = ft.aum, title_id = ft.title_id }) or false
				apply_active_title(fallback_name, ft.title_id, is_g, "")
			end
		end)
	else
		local is_g = S.catalog and S.catalog.is_game and S.catalog:is_game({ name = fallback_name, aumid = ft.aum, title_id = ft.title_id }) or false
		apply_active_title(fallback_name, ft.title_id, is_g, "")
	end
end

local function on_media_state(ms)
	if type(ms) ~= "table" then return end
	S.media_state = ms
	local prev = S.last_playback
	local cur = ms.playback_status or "stopped"
	S.last_playback = cur

	local title = util.trim(tostring(ms.title or ""))
	local subtitle = util.trim(tostring(ms.subtitle or ""))
	if subtitle == "" and ms.show_title and ms.show_title ~= "" then
		subtitle = ms.show_title
		if ms.season and ms.episode then
			subtitle = string.format("%s S%sE%s", subtitle, tostring(ms.season), tostring(ms.episode))
		end
	elseif subtitle == "" and ms.artist and ms.artist ~= "" then
		subtitle = ms.artist
	end

	S.now_playing.playbackStatus = cur
	S.now_playing.mediaType = ms.media_type or "none"
	if title ~= "" then S.now_playing.title = title end
	S.now_playing.subtitle = subtitle
	S.now_playing.positionSec = tonumber(ms.position_s) or 0
	S.now_playing.durationSec = tonumber(ms.duration_s) or 0
	S.now_playing.rate = tonumber(ms.rate) or 1.0
	S.now_playing.updatedAt = math.floor(now_sec())

	S.last_media_title = title
	set_var("PLAYBACK_STATE", cur)
	set_var("MEDIA_TITLE", title)

	if cur ~= prev then
		if cur == "playing" then fire_event("Playback Started")
		elseif cur == "paused" then fire_event("Playback Paused")
		elseif cur == "stopped" or cur == "closed" then fire_event("Playback Stopped") end
	end

	update_icons()
	sync_msp_now_playing()
	push_patch({ nowPlaying = S.now_playing })
end

local function on_media_removed()
	local prev = S.last_playback
	S.media_state = nil
	S.last_playback = "stopped"
	S.now_playing.playbackStatus = "stopped"
	S.now_playing.positionSec = 0
	S.now_playing.durationSec = 0
	S.now_playing.subtitle = ""
	set_var("PLAYBACK_STATE", "stopped")
	set_var("MEDIA_TITLE", "")
	if prev == "playing" or prev == "paused" then
		fire_event("Playback Stopped")
	end
	update_icons()
	sync_msp_now_playing()
	push_patch({ nowPlaying = S.now_playing })
end

--------------------------------------------------------------------------------
-- UDP Network & Discovery
--------------------------------------------------------------------------------

local function connect_udp()
	local ip = ip_address()
	if S.udp_address and S.udp_address ~= ip then
		pcall(C4.NetDisconnect, C4, BINDING_UDP, SG_PORT)
		S.udp_online = false
	end
	S.udp_address = ip
	if not ip then
		log("warn", "Xbox IP Address is empty; run Discover Consoles or enter IP")
		return
	end
	C4:CreateNetworkConnection(BINDING_UDP, ip)
	-- Three arguments only (OS 3.4.3 treats a 4th arg as nGrowBytes integer).
	C4:NetConnect(BINDING_UDP, SG_PORT, "UDP")
end

local function send_broadcast(data)
	if type(data) ~= "string" or data == "" then return end
	if not S.bcast_connected then
		pcall(C4.CreateNetworkConnection, C4, BINDING_BCAST, "255.255.255.255")
		pcall(C4.NetConnect, C4, BINDING_BCAST, SG_PORT, "UDP")
		S.bcast_connected = true
	end
	pcall(C4.SendToNetwork, C4, BINDING_BCAST, SG_PORT, data)
end

local function discovery_info()
	if not S.last_discovery then return nil end
	if S.parsed_from ~= S.last_discovery then
		local sg = require("xbox.sg")
		S.parsed_info = sg.parse_discovery(S.last_discovery)
		S.parsed_from = S.last_discovery
	end
	return S.parsed_info
end

local function claimed_live_ids()
	local out = {}
	local ok, devices = pcall(C4.GetDevicesByC4iName, C4, "xbox_driver.c4z")
	if not ok or type(devices) ~= "table" then return out end
	local okid, me = pcall(C4.GetDeviceID, C4)
	for id in pairs(devices) do
		if tonumber(id) ~= tonumber(okid and me) then
			local okv, vars = pcall(C4.GetDeviceVariables, C4, tonumber(id))
			for _, v in pairs(okv and type(vars) == "table" and vars or {}) do
				local val = type(v) == "table" and v.name == "LIVE_ID" and tostring(v.value or ""):upper()
				if val and #val == 16 then out[val] = true end
			end
		end
	end
	return out
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
	if S.finder and S.finder:status(idBinding, strStatus) then return end
	if idBinding ~= BINDING_UDP then return end
	S.udp_online = (strStatus == "ONLINE")
	pcall(C4.SetBindingStatus, C4, BINDING_UDP, S.udp_online and "online" or "offline")
	log("debug", "udp %d status: %s", idBinding, tostring(strStatus))
	if S.udp_online and S.first_online and S.power then
		S.first_online = false
		S.power:read()
	end
end

function ReceivedFromNetwork(idBinding, nPort, strData)
	if S.finder and S.finder:received(idBinding, strData) then return end
	if idBinding ~= BINDING_UDP or type(strData) ~= "string" or #strData < 2 then return end
	local b1, b2 = strData:byte(1, 2)
	if b1 == 0xDD and b2 == 0x01 then
		if Presence.is_answer(strData, live_id()) or not live_id() then
			S.last_discovery = strData
			local info = discovery_info()
			if info and info.name and info.name ~= "" then
				S.console_name = info.name
				set_prop("Console Name", info.name)
			end
		end
		if S.presence then S.presence:received(strData) end
	elseif S.remote and ((b1 == 0xCC and b2 == 0x01) or (b1 == 0xD0 and b2 == 0x0D)) then
		local ok, err = pcall(S.remote.received, S.remote, strData)
		if not ok then log("error", "remote rx: %s", tostring(err)) end
	end
end

--------------------------------------------------------------------------------
-- Room Variable Listeners & Navigator Visibility Helpers
--------------------------------------------------------------------------------

local WATCHED_ROOM_VAR_NAMES = {
	CURRENT_SELECTED_DEVICE = true,
	POWER_STATE = true,
	CURRENT_VOLUME = true,
	IS_MUTED = true,
	HAS_VOLUME_CONTROL = true,
}

local function watch_rooms()
	local ok, rooms = pcall(C4.GetDevicesByC4iName, C4, "roomdevice.c4i")
	if not ok or type(rooms) ~= "table" then
		log("warn", "rooms: Director returned no room list")
		return
	end
	for id in pairs(rooms) do
		local rid = tonumber(id)
		if rid then
			S.room_var_map[rid] = S.room_var_map[rid] or {}
			local vok, vars = pcall(C4.GetDeviceVariables, C4, rid)
			if vok and type(vars) == "table" then
				local var_count, saw_has_vol, saw_cur_vol = 0, false, false
				for vid, info in pairs(vars) do
					var_count = var_count + 1
					local vname = type(info) == "table" and info.name or nil
					local nvid = tonumber(vid)
					if vname == "HAS_VOLUME_CONTROL" then saw_has_vol = true end
					if vname == "CURRENT_VOLUME" then saw_cur_vol = true end
					if nvid and vname and WATCHED_ROOM_VAR_NAMES[vname] then
						S.room_var_map[rid][nvid] = vname
						pcall(C4.RegisterVariableListener, C4, rid, nvid)
						local gok, val = pcall(C4.GetDeviceVariable, C4, rid, nvid)
						if gok and val ~= nil then
							if S.room then S.room:on_room_var(rid, vname, tostring(val), true) end
							if vname == "CURRENT_SELECTED_DEVICE" and S.power and S.room then
								S.power:room(rid, S.room:is_xbox_device(val))
							end
						end
					end
				end
				if var_count > 0 and not saw_has_vol and S.room then
					S.room:on_room_var(rid, "HAS_VOLUME_CONTROL", saw_cur_vol and "1" or "0", true)
				end
			else
				-- Fallback standard room variable ID 1000 (CURRENT_SELECTED_DEVICE).
				S.room_var_map[rid][1000] = "CURRENT_SELECTED_DEVICE"
				pcall(C4.RegisterVariableListener, C4, rid, 1000)
				local gok, val = pcall(C4.GetDeviceVariable, C4, rid, 1000)
				if gok and val ~= nil and S.room then
					S.room:on_room_var(rid, "CURRENT_SELECTED_DEVICE", tostring(val), true)
					if S.power then S.power:room(rid, S.room:is_xbox_device(val)) end
				end
			end
		end
	end
end

function OnWatchedVariableChanged(idDevice, idVariable, strValue)
	local rid, vid = tonumber(idDevice), tonumber(idVariable)
	if not rid or not vid then return end
	local vname = S.room_var_map[rid] and S.room_var_map[rid][vid]
	if not vname and vid == 1000 then vname = "CURRENT_SELECTED_DEVICE" end
	if not vname then return end
	if S.room then S.room:on_room_var(rid, vname, strValue, false) end
	if vname == "CURRENT_SELECTED_DEVICE" and S.power and S.room then
		S.power:room(rid, S.room:is_xbox_device(strValue))
	end
end

function OnRefreshNavigators()
	if S.room then S.room:sync_navigator_visibility() end
end

--------------------------------------------------------------------------------
-- Cloud Refresh & Signed-In Startup
--------------------------------------------------------------------------------

local function refresh_library(cb)
	if not (S.xccs and S.auth and S.auth:signed_in()) then
		if cb then cb(false, "Not signed in") end
		return
	end
	S.library_loading = true
	push_patch({ library = build_library_view() })
	S.xccs:list_installed_apps(function(ok, apps_or_err)
		S.library_loading = false
		if not ok then
			set_last_error("Refresh apps failed: " .. tostring(apps_or_err))
			push_patch({ library = build_library_view(), device = build_device_view() })
			if cb then cb(false, tostring(apps_or_err)) end
			return
		end
		-- Resolve DisplayCatalog artwork for installed apps/games.
		local ids = {}
		for _, item in ipairs(apps_or_err.all or {}) do
			if item.id and item.id ~= "" then ids[#ids + 1] = item.id end
		end
		if S.catalog and S.catalog.resolve_products and #ids > 0 then
			S.catalog:resolve_products(ids, function(art_map)
				for _, item in ipairs(apps_or_err.all or {}) do
					if art_map and art_map[item.id] then item.art = art_map[item.id] end
				end
				push_patch({ library = build_library_view() })
			end)
		end
		push_patch({ library = build_library_view() })
		if cb then cb(true, "Refreshed " .. tostring(#(apps_or_err.all or {})) .. " titles") end
	end)
end

local function maybe_refresh_library()
	if not (S.xccs and S.auth and S.auth:signed_in()) then return end
	if S.library_loading then return end
	local lib = S.xccs.get_installed_apps and S.xccs:get_installed_apps() or nil
	local count = lib and lib.all and #lib.all or 0
	local age = now_sec() - ((lib and lib.updated_at) or 0)
	if count == 0 or age > 60 then
		refresh_library()
	end
end

local function update_cloud_console_list()
	if not (C4 and C4.UpdatePropertyList) then return end
	local devs = S.xccs and S.xccs.get_devices and S.xccs:get_devices() or {}
	local out = {}
	for _, d in ipairs(devs) do
		out[#out + 1] = tostring(d.name or "Xbox") .. " (" .. tostring(d.id) .. ")"
	end
	if #out == 0 then out[1] = "(Auto)" end
	local cur = prop("Cloud Console")
	if cur == "" or cur == "(Auto)" then
		local my_id = live_id()
		local matched
		if my_id then
			for i, d in ipairs(devs) do
				if type(d) == "table" and tostring(d.id or ""):upper() == my_id then
					matched = out[i]
					break
				end
			end
		end
		cur = matched or out[1]
	end
	pcall(C4.UpdatePropertyList, C4, "Cloud Console", table.concat(out, ","), cur)
end

local function update_gamer_picker_lists()
	if not (C4 and C4.UpdatePropertyList) then return end
	local opts = (S.social and S.social.get_picker_options and S.social:get_picker_options()) or { "(None)" }
	if #opts == 0 then opts = { "(None)" } end
	local csv = table.concat(opts, ",")
	for i = 1, 4 do
		local pname = "Gamer " .. i
		local cur = prop(pname)
		if cur == "" then cur = "(None)" end
		pcall(C4.UpdatePropertyList, C4, pname, csv, cur)
	end
end

local function on_cloud_signed_in()
	if S.power then S.power:read() end
	if S.xccs then
		S.xccs:start_storage_polling()
		S.xccs:list_devices(function(ok, devs)
			update_cloud_console_list()
			if ok and type(devs) == "table" and #devs == 1 and not live_id() then
				set_prop("Live ID", devs[1].id)
				set_var("LIVE_ID", devs[1].id)
			end
			refresh_library()
		end)
	end
	if S.social then
		S.social:start()
		-- Default Gamer 1 to signed-in user if unset (also handled in on_profile_updated).
		if prop("Gamer 1") == "" or prop("Gamer 1") == "(None)" then
			local gt = S.auth and S.auth:get_gamertag()
			if gt and gt ~= "" then
				local label = gt .. " (Me)"
				set_prop("Gamer 1", label)
				S.social:set_gamer_slot(1, label)
			end
		end
		update_gamer_picker_lists()
	end
	if S.achievements then S.achievements:start(now_sec()) end
	sync_properties()
end

--------------------------------------------------------------------------------
-- Unified Input Dispatch (SmartGlass -> Cloud)
--------------------------------------------------------------------------------

local function send_button(button_name)
	if S.remote and S.remote:press(button_name) then
		return true
	end
	return false
end

local function send_media(cmd_name, seek_s)
	if S.remote and S.remote:media(cmd_name, seek_s) then
		return true
	end
	if S.xccs and S.auth and S.auth:signed_in() then
		S.xccs:media_command(cmd_name, function() end)
		return true
	end
	return false
end

local function launch_title(product_id, cb)
	if not product_id or product_id == "" then
		if cb then cb(false, "Missing title ID") end
		return
	end
	if not (S.xccs and S.auth and S.auth:signed_in()) then
		if cb then cb(false, "Sign in to Microsoft Account to launch games and apps") end
		return
	end
	S.xccs:launch_app(product_id, function(ok, msg)
		if not ok then set_last_error("Launch failed: " .. tostring(msg)) end
		if cb then cb(ok, msg) end
	end)
end

--------------------------------------------------------------------------------
-- Media Service Proxy (5001) XML Helpers & Commands
--------------------------------------------------------------------------------

local function xml_escape(s)
	s = tostring(s or "")
	return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;"))
end

local function build_msp_list_xml(items, empty_msg)
	local parts = { "<List>" }
	if type(items) ~= "table" or #items == 0 then
		parts[#parts + 1] = "<Item><id>__empty</id><name>" .. xml_escape(empty_msg) .. "</name><detail></detail><art></art><is_header>true</is_header></Item>"
	else
		for _, it in ipairs(items) do
			local art = it.art or (S.catalog and S.catalog.get_cached_art and S.catalog:get_cached_art(it.id)) or ""
			local detail = it.size_bytes and string.format("%.1f GB", it.size_bytes / 1073741824) or (it.content_type or "")
			parts[#parts + 1] = "<Item><id>" .. xml_escape(it.id)
				.. "</id><name>" .. xml_escape(it.name)
				.. "</name><detail>" .. xml_escape(detail)
				.. "</detail><art>" .. xml_escape(art)
				.. "</art><is_header>false</is_header></Item>"
		end
	end
	parts[#parts + 1] = "</List>"
	return table.concat(parts)
end

local function reply_msp_list(tParams, kind)
	local seq = type(tParams) == "table" and (tParams.SEQ or tParams.seq or "") or ""
	local lib = S.xccs and S.xccs.get_installed_apps and S.xccs:get_installed_apps() or nil
	local items = lib and (kind == "games" and lib.games or lib.apps) or nil
	local empty_msg = (S.auth and S.auth:signed_in())
		and ("No installed " .. kind .. " found (run Refresh Games and Apps)")
		or "Sign in to Microsoft Account in Composer or Xbox Controller"
	pcall(C4.SendToProxy, C4, PROXY_MSP, "DATA_RECEIVED", {
		SEQ = seq,
		DATA = build_msp_list_xml(items, empty_msg),
	}, "NOTIFY")
end

local function find_app_by_id(id)
	local lib = S.xccs and S.xccs.get_installed_apps and S.xccs:get_installed_apps() or nil
	for _, it in ipairs(lib and lib.all or {}) do
		if it.id == id then return it end
	end
	return nil
end

local PROXY_BUTTON_MAP = {
	UP = "Up", DOWN = "Down", LEFT = "Left", RIGHT = "Right",
	ENTER = "A", SELECT = "A", CANCEL = "B", BACK = "B",
	GUIDE = "Xbox", MENU = "Xbox", INFO = "Menu", EJECT = "View",
	PAGE_UP = "LB", PAGE_DOWN = "RB",
	PROGRAM_A = "B", PROGRAM_B = "A", PROGRAM_C = "Y", PROGRAM_D = "X",
}

local PROXY_MEDIA_MAP = {
	PLAY = "Play", PAUSE = "Pause", PLAYPAUSE = "Play/Pause", STOP = "Stop",
	RECORD = "Record", SKIP_FWD = "Next", SKIP_REV = "Previous",
	SCAN_FWD = "Fast Forward", SCAN_REV = "Rewind",
	CH_UP = "Channel Up", CH_DOWN = "Channel Down",
}

function ReceivedFromProxy(idBinding, strCommand, tParams)
	tParams = type(tParams) == "table" and tParams or {}
	if idBinding == PROXY_SWITCH then
		if strCommand == "ON" and S.power then S.power:proxy_on()
		elseif strCommand == "OFF" and S.power then S.power:proxy_off()
		elseif strCommand == "SET_INPUT" then
			pcall(C4.SendToProxy, C4, PROXY_SWITCH, "INPUT_OUTPUT_CHANGED", {
				INPUT = tParams.INPUT or 1002,
				OUTPUT = tParams.OUTPUT or 2000,
			}, "NOTIFY")
		end
		return
	end

	if idBinding == PROXY_UI then
		if strCommand == "SELECT" or strCommand == "ON" then
			if S.power then S.power:proxy_on() end
		elseif strCommand == "OFF" then
			if S.power then S.power:proxy_off() end
		end
		return
	end

	if idBinding ~= PROXY_MSP then return end

	if strCommand == "ON" then
		if S.power then S.power:proxy_on() end
	elseif strCommand == "OFF" then
		if S.power then S.power:proxy_off() end
	elseif strCommand == "GetGames" then
		reply_msp_list(tParams, "games")
	elseif strCommand == "GetApps" then
		reply_msp_list(tParams, "apps")
	elseif strCommand == "Launch" or strCommand == "RecallFavorite" then
		local id = tParams.id or tParams.ID
		if id and id ~= "__empty" then launch_title(id) end
	elseif strCommand == "FavoriteToRoom" then
		local id = tParams.id or tParams.ID
		local app = id and find_app_by_id(id)
		if app then
			local art = app.art or (S.catalog and S.catalog:get_cached_art(app.id)) or ""
			pcall(C4.SendToProxy, C4, PROXY_MSP, "CREATE_FAVORITE", {
				ID = app.id,
				NAME = app.name,
				IMAGE_URL = art,
			}, "NOTIFY")
		end
	else
		local base = strCommand:match("^START_(.+)$") or strCommand
		local btn = PROXY_BUTTON_MAP[strCommand] or PROXY_BUTTON_MAP[base]
		local med = PROXY_MEDIA_MAP[strCommand] or PROXY_MEDIA_MAP[base]
		if btn then
			send_button(btn)
		elseif med then
			send_media(med)
		elseif not strCommand:match("^STOP_") then
			log("trace", "msp proxy cmd ignored: %s", tostring(strCommand))
		end
	end
end

--------------------------------------------------------------------------------
-- WebView UI Command Handlers (UI -> Driver via ExecuteCommand("XBOX_CMD", ...))
--------------------------------------------------------------------------------

local UI_HANDLERS = {
	OPEN = function(cmd)
		local sid = tostring(cmd.session or "default")
		local is_preview = (cmd.preview == true)
		S.ui_sessions[sid] = { preview = is_preview, last_seen = now_sec() }
		ensure_ui_prune_timer()
		if S.remote and S.remote.set_keep_open then S.remote:set_keep_open(true) end
		if S.xccs and S.auth and S.auth:signed_in() then S.xccs:poll_storage() end
		maybe_refresh_library()
		if not is_preview then
			fire_event("Controls Tab Pressed")
			if S.room then S.room:on_controls_opened(cmd.payload and cmd.payload.roomId) end
		end
		if S.social and cmd.payload and cmd.payload.tab == "people" then
			S.social:set_people_tab_open(true)
		end
		push_snapshot()
		push_result(cmd.req, true, "OK")
	end,

	PING = function(cmd)
		local sid = tostring(cmd.session or "default")
		if S.ui_sessions[sid] then
			S.ui_sessions[sid].last_seen = now_sec()
		else
			S.ui_sessions[sid] = { preview = (cmd.preview == true), last_seen = now_sec() }
		end
		ensure_ui_prune_timer()
	end,

	CLOSE = function(cmd)
		local sid = tostring(cmd.session or "default")
		S.ui_sessions[sid] = nil
		if not has_active_ui_sessions() then
			stop_ui_prune_timer()
			if S.remote and S.remote.set_keep_open then S.remote:set_keep_open(false) end
			if S.social then S.social:set_people_tab_open(false) end
		end
	end,

	SELECT_TAB = function(cmd)
		local tab = cmd.payload and cmd.payload.tab
		if S.social then S.social:set_people_tab_open(tab == "people") end
		if tab == "games" then maybe_refresh_library() end
	end,

	BUTTON = function(cmd)
		local btn = cmd.payload and cmd.payload.button
		local ok = btn and send_button(btn) or false
		push_result(cmd.req, ok, ok and ("Sent " .. tostring(btn)) or "Console unreachable")
	end,

	MEDIA = function(cmd)
		local m = cmd.payload and cmd.payload.command
		local seek_s = cmd.payload and cmd.payload.seek_s
		local ok = m and send_media(m, seek_s) or false
		push_result(cmd.req, ok, ok and ("Sent " .. tostring(m)) or "Console unreachable")
	end,

	TEXT = function(cmd)
		local text = cmd.payload and cmd.payload.text or ""
		local submit = cmd.payload and cmd.payload.submit == true
		if S.remote and S.remote.send_text then
			local ok, err = S.remote:send_text(text, submit)
			push_result(cmd.req, ok, ok and "Text sent" or tostring(err))
		else
			push_result(cmd.req, false, "Remote session not ready")
		end
	end,

	TEXT_CANCEL = function(cmd)
		if S.remote and S.remote.cancel_text then S.remote:cancel_text() end
		push_result(cmd.req, true, "Cancelled")
	end,

	POWER = function(cmd)
		local pcmd = cmd.payload and cmd.payload.command
		if pcmd == "restart" then pcmd = "reboot" end
		if (pcmd == "on" or pcmd == "off" or pcmd == "reboot") and S.power then
			S.power:request(pcmd, "ui")
			push_result(cmd.req, true, "Power " .. pcmd .. " requested")
		else
			push_result(cmd.req, false, "Invalid power command")
		end
	end,

	VOLUME = function(cmd)
		local p = cmd.payload or {}
		if S.room then
			local ok, err = S.room:volume_command(p.command, p.level, p.roomId)
			push_result(cmd.req, ok, ok and "OK" or tostring(err))
		else
			push_result(cmd.req, false, "Room unavailable")
		end
	end,

	LAUNCH = function(cmd)
		local p = cmd.payload or {}
		launch_title(p.id, function(ok, msg)
			if ok and S.power and S.power.state ~= "On" then
				S.power:read()
			end
			push_result(cmd.req, ok, ok and ("Launched " .. tostring(p.name or p.id)) or tostring(msg))
		end)
	end,

	REFRESH = function(cmd)
		local scope = (cmd.payload and cmd.payload.scope) or "all"
		if scope == "library" or scope == "all" then
			refresh_library(function(ok, msg)
				if scope == "library" then push_result(cmd.req, ok, msg) end
			end)
		end
		if (scope == "people" or scope == "all") and S.social then
			S.social:fetch_friends()
			S.social:poll_presence()
		end
		if (scope == "storage" or scope == "all") and S.xccs then
			S.xccs:poll_storage()
		end
		if scope ~= "library" then
			push_snapshot()
			push_result(cmd.req, true, "Refresh started")
		end
	end,

	AUTH = function(cmd)
		local subcmd = cmd.payload and cmd.payload.command
		if not S.auth then return push_result(cmd.req, false, "Auth unavailable") end
		if subcmd == "start" then
			S.auth:start_signin()
			push_result(cmd.req, true, "Sign-in started")
		elseif subcmd == "cancel" then
			S.auth:cancel_signin()
			push_result(cmd.req, true, "Sign-in cancelled")
		elseif subcmd == "signout" then
			S.auth:sign_out()
			if S.xccs then S.xccs:clear() end
			if S.social then S.social:clear() end
			if S.achievements then S.achievements:clear() end
			update_cloud_console_list()
			update_gamer_picker_lists()
			push_snapshot()
			push_result(cmd.req, true, "Signed out")
		else
			push_result(cmd.req, false, "Unknown auth command")
		end
	end,

	DISCOVER = function(cmd)
		if S.follow and S.follow.discover_now then
			S.follow:discover_now(function(list)
				push_snapshot()
				push_result(cmd.req, true, string.format("Found %d console(s)", #(list or {})))
			end)
		else
			push_result(cmd.req, false, "Discovery unavailable")
		end
	end,

	RECONNECT = function(cmd)
		if S.remote then
			S.remote:close("reconnect requested", true)
			S.remote:open()
		end
		push_result(cmd.req, true, "Reconnecting")
	end,
}

local function handle_xbox_cmd(tParams)
	local raw = type(tParams) == "table" and tParams.DATA or nil
	if type(raw) ~= "string" or raw == "" then return end
	local decoded = b64_dec(raw)
	if not decoded then
		log("warn", "XBOX_CMD: invalid base64")
		return
	end
	local ok, cmd = pcall(C4.JsonDecode, C4, decoded)
	if not ok or type(cmd) ~= "table" then
		log("warn", "XBOX_CMD: invalid json")
		return
	end
	local fn = UI_HANDLERS[tostring(cmd.action or "")]
	if fn then
		local hok, herr = pcall(fn, cmd)
		if not hok then
			log("error", "XBOX_CMD %s: %s", tostring(cmd.action), tostring(herr))
			push_result(cmd.req, false, "Internal error")
		end
	else
		log("warn", "XBOX_CMD: unknown action %s", tostring(cmd.action))
		push_result(cmd.req, false, "Unknown action")
	end
end

--------------------------------------------------------------------------------
-- Composer Actions, Programming Commands & Dynamic Lists
--------------------------------------------------------------------------------

local ACTIONS = {
	["Discover Consoles"] = function()
		if S.follow and S.follow.discover_now then
			S.follow:discover_now(function(list)
				print(string.format("[xbox] Discovered %d console(s)", #(list or {})))
				for _, c in ipairs(list or {}) do
					print(string.format("  - %s  IP=%s  LiveID=%s", tostring(c.name), tostring(c.ip), tostring(c.live_id)))
				end
			end)
		end
	end,
	["Sign In"] = function()
		if S.auth then S.auth:start_signin() end
	end,
	["Sign Out"] = function()
		if S.auth then S.auth:sign_out() end
		if S.xccs then S.xccs:clear() end
		if S.social then S.social:clear() end
		if S.achievements then S.achievements:clear() end
		update_cloud_console_list()
		update_gamer_picker_lists()
		sync_properties()
		push_snapshot()
	end,
	["Reconnect"] = function()
		connect_udp()
		if S.remote then
			S.remote:close("manual reconnect", true)
			S.remote:open()
		end
	end,
	["Refresh Games and Apps"] = function()
		refresh_library(function(ok, msg)
			print("[xbox] Refresh Games and Apps: " .. tostring(msg))
		end)
	end,
	["Display Games and Apps"] = function()
		local lib = S.xccs and S.xccs:get_installed_apps() or {}
		print(string.format("[xbox] Installed Games (%d):", #(lib.games or {})))
		for _, g in ipairs(lib.games or {}) do print("  [Game] " .. tostring(g.name) .. " (" .. tostring(g.id) .. ")") end
		print(string.format("[xbox] Installed Apps (%d):", #(lib.apps or {})))
		for _, a in ipairs(lib.apps or {}) do print("  [App]  " .. tostring(a.name) .. " (" .. tostring(a.id) .. ")") end
	end,
	["Display Status"] = function()
		local dev = build_device_view()
		local accepts = dev.acceptsAnonymous and "any device" or "signed-in devices only"
		print(string.format("[xbox] Status: name=%s model=%s ip=%s live_id=%s power=%s conn=%s accepts=%s",
			dev.name, dev.model, dev.ip, dev.liveId, dev.powerState, dev.connection, accepts))
		print(string.format("[xbox] Account: %s | Storage: %s",
			prop("Account"), prop("Storage")))
	end,
	["Display Diagnostics"] = function()
		local snap = build_snapshot()
		print("[xbox] Diagnostics: " .. redact(util.json_encode({
			version = snap.version, device = snap.device, storage = snap.storage, auth = {
				status = snap.auth.status, mode = snap.auth.mode,
			},
		})))
	end,
	["Display Extended Diagnostics"] = function()
		local rdiag = S.remote and S.remote.get_diagnostics and S.remote:get_diagnostics() or {}
		print("[xbox] Extended Diagnostics: " .. redact(util.json_encode({
			remote = rdiag,
			http_pending = http.pending_count and http.pending_count() or 0,
			ui_sessions = has_active_ui_sessions(),
			now_playing = S.now_playing,
		})))
	end,
	["Display Related Diagnostics"] = function()
		print("[xbox] Related Diagnostics: " .. util.json_encode({
			proxies = S.proxy_ids,
			own_room = S.own_room or 0,
			active_room = S.room and S.room:get_active_room_state() or {},
			rooms_watching = S.room and S.room:rooms_watching_xbox() or 0,
		}))
	end,
}

local COMMANDS = {
	["Power On"] = function() if S.power then S.power:request("on", "command") end end,
	["Power Off"] = function() if S.power then S.power:request("off", "command") end end,
	["Power Toggle"] = function()
		if not S.power then return end
		if S.power.state == "On" then
			S.power:request("off", "command")
		else
			S.power:request("on", "command")
		end
	end,
	["Restart"] = function() if S.power then S.power:request("reboot", "command") end end,
	["Go Home"] = function()
		if S.xccs and S.auth and S.auth:signed_in() then
			S.xccs:go_home(function(ok)
				if not ok then send_button("Xbox") end
			end)
		else
			send_button("Xbox")
		end
	end,
	["Press Button"] = function(p)
		if p.Button then send_button(p.Button) end
	end,
	["Media Command"] = function(p)
		if p.Command then send_media(p.Command) end
	end,
	["Launch App"] = function(p)
		local val = p.App or ""
		local id = val:match("%(([^%(%)]+)%)$") or val
		launch_title(id)
	end,
	["Send Text"] = function(p)
		if S.remote and S.remote.send_text then
			S.remote:send_text(tostring(p.Text or ""), util.to_bool(p.Submit))
		end
	end,
	["Reconnect"] = function()
		ACTIONS["Reconnect"]()
	end,
}

function ExecuteCommand(strCommand, tParams)
	tParams = type(tParams) == "table" and tParams or {}
	if strCommand == "XBOX_CMD" then
		handle_xbox_cmd(tParams)
	elseif strCommand == "XBOX_BOOT" then
		local raw = tParams.DATA
		local dec = type(raw) == "string" and b64_dec(raw) or tostring(raw)
		log("warn", "WebView boot diagnostics: %s", util.snippet(dec or "", 300))
	elseif strCommand == "LUA_ACTION" then
		local fn = ACTIONS[tParams.ACTION]
		if fn then
			local ok, err = pcall(fn)
			if not ok then log("error", "action %s: %s", tostring(tParams.ACTION), tostring(err)) end
		end
	else
		local fn = COMMANDS[strCommand]
		if fn then
			local ok, err = pcall(fn, tParams)
			if not ok then log("error", "command %s: %s", tostring(strCommand), tostring(err)) end
		end
	end
end

-- Dynamic Composer programming selector for Launch App.
function GetXboxAppsForProgramming()
	local lib = S.xccs and S.xccs:get_installed_apps() or nil
	local out = {}
	for _, it in ipairs(lib and lib.all or {}) do
		out[#out + 1] = tostring(it.name) .. " (" .. tostring(it.id) .. ")"
	end
	if #out == 0 then out[1] = "(Refresh Games and Apps after Sign In)" end
	return out
end

-- Dynamic Composer property pickers (Cloud Console, Gamer 1..4).
function GetDynamicList(strProperty)
	if strProperty == "Cloud Console" then
		local devs = S.xccs and S.xccs:get_devices() or {}
		local out = {}
		for _, d in ipairs(devs) do
			out[#out + 1] = tostring(d.name or "Xbox") .. " (" .. tostring(d.id) .. ")"
		end
		if #out == 0 then out[1] = "(Auto)" end
		return out
	end
	if strProperty:match("^Gamer [1-4]$") then
		if S.social and S.social.get_picker_options then
			return S.social:get_picker_options()
		end
		return { "(None)" }
	end
	return {}
end

--------------------------------------------------------------------------------
-- Properties Change Handler & Lifecycle
--------------------------------------------------------------------------------

local function configure_debug()
	S.debug_mode = prop("Debug Mode")
	if S.debug_mode == "" then S.debug_mode = "Off" end
	S.debug_level = LEVEL_PROP[prop("Debug Level")] or 3
	if S.debug_timer then
		S.debug_timer()
		S.debug_timer = nil
	end
	-- Auto-disable Debug Mode after 60 minutes (Control4 certification best practice).
	if S.debug_mode ~= "Off" then
		S.debug_timer = after(3600, function()
			S.debug_timer = nil
			S.debug_mode = "Off"
			set_prop("Debug Mode", "Off")
		end)
	end
end

local function configure_room()
	if not S.room then return end
	S.room:configure({
		auto_room_on = prop("Auto Room On"),
		auto_room_off = prop("Auto Room Off"),
		auto_rooms_csv = prop("Auto Room(s) Select"),
		opening_controls_turns_on = prop("Opening Controls Turns On Room"),
		show_controller_in_watch = prop("Show Controller In Watch"),
	})
end

function OnPropertyChanged(name)
	if name == "Debug Mode" or name == "Debug Level" then
		configure_debug()
	elseif name == "Xbox IP Address" then
		connect_udp()
	elseif name == "Live ID" then
		set_var("LIVE_ID", live_id() or "")
		if S.power then S.power:read() end
	elseif name == "OAuth Client ID Override" and S.auth then
		S.auth:set_client_override(prop(name))
	elseif name == "Cloud Console" then
		local sel_id = prop(name):match("%((%x+)%)$")
		if sel_id and #sel_id == 16 then
			set_prop("Live ID", sel_id:upper())
			set_var("LIVE_ID", sel_id:upper())
			if S.power then S.power:read() end
			refresh_library()
		end
	elseif name == "Storage Warning Below" and S.xccs then
		S.xccs:set_storage_threshold_gb(parse_storage_threshold(prop(name)))
	elseif name:match("^Gamer ([1-4])$") and S.social then
		local slot = tonumber(name:match("^Gamer ([1-4])$"))
		S.social:set_gamer_slot(slot, prop(name))
	elseif name == "Auto Room On" or name == "Auto Room Off" or name == "Auto Room(s) Select"
		or name == "Opening Controls Turns On Room" or name == "Show Controller In Watch" then
		configure_room()
	end
end

local function register_variables()
	local vars = {
		{ "POWER_STATE", "Unknown", "STRING" },
		{ "AWAKE", "0", "BOOL" },
		{ "LIVE_ID", "", "STRING" },
		{ "CURRENT_APP", "", "STRING" },
		{ "IS_GAMING", "0", "BOOL" },
		{ "PLAYBACK_STATE", "stopped", "STRING" },
		{ "MEDIA_TITLE", "", "STRING" },
		{ "GAMERSCORE", "0", "NUMBER" },
		{ "LAST_ACHIEVEMENT", "", "STRING" },
		{ "LAST_ACHIEVEMENT_GAME", "", "STRING" },
		{ "LAST_ACHIEVEMENT_DESCRIPTION", "", "STRING" },
		{ "LAST_ACHIEVEMENT_GAMERSCORE", "0", "NUMBER" },
		{ "LAST_ACHIEVEMENT_RARITY", "", "STRING" },
		{ "STORAGE_FREE_GB", "0", "NUMBER" },
		{ "STORAGE_FREE_PERCENT", "0", "NUMBER" },
		{ "STORAGE_LOW", "0", "BOOL" },
	}
	for n = 1, 4 do
		local p = "GAMER_" .. n .. "_"
		vars[#vars + 1] = { p .. "GAMERTAG", "", "STRING" }
		vars[#vars + 1] = { p .. "ONLINE", "0", "BOOL" }
		vars[#vars + 1] = { p .. "GAMING", "0", "BOOL" }
		vars[#vars + 1] = { p .. "PLAYING", "", "STRING" }
		vars[#vars + 1] = { p .. "DEVICE", "", "STRING" }
	end
	for _, v in ipairs(vars) do
		pcall(C4.AddVariable, C4, v[1], v[2], v[3], true, false)
	end
end

function OnDriverInit()
	register_variables()
end

local function schedule_keepalive()
	if S.keepalive_cancel then S.keepalive_cancel() end
	local next_in = S.auth and S.auth:keepalive() or 86400
	S.keepalive_cancel = after(next_in, schedule_keepalive)
end

local function init_modules()
	local env = {
		now = now_sec,
		after = after,
		http = http.request,
		store = store,
		log = log,
		changed = sync_properties,
		live_id = live_id,
		session_id = session_id,
		ready = function() return S.udp_online and S.udp_address ~= nil end,
		send = function(data) C4:SendToNetwork(BINDING_UDP, SG_PORT, data) end,
		send_broadcast = send_broadcast,
	}

	S.auth = Auth.new(env, prop("OAuth Client ID Override"))
	S.auth.env.on_signin_problem = function(reason)
		set_last_error("Sign-in problem: " .. tostring(reason))
		fire_event("Sign-In Problem")
		sync_properties()
	end
	S.auth.on_signed_in = on_cloud_signed_in
	env.auth = S.auth

	S.presence = Presence.new(env)
	env.presence = S.presence

	S.catalog = Catalog.new(env)
	S.catalog:load_cache()

	S.xccs = Xccs.new({
		now = now_sec, after = after, http = http.request, auth = S.auth, catalog = S.catalog,
		live_id = live_id, session_id = session_id, log = log,
		on_storage_change = function(st)
			set_prop("Storage", st.text or "")
			set_var("STORAGE_FREE_GB", st.default_free_gb or 0)
			set_var("STORAGE_FREE_PERCENT", st.default_free_pct or 0)
			set_var("STORAGE_LOW", st.low == true)
			push_patch({ storage = build_storage_view() })
		end,
		on_storage_low = function() fire_event("Storage Low") end,
		on_storage_ok = function() fire_event("Storage OK") end,
		on_apps_updated = function() push_patch({ library = build_library_view() }) end,
	})
	S.xccs:set_storage_threshold_gb(parse_storage_threshold(prop("Storage Warning Below")))

	S.social = Social.new({
		now = now_sec, after = after, http = http.request, auth = S.auth, catalog = S.catalog, log = log,
		on_profile_updated = function(prof)
			if prof and prof.gamerscore ~= nil then set_var("GAMERSCORE", tonumber(prof.gamerscore) or 0) end
			if prof and prof.gamertag and prof.gamertag ~= "" then
				if prop("Gamer 1") == "" or prop("Gamer 1") == "(None)" then
					local label = prof.gamertag .. " (Me)"
					set_prop("Gamer 1", label)
					S.social:set_gamer_slot(1, label)
				end
			end
			update_gamer_picker_lists()
			push_patch({ people = build_people_view() })
		end,
		on_friends_updated = function()
			update_gamer_picker_lists()
			push_patch({ people = build_people_view() })
		end,
		on_gamer_updated = function(slot, gst)
			set_prop("Gamer " .. slot .. " Status", gst.status_text or "")
			local p = "GAMER_" .. slot .. "_"
			set_var(p .. "GAMERTAG", gst.gamertag or "")
			set_var(p .. "ONLINE", gst.online == true)
			set_var(p .. "GAMING", gst.gaming == true)
			set_var(p .. "PLAYING", gst.playing or "")
			set_var(p .. "DEVICE", gst.device or "")
			push_patch({ people = build_people_view() })
		end,
		on_gamer_event = function(slot, ev)
			local map = {
				came_online = "Came Online", went_offline = "Went Offline",
				started_gaming = "Started Gaming", stopped_gaming = "Stopped Gaming",
			}
			if map[ev] then fire_event("Gamer " .. slot .. " " .. map[ev]) end
		end,
	})

	S.achievements = Achievements.new({
		now = now_sec, after = after, http = http.request, auth = S.auth, store = store, log = log,
		json_decode = function(s)
			if not (C4 and C4.JsonDecode) then return nil end
			local ok, val = pcall(C4.JsonDecode, C4, s)
			return ok and val or nil
		end,
		on_achievement = function(ach)
			local label = string.format("%s (%sG) - %s", tostring(ach.name or ""), tostring(ach.gamerscore or 0), tostring(ach.game or ""))
			set_prop("Last Achievement", label)
			set_var("LAST_ACHIEVEMENT", ach.name or "")
			set_var("LAST_ACHIEVEMENT_GAME", ach.game or "")
			set_var("LAST_ACHIEVEMENT_DESCRIPTION", ach.description or "")
			set_var("LAST_ACHIEVEMENT_GAMERSCORE", tonumber(ach.gamerscore) or 0)
			set_var("LAST_ACHIEVEMENT_RARITY", ach.rarity or "")
			fire_event("Achievement Unlocked")
			push_patch({ people = build_people_view() })
		end,
	})

	S.room = Room.new({
		now = now_sec, after = after, log = log, store = store,
		select_device = function(rid, dev_id) C4:SendToDevice(rid, "SELECT_VIDEO_DEVICE", { deviceid = dev_id }) end,
		room_off = function(rid) C4:SendToDevice(rid, "ROOM_OFF", {}) end,
		send_room_cmd = function(rid, cmd, params) C4:SendToDevice(rid, cmd, params or {}) end,
		set_room_device_hidden = function(rid, dev_id, hidden)
			if C4.RoomSetDeviceHidden then
				C4:RoomSetDeviceHidden(rid, dev_id, hidden)
			else
				C4:SendToDevice(rid, "SET_DEVICE_HIDDEN", { DEVICE_ID = dev_id, HIDE = hidden and 1 or 0 })
			end
		end,
		is_device_visible_in_room = function(rid, dev_id)
			if not rid or not dev_id then return true end
			if C4.RoomGetDeviceHidden then
				local ok, hidden = pcall(C4.RoomGetDeviceHidden, C4, rid, dev_id)
				if ok and type(hidden) == "boolean" then return not hidden end
			end
			if C4.RoomGetVideoDevices then
				local ok, devs = pcall(C4.RoomGetVideoDevices, C4, rid)
				if ok and type(devs) == "table" then
					for k, v in pairs(devs) do
						if tonumber(k) == dev_id or tonumber(v) == dev_id then return true end
					end
					return false
				end
			end
			if C4.GetBoundConsumerDevices then
				local ok, rooms = pcall(C4.GetBoundConsumerDevices, C4, dev_id, 0)
				if ok and type(rooms) == "table" then
					local any = false
					for k in pairs(rooms) do
						any = true
						if tonumber(k) == rid then return true end
					end
					if any then return false end
				end
			end
			return true
		end,
		all_room_ids = function()
			local out = {}
			local ok, rooms = pcall(C4.GetDevicesByC4iName, C4, "roomdevice.c4i")
			if ok and type(rooms) == "table" then
				for id in pairs(rooms) do
					local rid = tonumber(id)
					if rid then out[#out + 1] = rid end
				end
			end
			return out
		end,
		get_room_name = function(rid)
			local ok, n = pcall(C4.GetDeviceDisplayName, C4, rid)
			return (ok and type(n) == "string" and n ~= "") and n or ("Room " .. tostring(rid))
		end,
		own_room_id = function() return S.own_room end,
		proxy_ids = function() return S.proxy_ids end,
		on_room_state_changed = function(rstate) push_patch({ room = rstate, volume = rstate }) end,
		on_xbox_selected = function() fire_event("Xbox Selected") end,
	})
	S.room:load_persisted()
	configure_room()

	S.remote = Remote.new({
		now = now_sec, after = after, send = env.send, ready = env.ready, log = log,
		awake = function() return S.presence.state == "awake" end,
		pubkey = function() local d = discovery_info() return d and d.pubkey or nil end,
		accepts_anonymous = function()
			local d = discovery_info()
			if d and d.accepts_anonymous ~= nil then return d.accepts_anonymous end
			return true
		end,
		auth_creds = function(cb)
			if not (S.auth and S.auth:signed_in()) then return cb(false) end
			S.auth:creds(function(ok, c)
				if ok and c then cb(true, c.uhs, c.xsts) else cb(false) end
			end)
		end,
		random = function(n) return require("openssl").random(n) end,
		status = function() sync_properties() end,
		on_console_status = on_console_status,
		on_media_state = on_media_state,
		on_media_removed = on_media_removed,
		on_text_state = function(ts)
			S.keyboard = {
				active = ts and ts.active == true or false,
				prompt = ts and ts.prompt or "",
				maxLength = ts and ts.max_length or 256,
			}
			push_patch({ keyboard = S.keyboard })
		end,
		on_auth_required = function(_, reason)
			set_last_error("Console requires Microsoft Account sign-in: " .. tostring(reason or ""))
			fire_event("Sign-In Problem")
			sync_properties()
		end,
	})

	S.finder = Finder.new({
		now = now_sec, after = after, log = log,
		net = {
			create = function(b, addr) C4:CreateNetworkConnection(b, addr) end,
			connect = function(b, port) C4:NetConnect(b, port, "UDP") end,
			send = function(b, port, data) C4:SendToNetwork(b, port, data) end,
			disconnect = function(b, port) C4:NetDisconnect(b, port) end,
		},
	})

	S.follow = Follow.new({
		now = now_sec, after = after, log = log, live_id = live_id, ip = ip_address,
		claimed = claimed_live_ids,
		set_live_id = function(id)
			set_prop("Live ID", id)
			set_var("LIVE_ID", id)
			if S.power then S.power:read() end
		end,
		set_ip = function(ip)
			set_prop("Xbox IP Address", ip)
			connect_udp()
		end,
		status = function(text) log("debug", "follow: %s", tostring(text)) end,
		moved = function() if S.monitor then S.monitor:moved() end end,
	}, S.finder)

	local mon_baseline = true
	S.monitor = Monitor.new(env, S.presence, function(state)
		local prev = S.power and S.power.state or "Unknown"
		local shown = ({ awake = "On", asleep = "Asleep", lost = "Unknown" })[state or "lost"] or "Unknown"
		if S.power and shown ~= S.power.state then
			S.power.state = shown
			sync_properties()
		end
		if state == "awake" then
			pcall(C4.SendToProxy, C4, PROXY_MSP, "ON", {}, "NOTIFY")
			if not mon_baseline and prev ~= "On" then fire_event("Console Woke") end
		elseif state == "asleep" then
			pcall(C4.SendToProxy, C4, PROXY_MSP, "OFF", {}, "NOTIFY")
			if not mon_baseline and prev == "On" then fire_event("Console Slept") end
			if S.last_is_game then apply_active_title("", 0, false, "") end
		end
		if S.social and S.social.set_local_console_state then
			S.social:set_local_console_state({
				awake = (state == "awake"),
				title_name = state == "awake" and S.last_app_name or "",
				is_game = state == "awake" and S.last_is_game or false,
				device_name = S.console_model ~= "" and S.console_model or "Xbox",
			})
		end
		if S.room then pcall(S.room.on_console_power, S.room, state, mon_baseline) end
		if S.remote then pcall(S.remote.on_power, S.remote, state) end
		mon_baseline = false
	end)
	S.monitor.follow = S.follow

	env.power_on_method = function() return prop("Power On Method") end
	env.room_off_turns_off = function() return prop("Room Off Turns Off Xbox") ~= "No" end
	env.wake_local = function(id) if S.presence and S.presence.wake_local then S.presence:wake_local(id) end end
	env.local_power_off = function(id) return S.remote and S.remote.power_off and S.remote:power_off(id) or false end
	env.on_devices_loaded = function(raw_list)
		if S.xccs and S.xccs.ingest_devices then S.xccs:ingest_devices(raw_list) end
		update_cloud_console_list()
		local my_id = live_id()
		for _, d in ipairs(raw_list or {}) do
			if type(d) == "table" and my_id and tostring(d.id):upper() == my_id then
				if d.consoleType then update_console_model(d.consoleType) end
				if d.name and d.name ~= "" then S.console_name = util.trim(d.name) end
			end
		end
	end
	env.sent = function(kind, origin)
		if S.room and (origin == "room" or origin == "ui" or origin == "command") then
			S.room:note_own_command(kind)
		end
	end
	env.unsent = function(kind, origin)
		if S.room and (origin == "room" or origin == "ui" or origin == "command") then
			S.room:clear_own_command(kind)
		end
	end
	env.failed = function(kind, text)
		set_last_error(text)
		if kind == "on" then fire_event("Did Not Wake") end
	end
	S.power = Power.new(env)
end

function OnDriverLateInit()
	set_prop("Driver Version", DRIVER_VERSION)
	configure_debug()
	math.randomseed(os.time())

	local rok, rid = pcall(C4.RoomGetId, C4)
	S.own_room = rok and tonumber(rid) or nil
	local dok, dev_id = pcall(C4.GetDeviceID, C4)
	dev_id = dok and tonumber(dev_id) or nil

	local function resolve_proxy(binding_id)
		if dev_id and C4.GetBoundConsumerDevices then
			local ok, devs = pcall(C4.GetBoundConsumerDevices, C4, dev_id, binding_id)
			if ok and type(devs) == "table" then
				for k in pairs(devs) do
					local id = tonumber(k)
					if id then return id end
				end
			end
		end
		return nil
	end

	S.proxy_ids.msp = resolve_proxy(PROXY_MSP)
	S.proxy_ids.uibutton = resolve_proxy(PROXY_UI)
	S.proxy_ids.switcher = resolve_proxy(PROXY_SWITCH)
	if not (S.proxy_ids.msp and S.proxy_ids.uibutton and S.proxy_ids.switcher) and dev_id and C4.GetProxyDevicesById then
		local pok, p = pcall(C4.GetProxyDevicesById, C4, dev_id)
		if pok and type(p) == "table" then
			S.proxy_ids.msp = S.proxy_ids.msp or tonumber(p[PROXY_MSP]) or tonumber(p[tostring(PROXY_MSP)])
			S.proxy_ids.uibutton = S.proxy_ids.uibutton or tonumber(p[PROXY_UI]) or tonumber(p[tostring(PROXY_UI)])
			S.proxy_ids.switcher = S.proxy_ids.switcher or tonumber(p[PROXY_SWITCH]) or tonumber(p[tostring(PROXY_SWITCH)])
		end
	end
	if not S.proxy_ids.msp and C4.GetProxyDevices then
		local ok2, primary = pcall(C4.GetProxyDevices, C4)
		S.proxy_ids.msp = ok2 and tonumber(primary) or nil
	end

	init_modules()
	if S.achievements and S.achievements.get_last then
		local last_ach = S.achievements:get_last()
		if type(last_ach) == "table" and last_ach.name and last_ach.name ~= "" then
			local label = string.format("%s (%sG) - %s", tostring(last_ach.name), tostring(last_ach.gamerscore or 0), tostring(last_ach.game or ""))
			set_prop("Last Achievement", label)
			set_var("LAST_ACHIEVEMENT", last_ach.name or "")
			set_var("LAST_ACHIEVEMENT_GAME", last_ach.game or "")
			set_var("LAST_ACHIEVEMENT_DESCRIPTION", last_ach.description or "")
			set_var("LAST_ACHIEVEMENT_GAMERSCORE", tonumber(last_ach.gamerscore) or 0)
			set_var("LAST_ACHIEVEMENT_RARITY", last_ach.rarity or "")
		end
	end
	S.auth:load()
	update_cloud_console_list()
	update_gamer_picker_lists()
	for slot = 1, 4 do
		local sel = prop("Gamer " .. slot)
		if sel ~= "" and sel ~= "(None)" then S.social:set_gamer_slot(slot, sel) end
	end

	watch_rooms()
	S.room:sync_navigator_visibility()
	schedule_keepalive()
	connect_udp()
	S.power:read()
	S.monitor:start()
	S.follow:start()
	if S.auth:signed_in() then on_cloud_signed_in() end
	sync_properties()
end

function OnDriverDestroyed(strDIT)
	log("info", "driver stopping (%s)", tostring(strDIT or "removed"))
	if S.debug_timer then S.debug_timer() S.debug_timer = nil end
	stop_ui_prune_timer()
	if S.keepalive_cancel then S.keepalive_cancel() S.keepalive_cancel = nil end
	if S.remote then pcall(S.remote.close, S.remote, "driver stopping", true) end
	if S.follow then pcall(S.follow.stop, S.follow) end
	if S.monitor then pcall(S.monitor.stop, S.monitor) end
	if S.finder then pcall(S.finder.close, S.finder) end
	if S.room then pcall(S.room.stop, S.room) end
	if S.social then pcall(S.social.stop, S.social) end
	if S.achievements then pcall(S.achievements.stop, S.achievements) end
	if S.xccs then pcall(S.xccs.stop_storage_polling, S.xccs) end
	if S.udp_address then pcall(C4.NetDisconnect, C4, BINDING_UDP, SG_PORT) end
	if S.bcast_connected then pcall(C4.NetDisconnect, C4, BINDING_BCAST, SG_PORT) end
end
