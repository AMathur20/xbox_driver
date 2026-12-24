-- Pure normalizer for SmartGlass ConsoleStatus (0x001E) and MediaState (0x0F03) bodies.
-- Zero C4 calls, zero openssl dependency, strict Lua 5.1 arithmetic.

local MediaState = {}

local byte = string.byte

local MEDIA_TYPES = {
	[0] = "none",
	[1] = "music",
	[2] = "video",
	[3] = "image",
	[4] = "conversation",
	[5] = "game",
}

local PLAYBACK_STATUSES = {
	[0] = "closed",
	[1] = "changing",
	[2] = "stopped",
	[3] = "playing",
	[4] = "paused",
}

-- Safe 64-bit big-endian 100ns tick conversion to seconds (accurate even above 2^32 ticks).
local function ticks_to_sec(v)
	if type(v) == "number" then
		if v ~= v or v < 0 then return 0 end
		return v / 10000000
	end
	if type(v) ~= "string" or #v ~= 8 then return 0 end
	local hi = byte(v, 1) * 16777216 + byte(v, 2) * 65536 + byte(v, 3) * 256 + byte(v, 4)
	local lo = byte(v, 5) * 16777216 + byte(v, 6) * 65536 + byte(v, 7) * 256 + byte(v, 8)
	return (hi * 4294967296 + lo) / 10000000
end

local function norm_media_type(v)
	if type(v) == "string" then
		local low = v:lower()
		if low == "none" or low == "music" or low == "video"
			or low == "image" or low == "conversation" or low == "game" then
			return low
		end
		return "none"
	end
	return MEDIA_TYPES[v] or "none"
end

local function norm_playback_status(v)
	if type(v) == "string" then
		local low = v:lower()
		if low == "closed" or low == "changing" or low == "stopped"
			or low == "playing" or low == "paused" then
			return low
		end
		return "stopped"
	end
	return PLAYBACK_STATUSES[v] or "stopped"
end

function MediaState.empty()
	return {
		title_id = 0,
		aum = "",
		asset_id = "",
		media_type = "none",
		sound_level = 0,
		enabled_commands = 0,
		playback_status = "stopped",
		rate = 0,
		position_s = 0,
		duration_s = 0,
		min_seek_s = 0,
		max_seek_s = 0,
		title = "",
		subtitle = "",
		artist = "",
		album = "",
		show_title = "",
		season = "",
		episode = "",
		updated_at = 0,
		metadata = {},
	}
end

function MediaState.parse_console_status(body)
	body = type(body) == "table" and body or {}
	local major = tonumber(body.major_version) or 0
	local minor = tonumber(body.minor_version) or 0
	local build = tonumber(body.build_number) or 0
	local os_version = ""
	if major > 0 or minor > 0 or build > 0 then
		os_version = string.format("%d.%d.%d", major, minor, build)
	end

	local active_titles = {}
	local focus_title = nil
	for _, t in ipairs(body.active_titles or {}) do
		if type(t) == "table" then
			local item = {
				title_id = tonumber(t.title_id) or 0,
				aum = type(t.aum) == "string" and t.aum or "",
				product_id = t.product_id,
				sandbox_id = t.sandbox_id,
				has_focus = t.has_focus == true,
				title_location = tonumber(t.title_location) or 0,
			}
			active_titles[#active_titles + 1] = item
			if item.has_focus then
				-- Prefer full-screen title (location 0) if multiple entries report has_focus.
				if not focus_title or (focus_title.title_location ~= 0 and item.title_location == 0) then
					focus_title = item
				end
			end
		end
	end

	return {
		os_version = os_version,
		major_version = major,
		minor_version = minor,
		build_number = build,
		locale = type(body.locale) == "string" and body.locale or "",
		live_tv_provider = tonumber(body.live_tv_provider) or 0,
		focus_title = focus_title,
		active_titles = active_titles,
	}
end

function MediaState.parse_media_state(body, now_sec)
	if type(body) ~= "table" then
		local e = MediaState.empty()
		e.updated_at = now_sec or 0
		return e
	end

	local metadata = {}
	local ci = {}
	if type(body.metadata) == "table" then
		if #body.metadata > 0 then
			for _, entry in ipairs(body.metadata) do
				if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
					local val = type(entry.value) == "string" and entry.value or tostring(entry.value or "")
					metadata[entry.name] = val
					ci[entry.name:lower()] = val
				end
			end
		else
			for k, v in pairs(body.metadata) do
				if type(k) == "string" and k ~= "" then
					local val = type(v) == "string" and v or tostring(v or "")
					metadata[k] = val
					ci[k:lower()] = val
				end
			end
		end
	end

	local start_s = ticks_to_sec(body.media_start)
	local end_s = ticks_to_sec(body.media_end)
	local pos_s = ticks_to_sec(body.position)
	local duration_s = end_s
	if start_s > 0 and end_s > start_s then
		duration_s = end_s - start_s
		if pos_s >= start_s then
			pos_s = pos_s - start_s
		end
	end

	local title = ci["title"] or ci["tracktitle"] or ci["episodename"] or ""
	local subtitle = ci["subtitle"] or ci["tracksubtitle"] or ""
	local artist = ci["artist"] or ci["albumartist"] or ci["musicartist"] or ""
	local album = ci["album"] or ci["albumtitle"] or ""
	local show_title = ci["showtitle"] or ci["series"] or ci["seriestitle"] or ""
	local season = ci["season"] or ci["seasonnumber"] or ""
	local episode = ci["episode"] or ci["episodenumber"] or ""

	return {
		title_id = tonumber(body.title_id) or 0,
		aum = type(body.aum) == "string" and body.aum or (type(body.aum_id) == "string" and body.aum_id or ""),
		asset_id = type(body.asset_id) == "string" and body.asset_id or "",
		media_type = norm_media_type(body.media_type),
		sound_level = tonumber(body.sound_level) or 0,
		enabled_commands = tonumber(body.enabled_commands) or 0,
		playback_status = norm_playback_status(body.playback_status),
		rate = tonumber(body.rate) or 0,
		position_s = pos_s,
		duration_s = duration_s,
		min_seek_s = ticks_to_sec(body.min_seek),
		max_seek_s = ticks_to_sec(body.max_seek),
		title = title,
		subtitle = subtitle,
		artist = artist,
		album = album,
		show_title = show_title,
		season = season,
		episode = episode,
		updated_at = now_sec or 0,
		metadata = metadata,
	}
end

return MediaState
