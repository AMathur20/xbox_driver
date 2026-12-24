-- Copyright 2026 amathur20.
-- Licensed under the Apache License, Version 2.0.
--
-- Xbox Live Social & Presence module:
--   * Profile (profile.xboxlive.com): gamertag, gamerpic, gamerscore
--   * PeopleHub (peoplehub.xboxlive.com): friends list with 50-offline cap + total remainder count
--     (30 min idle cadence; 60 s cadence while People tab is open)
--   * UserPresence (userpresence.xboxlive.com): 30 s batch polling for up to 4 monitored gamer slots
--   * Strict event ordering: Came Online -> Started Gaming, Stopped Gaming -> Went Offline
--   * Baseline suppression on slot selection / startup / sign-in (populates variables without firing events)
--   * Local-console fast-path for the signed-in account when playing on this console.

local util = require("xbox.util")

local S = {}
S.__index = S

S.PRESENCE_POLL_SEC = 30
S.FRIENDS_POLL_SEC = 1800
S.FRIENDS_OPEN_POLL_SEC = 60
S.MAX_OFFLINE_FRIENDS = 50

S.PROFILE_URL = "https://profile.xboxlive.com/users/xuid(%s)/profile/settings"
	.. "?settings=GameDisplayName,GameDisplayPicRaw,Gamerscore,Gamertag,ModernGamertag,UniqueModernGamertag"
S.PROFILE_GT_URL = "https://profile.xboxlive.com/users/gt(%s)/profile/settings"
	.. "?settings=Gamertag,ModernGamertag,GameDisplayPicRaw,Gamerscore"
S.PEOPLEHUB_URL = "https://peoplehub.xboxlive.com/users/me/people/social/decoration/detail,presenceDetail,preferredColor"
S.PRESENCE_BATCH_URL = "https://userpresence.xboxlive.com/users/batch"

S.DEVICE_LABELS = {
	Scarlett       = "Xbox Series X|S",
	XboxOne        = "Xbox One",
	Xbox360        = "Xbox 360",
	WindowsOneCore = "PC",
	Win32          = "PC",
	PC             = "PC",
	iOS            = "iOS",
	Android        = "Android",
	Web            = "Web",
	Nintendo       = "Nintendo",
	PlayStation    = "PlayStation",
}

local function device_label(raw)
	if type(raw) ~= "string" or raw == "" then return "" end
	return S.DEVICE_LABELS[raw] or raw
end

local function make_empty_gamer(slot)
	return {
		slot = slot,
		enabled = false,
		selection = "(None)",
		is_self = false,
		not_on_friends = false,
		xuid = nil,
		gamertag = "",
		online = false,
		gaming = false,
		playing = "",
		device = "",
		status_text = "",
		baseline = false,
	}
end

local function copy_gamer(g)
	return {
		slot = g.slot,
		enabled = g.enabled,
		xuid = g.xuid,
		gamertag = g.gamertag,
		online = g.online,
		gaming = g.gaming,
		playing = g.playing,
		device = g.device,
		status_text = g.status_text,
	}
end

function S.new(env)
	local self = setmetatable({ env = env }, S)
	self.running = false
	self.people_tab_open = false
	self.presence_timer = nil
	self.friends_timer = nil
	self.presence_in_flight = false
	self.friends_in_flight = false
	self.profile = { xuid = nil, gamertag = "", gamerpic = "", gamerscore = 0 }
	self.friends_raw = {}
	self.friends_loaded = false
	self.friends_view = { online = {}, offline = {}, offline_more_count = 0 }
	self.cloud_presence = {}
	self.local_console = { awake = false, title_name = "", is_game = false, device_name = "Xbox" }
	self.gamers = {}
	for i = 1, 4 do
		self.gamers[i] = make_empty_gamer(i)
	end
	return self
end

local function self_xuid(self)
	if self.profile and self.profile.xuid then return tostring(self.profile.xuid) end
	if self.env.auth and type(self.env.auth.get_xuid) == "function" then
		return self.env.auth:get_xuid()
	end
	return nil
end

local function self_gamertag(self)
	if self.profile and self.profile.gamertag ~= "" then return self.profile.gamertag end
	if self.env.auth and type(self.env.auth.get_gamertag) == "function" then
		return self.env.auth:get_gamertag() or ""
	end
	return ""
end

local function is_game_title(self, title_info)
	if self.env.catalog and type(self.env.catalog.is_game) == "function" then
		return self.env.catalog:is_game(title_info)
	end
	if type(title_info) ~= "table" then return false end
	local name = util.trim(tostring(title_info.name or "")):lower()
	if name == "" or name == "home" or name == "dashboard" or name == "settings"
		or name == "netflix" or name == "youtube" or name == "hulu" or name == "spotify"
		or name == "disney+" or name == "prime video" or name == "plex" then
		return false
	end
	return true
end

local function build_status_text(online, gaming, playing, device)
	if not online then return "Offline" end
	local dev_suffix = (device and device ~= "") and (" on " .. device) or ""
	if gaming and playing ~= "" then
		return "Playing " .. playing .. dev_suffix
	elseif playing ~= "" then
		return "Using " .. playing .. dev_suffix
	end
	return "Online" .. dev_suffix
end

local function format_last_seen(now_ts, last_seen_ts)
	local ts = tonumber(last_seen_ts) or 0
	if ts <= 0 then return "" end
	local now = tonumber(now_ts) or 0
	local diff = math.floor(now - ts)
	if diff < 0 then diff = 0 end
	if diff < 60 then return "Last seen just now" end
	if diff < 3600 then return string.format("Last seen %dm ago", math.floor(diff / 60)) end
	if diff < 86400 then return string.format("Last seen %dh ago", math.floor(diff / 3600)) end
	return string.format("Last seen %dd ago", math.floor(diff / 86400))
end

-- Apply observed state to a monitored gamer slot with baseline suppression and strict transition ordering:
--   Offline -> Online + Gaming: fires "came_online" THEN "started_gaming"
--   Online + Gaming -> Offline: fires "stopped_gaming" THEN "went_offline"
local function apply_gamer_state(self, g, new_online, new_gaming, new_playing, new_device, custom_status)
	if not g.enabled then return end
	new_online = (new_online == true)
	new_gaming = new_online and (new_gaming == true) or false
	new_playing = new_online and tostring(new_playing or "") or ""
	new_device = new_online and tostring(new_device or "") or ""
	local new_status = (custom_status and custom_status ~= "")
		and custom_status
		or build_status_text(new_online, new_gaming, new_playing, new_device)

	if not g.baseline then
		g.online = new_online
		g.gaming = new_gaming
		g.playing = new_playing
		g.device = new_device
		g.status_text = new_status
		g.baseline = true
		if self.env.on_gamer_updated then
			self.env.on_gamer_updated(g.slot, copy_gamer(g))
		end
		return
	end

	local prev_online = g.online
	local prev_gaming = g.gaming
	local changed = (prev_online ~= new_online)
		or (prev_gaming ~= new_gaming)
		or (g.playing ~= new_playing)
		or (g.device ~= new_device)
		or (g.status_text ~= new_status)

	g.online = new_online
	g.gaming = new_gaming
	g.playing = new_playing
	g.device = new_device
	g.status_text = new_status

	local snap = copy_gamer(g)
	if changed and self.env.on_gamer_updated then
		self.env.on_gamer_updated(g.slot, snap)
	end

	if self.env.on_gamer_event then
		if not prev_online and new_online then
			self.env.on_gamer_event(g.slot, "came_online", snap)
		end
		if not prev_gaming and new_gaming then
			self.env.on_gamer_event(g.slot, "started_gaming", snap)
		end
		if prev_gaming and not new_gaming then
			self.env.on_gamer_event(g.slot, "stopped_gaming", snap)
		end
		if prev_online and not new_online then
			self.env.on_gamer_event(g.slot, "went_offline", snap)
		end
	end
end

local function is_self_gamer(self, g)
	if g.is_self then return true end
	local sx = self_xuid(self)
	if sx and g.xuid and tostring(g.xuid) == tostring(sx) then return true end
	local sg = self_gamertag(self)
	if sg ~= "" and g.gamertag ~= "" and g.gamertag:lower() == sg:lower() then return true end
	return false
end

local function evaluate_gamer(self, g)
	if not g.enabled then return end
	if is_self_gamer(self, g) and self.local_console.awake then
		local title = self.local_console.title_name or ""
		local gaming = self.local_console.is_game and title ~= ""
		local dev = self.local_console.device_name or "Xbox"
		apply_gamer_state(self, g, true, gaming, title, dev, nil)
		return
	end
	if g.not_on_friends then
		apply_gamer_state(self, g, false, false, "", "", "Not on the friends list")
		return
	end
	local cp = g.xuid and self.cloud_presence[tostring(g.xuid)] or nil
	if cp then
		apply_gamer_state(self, g, cp.online, cp.gaming, cp.playing, cp.device, cp.status_text)
	end
end

local function resolve_slot_from_cache(self, g)
	if not g.enabled then return end
	local sel = util.trim(tostring(g.selection or ""))
	if sel == "" or sel == "(None)" then return end
	local stripped = util.trim(sel:gsub("%s*%(Me%)$", ""))
	local sg = self_gamertag(self)
	local sx = self_xuid(self)
	if sel:find("%(Me%)$") or (sg ~= "" and stripped:lower() == sg:lower()) then
		g.is_self = true
		g.not_on_friends = false
		if sx then g.xuid = tostring(sx) end
		g.gamertag = sg ~= "" and sg or stripped
		return
	end
	for _, f in ipairs(self.friends_raw) do
		if f.gamertag and f.gamertag:lower() == stripped:lower() then
			g.is_self = false
			g.not_on_friends = false
			g.xuid = f.xuid
			g.gamertag = f.gamertag
			return
		end
	end
	g.gamertag = stripped
	g.not_on_friends = (self.friends_loaded == true)
end

local function auth_http(self, req_fn, cb, reauth)
	if not self.env.auth then
		if cb then cb(false, "not signed in") end
		return
	end
	self.env.auth:creds(function(ok, creds, text)
		if not ok or type(creds) ~= "table" then
			if cb then cb(false, text or "not signed in") end
			return
		end
		local req = req_fn(creds)
		if not req then
			if cb then cb(false, "missing xuid") end
			return
		end
		self.env.http(req, function(r)
			if r.code == 401 and not reauth then
				self.env.auth:invalidate()
				return auth_http(self, req_fn, cb, true)
			end
			if cb then cb(true, r, creds) end
		end)
	end)
end

local function resolve_gamertag_remote(self, slot, gamertag)
	if not gamertag or gamertag == "" then return end
	auth_http(self, function(creds)
		return {
			method = "GET",
			url = string.format(S.PROFILE_GT_URL, util.url_encode(gamertag)),
			headers = {
				Authorization = creds.header,
				["x-xbl-contract-version"] = "2",
				Accept = "application/json",
				["Accept-Language"] = "en-US",
			},
		}
	end, function(ok, r)
		if not ok or not r.ok or type(r.json) ~= "table" then return end
		local pu = type(r.json.profileUsers) == "table" and r.json.profileUsers[1] or nil
		if type(pu) ~= "table" or not pu.id then return end
		local g = self.gamers[slot]
		if not g or not g.enabled then return end
		if g.gamertag:lower() == gamertag:lower() then
			g.xuid = tostring(pu.id)
			if self.env.on_gamer_updated then
				self.env.on_gamer_updated(slot, copy_gamer(g))
			end
		end
	end)
end

local function schedule_presence(self)
	if self.presence_timer then self.presence_timer() self.presence_timer = nil end
	if not self.running then return end
	self.presence_timer = self.env.after(S.PRESENCE_POLL_SEC, function()
		self.presence_timer = nil
		if not self.running then return end
		self:poll_presence()
		schedule_presence(self)
	end)
end

local function schedule_friends(self)
	if self.friends_timer then self.friends_timer() self.friends_timer = nil end
	if not self.running then return end
	local interval = self.people_tab_open and S.FRIENDS_OPEN_POLL_SEC or S.FRIENDS_POLL_SEC
	self.friends_timer = self.env.after(interval, function()
		self.friends_timer = nil
		if not self.running then return end
		self:fetch_friends()
		schedule_friends(self)
	end)
end

function S:start()
	self:stop()
	self.running = true
	self:fetch_profile(function()
		for i = 1, 4 do resolve_slot_from_cache(self, self.gamers[i]) end
		self:poll_presence()
	end)
	self:fetch_friends()
	schedule_presence(self)
	schedule_friends(self)
end

function S:stop()
	self.running = false
	if self.presence_timer then self.presence_timer() self.presence_timer = nil end
	if self.friends_timer then self.friends_timer() self.friends_timer = nil end
end

function S:clear()
	self:stop()
	self.profile = { xuid = nil, gamertag = "", gamerpic = "", gamerscore = 0 }
	self.friends_raw = {}
	self.friends_loaded = false
	self.friends_view = { online = {}, offline = {}, offline_more_count = 0 }
	self.cloud_presence = {}
	for i = 1, 4 do
		local g = self.gamers[i]
		g.xuid = nil
		g.not_on_friends = false
		g.online = false
		g.gaming = false
		g.playing = ""
		g.device = ""
		g.status_text = ""
		g.baseline = false
	end
end

function S:set_people_tab_open(open)
	local is_open = (open == true)
	if is_open == self.people_tab_open then return end
	self.people_tab_open = is_open
	if self.running then
		if is_open then self:fetch_friends() end
		schedule_friends(self)
	end
end

function S:fetch_profile(cb)
	auth_http(self, function(creds)
		if not creds.xuid then return nil end
		return {
			method = "GET",
			url = string.format(S.PROFILE_URL, util.url_encode(tostring(creds.xuid))),
			headers = {
				Authorization = creds.header,
				["x-xbl-contract-version"] = "2",
				Accept = "application/json",
				["Accept-Language"] = "en-US",
			},
		}
	end, function(ok, r, creds)
		if not ok or not r.ok or type(r.json) ~= "table" then
			if cb then cb(false, ok and (r.err or ("HTTP " .. tostring(r.code))) or r) end
			return
		end
		local pu = type(r.json.profileUsers) == "table" and r.json.profileUsers[1] or nil
		local settings = {}
		if type(pu) == "table" and type(pu.settings) == "table" then
			for _, item in ipairs(pu.settings) do
				if type(item) == "table" and item.id then
					settings[item.id] = item.value
				end
			end
		end
		local xuid = (pu and pu.id and tostring(pu.id)) or (creds and creds.xuid) or self.profile.xuid
		local gtg = settings.UniqueModernGamertag or settings.ModernGamertag or settings.Gamertag
			or settings.GameDisplayName or (creds and creds.gamertag) or self.profile.gamertag
		self.profile = {
			xuid = xuid,
			gamertag = tostring(gtg or ""),
			gamerpic = tostring(settings.GameDisplayPicRaw or ""),
			gamerscore = tonumber(settings.Gamerscore) or 0,
		}
		for i = 1, 4 do resolve_slot_from_cache(self, self.gamers[i]) end
		if self.env.on_profile_updated then self.env.on_profile_updated(self.profile) end
		if cb then cb(true, self.profile) end
	end)
end

function S:fetch_friends(cb)
	if self.friends_in_flight then
		if cb then cb(false, "already in flight") end
		return
	end
	self.friends_in_flight = true
	auth_http(self, function(creds)
		return {
			method = "GET",
			url = S.PEOPLEHUB_URL,
			headers = {
				Authorization = creds.header,
				["x-xbl-contract-version"] = "5",
				Accept = "application/json",
				["Accept-Language"] = "en-US",
			},
		}
	end, function(ok, r)
		self.friends_in_flight = false
		if not ok or not r.ok or type(r.json) ~= "table" or type(r.json.people) ~= "table" then
			if cb then cb(false, ok and (r.err or ("HTTP " .. tostring(r.code))) or r) end
			return
		end
		local raw_list = {}
		local online, all_offline = {}, {}
		for _, p in ipairs(r.json.people) do
			if type(p) == "table" and p.xuid then
				local state = tostring(p.presenceState or "Offline")
				local dev = ""
				if type(p.presenceDevices) == "table" and p.presenceDevices[1] then
					dev = device_label(tostring(p.presenceDevices[1]))
				elseif type(p.presenceDetails) == "table" and type(p.presenceDetails[1]) == "table" then
					dev = device_label(tostring(p.presenceDetails[1].Device or ""))
				end
				local last_seen_iso = ""
				local last_seen = 0
				if type(p.lastSeenDateTimeUtc) == "string" then
					last_seen_iso = p.lastSeenDateTimeUtc
					last_seen = util.iso_to_epoch(p.lastSeenDateTimeUtc) or 0
				end
				local is_online_state = (state == "Online" or state == "Away")
				local last_seen_text = is_online_state and "" or format_last_seen(self.env.now and self.env.now() or 0, last_seen)
				local status_text
				if is_online_state then
					status_text = tostring(p.presenceText or state)
				elseif last_seen_text ~= "" then
					status_text = last_seen_text
				else
					status_text = tostring(p.presenceText or "Offline")
				end
				local gtg = tostring(p.modernGamertag or p.gamertag or p.displayName or "")
				local entry = {
					xuid = tostring(p.xuid),
					gamertag = gtg,
					gamerpic = tostring(p.displayPicRaw or ""),
					gamerscore = tonumber(p.gamerScore) or 0,
					state = state,
					status_text = status_text,
					device = dev,
					last_seen = last_seen_iso,
					last_seen_text = last_seen_text,
					last_seen_ts = last_seen,
				}
				raw_list[#raw_list + 1] = entry
				if is_online_state then
					online[#online + 1] = entry
				else
					all_offline[#all_offline + 1] = entry
				end
			end
		end
		table.sort(online, function(a, b) return a.gamertag:lower() < b.gamertag:lower() end)
		table.sort(all_offline, function(a, b)
			if a.last_seen_ts ~= b.last_seen_ts then return a.last_seen_ts > b.last_seen_ts end
			return a.gamertag:lower() < b.gamertag:lower()
		end)
		local capped_offline = {}
		local limit = math.min(#all_offline, S.MAX_OFFLINE_FRIENDS)
		for i = 1, limit do capped_offline[i] = all_offline[i] end
		local more = math.max(0, #all_offline - S.MAX_OFFLINE_FRIENDS)

		self.friends_raw = raw_list
		self.friends_loaded = true
		self.friends_view = {
			online = online,
			offline = capped_offline,
			offline_more_count = more,
		}
		for i = 1, 4 do
			local g = self.gamers[i]
			resolve_slot_from_cache(self, g)
			if g.enabled and g.not_on_friends then
				evaluate_gamer(self, g)
			end
		end
		if self.env.on_friends_updated then self.env.on_friends_updated(self.friends_view) end
		if cb then cb(true, self.friends_view) end
	end)
end

function S:set_gamer_slot(slot, selection_label)
	if type(slot) ~= "number" or slot < 1 or slot > 4 then return end
	local label = util.trim(tostring(selection_label or ""))
	if label == "" or label == "(None)" then
		self.gamers[slot] = make_empty_gamer(slot)
		if self.env.on_gamer_updated then
			self.env.on_gamer_updated(slot, copy_gamer(self.gamers[slot]))
		end
		return
	end
	local g = make_empty_gamer(slot)
	g.enabled = true
	g.selection = label
	g.baseline = false -- first poll populates variables WITHOUT firing events
	self.gamers[slot] = g
	resolve_slot_from_cache(self, g)
	if g.not_on_friends then
		g.status_text = "Not on the friends list"
	elseif not g.xuid and not g.is_self and g.gamertag ~= "" and self.env.auth then
		if not self.env.auth.signed_in or self.env.auth:signed_in() then
			resolve_gamertag_remote(self, slot, g.gamertag)
		end
	end
	if self.env.on_gamer_updated then
		self.env.on_gamer_updated(slot, copy_gamer(g))
	end
end

-- Local-console fast-path for the signed-in account (overrides cloud presence lag & Quick Resume).
function S:set_local_console_state(state)
	if type(state) ~= "table" then return end
	self.local_console = {
		awake = util.to_bool(state.awake),
		title_name = util.trim(tostring(state.title_name or "")),
		is_game = util.to_bool(state.is_game),
		device_name = util.trim(tostring(state.device_name or "Xbox")),
	}
	if self.local_console.device_name == "" then self.local_console.device_name = "Xbox" end
	for i = 1, 4 do
		local g = self.gamers[i]
		if g.enabled and is_self_gamer(self, g) then
			evaluate_gamer(self, g)
		end
	end
end

local function parse_presence_entry(self, entry)
	local state = tostring(entry.state or "Offline")
	local online = (state == "Online" or state == "Away")
	if not online then
		return { online = false, gaming = false, playing = "", device = "", status_text = "Offline" }
	end

	local best_dev, best_title, best_score = "", nil, -1
	if type(entry.devices) == "table" then
		for _, dev in ipairs(entry.devices) do
			if type(dev) == "table" then
				local dlabel = device_label(tostring(dev.type or ""))
				if best_dev == "" and dlabel ~= "" then best_dev = dlabel end
				if type(dev.titles) == "table" then
					for _, t in ipairs(dev.titles) do
						if type(t) == "table" then
							local score = 0
							if t.state == "Active" then score = score + 10 end
							if t.placement == "Full" then score = score + 5 end
							local is_g = is_game_title(self, { title_id = tonumber(t.id), name = t.name })
							if is_g then score = score + 20 end
							if score > best_score then
								best_score = score
								best_dev = dlabel
								best_title = {
									id = tonumber(t.id),
									name = tostring(t.name or ""),
									is_game = is_g,
									rich = type(t.activity) == "table" and t.activity.richPresence or nil,
								}
							end
						end
					end
				end
			end
		end
	end

	local playing = best_title and best_title.name or ""
	local gaming = best_title and best_title.is_game or false
	local status_text = build_status_text(true, gaming, playing, best_dev)
	return {
		online = true,
		gaming = gaming,
		playing = playing,
		device = best_dev,
		status_text = status_text,
	}
end

function S:poll_presence(cb)
	if self.presence_in_flight then
		if cb then cb(false, "already in flight") end
		return
	end
	local xuids, seen = {}, {}
	for i = 1, 4 do
		local g = self.gamers[i]
		if g.enabled then
			resolve_slot_from_cache(self, g)
			if g.xuid and not seen[g.xuid] then
				seen[g.xuid] = true
				xuids[#xuids + 1] = tostring(g.xuid)
			end
		end
	end

	if #xuids == 0 then
		for i = 1, 4 do evaluate_gamer(self, self.gamers[i]) end
		if cb then cb(true) end
		return
	end

	self.presence_in_flight = true
	auth_http(self, function(creds)
		return {
			method = "POST",
			url = S.PRESENCE_BATCH_URL,
			body = util.json_encode({ users = xuids, level = "all" }),
			headers = {
				Authorization = creds.header,
				["x-xbl-contract-version"] = "3",
				["Content-Type"] = "application/json",
				Accept = "application/json",
				["Accept-Language"] = "en-US",
			},
		}
	end, function(ok, r)
		self.presence_in_flight = false
		if not ok or not r.ok or type(r.json) ~= "table" then
			if cb then cb(false, ok and (r.err or ("HTTP " .. tostring(r.code))) or r) end
			return
		end
		for _, entry in ipairs(r.json) do
			if type(entry) == "table" and entry.xuid then
				self.cloud_presence[tostring(entry.xuid)] = parse_presence_entry(self, entry)
			end
		end
		for i = 1, 4 do
			evaluate_gamer(self, self.gamers[i])
		end
		if cb then cb(true) end
	end)
end

function S:get_picker_options()
	local opts = { "(None)" }
	local seen = {}
	local sg = self_gamertag(self)
	if sg ~= "" then
		opts[#opts + 1] = sg .. " (Me)"
		seen[sg:lower()] = true
	end
	local friend_names = {}
	for _, f in ipairs(self.friends_raw) do
		if f.gamertag and f.gamertag ~= "" and not seen[f.gamertag:lower()] then
			seen[f.gamertag:lower()] = true
			friend_names[#friend_names + 1] = f.gamertag
		end
	end
	table.sort(friend_names, function(a, b) return a:lower() < b:lower() end)
	for _, name in ipairs(friend_names) do
		opts[#opts + 1] = name
	end
	return opts
end

function S:get_state()
	local gamers_out = {}
	for i = 1, 4 do
		gamers_out[i] = copy_gamer(self.gamers[i])
	end
	return {
		profile = {
			xuid = self.profile.xuid,
			gamertag = self.profile.gamertag,
			gamerpic = self.profile.gamerpic,
			gamerscore = self.profile.gamerscore,
		},
		gamers = gamers_out,
		friends = {
			online = self.friends_view.online,
			offline = self.friends_view.offline,
			offline_more_count = self.friends_view.offline_more_count,
		},
	}
end

return S
