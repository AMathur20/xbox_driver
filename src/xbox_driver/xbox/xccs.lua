-- Copyright 2026 amathur20.
-- Licensed under the Apache License, Version 2.0.
--
-- Xbox Cloud Console Services (xccs.xboxlive.com) client:
--   * Console list + console model normalization (/lists/devices?queryCurrentDevice=false&includeStorageDevices=true)
--   * Storage drives polling (15 min) + default install drive detection + +5 GB hysteresis Storage Low / Storage OK
--   * Installed games & apps catalog (/lists/installedApps)
--   * Cloud commands (/commands): Power/WakeUp, Power/TurnOff, Power/Reboot,
--     Shell/ActivateApplicationWithOneStoreProductId, Shell/ActivateApplicationWithUri,
--     Shell/TerminateApplication, Shell/GoHome, Shell/GoBack, Media/*
--   * Automatic 401 re-auth (once) and ErrorCallingWNS / 5xx / 429 retries.

local util = require("xbox.util")

local X = {}
X.__index = X

X.BASE = "https://xccs.xboxlive.com"
X.STORAGE_POLL_SEC = 900
X.STORAGE_HYSTERESIS_GB = 5
X.BYTES_PER_GB = 1073741824
X.TRIES = 3
X.RETRY_GAPS = { 5, 15 }
X.RETRY_AFTER_MAX = 30

X.CONSOLE_TYPES = {
	XboxSeriesX = { label = "Xbox Series X", key = "xbox_series_x" },
	XboxSeriesS = { label = "Xbox Series S", key = "xbox_series_s" },
	XboxOneX    = { label = "Xbox One X",    key = "xbox" },
	XboxOneS    = { label = "Xbox One S",    key = "xbox" },
	XboxOne     = { label = "Xbox One",      key = "xbox" },
}

X.MEDIA_COMMANDS = {
	Play           = "Play",
	Pause          = "Pause",
	["Play/Pause"] = "Play",
	Stop           = "Stop",
	Next           = "Next",
	NextTrack      = "Next",
	Previous       = "Previous",
	PreviousTrack  = "Previous",
	["Fast Forward"] = "FastForward",
	FastForward    = "FastForward",
	Rewind         = "Rewind",
}

X.RETRY_ERRORS = {
	ErrorCallingWNS = true,
}

X.ERRORS = {
	RemoteManagementDisabled = "Remote features are off on the console",
	XboxNotPaired            = "console not in this account",
	CurrentConsoleNotFound   = "console not in this account",
	XboxDataNotFound         = "console not in this account",
	ErrorCallingWNS          = "Xbox Live could not reach the console",
}

local function round1(n)
	return math.floor(n * 10 + 0.5) / 10
end

local function normalize_console_type(raw)
	local info = type(raw) == "string" and X.CONSOLE_TYPES[raw] or nil
	if info then return info.label, info.key end
	if type(raw) == "string" and raw ~= "" then
		local lower = raw:lower()
		if lower:find("series x", 1, true) then return "Xbox Series X", "xbox_series_x" end
		if lower:find("series s", 1, true) then return "Xbox Series S", "xbox_series_s" end
		return raw, "xbox"
	end
	return "Xbox", "xbox"
end

function X.new(env)
	local self = setmetatable({ env = env }, X)
	self.devices = {}
	self.storage = {
		drives = {},
		default_free_gb = 0,
		default_total_gb = 0,
		default_free_pct = 0,
		low = false,
		text = "",
	}
	self.storage_threshold_gb = 50
	self.storage_low = false
	self.storage_timer = nil
	self.storage_polling = false
	self.installed = { games = {}, apps = {}, all = {}, updated_at = 0 }
	return self
end

local function build_storage_summary(drives, low)
	local def = nil
	for _, d in ipairs(drives) do
		if d.is_default then def = d break end
	end
	if not def then def = drives[1] end

	local parts = {}
	if def then
		parts[#parts + 1] = string.format("%s: %.1f GB free (%d%%)", def.name, def.free_gb, def.free_pct)
	end
	for _, d in ipairs(drives) do
		if d ~= def then
			parts[#parts + 1] = string.format("%s: %.1f GB free (%d%%)", d.name, d.free_gb, d.free_pct)
		end
	end
	return {
		drives = drives,
		default_free_gb = def and def.free_gb or 0,
		default_total_gb = def and def.total_gb or 0,
		default_free_pct = def and def.free_pct or 0,
		low = low,
		text = table.concat(parts, ", "),
	}
end

local function evaluate_storage(self, drives)
	local def = nil
	for _, d in ipairs(drives) do
		if d.is_default then def = d break end
	end
	if not def then def = drives[1] end

	local fired_low = false
	local fired_ok = false
	local thresh = self.storage_threshold_gb
	if not thresh or thresh <= 0 or not def then
		self.storage_low = false
	else
		if not self.storage_low and def.free_gb < thresh then
			self.storage_low = true
			fired_low = true
		elseif self.storage_low and def.free_gb >= (thresh + X.STORAGE_HYSTERESIS_GB) then
			self.storage_low = false
			fired_ok = true
		end
	end

	local summary = build_storage_summary(drives, self.storage_low)
	self.storage = summary
	if self.env.on_storage_change then self.env.on_storage_change(summary) end
	if fired_low and self.env.on_storage_low then self.env.on_storage_low(summary) end
	if fired_ok and self.env.on_storage_ok then self.env.on_storage_ok(summary) end
	return summary
end

local function parse_storage_drives(raw_drives)
	local drives = {}
	if type(raw_drives) ~= "table" then return drives end
	for _, d in ipairs(raw_drives) do
		if type(d) == "table" then
			local free_bytes = tonumber(d.freeSpaceBytes) or 0
			local total_bytes = tonumber(d.totalSpaceBytes) or 0
			local free_gb = round1(free_bytes / X.BYTES_PER_GB)
			local total_gb = round1(total_bytes / X.BYTES_PER_GB)
			local free_pct = total_bytes > 0 and math.floor((free_bytes / total_bytes) * 100 + 0.5) or 0
			drives[#drives + 1] = {
				id = tostring(d.storageDeviceId or ""),
				name = tostring(d.storageDeviceName or "Storage"),
				is_default = util.to_bool(d.isDefault),
				free_bytes = free_bytes,
				total_bytes = total_bytes,
				free_gb = free_gb,
				total_gb = total_gb,
				free_pct = free_pct,
			}
		end
	end
	return drives
end

function X:set_storage_threshold_gb(gb_or_nil)
	local val = nil
	if type(gb_or_nil) == "number" then
		if gb_or_nil > 0 then val = gb_or_nil end
	elseif type(gb_or_nil) == "string" then
		local num = tonumber(gb_or_nil:match("(%d+)"))
		if num and num > 0 then val = num end
	end
	self.storage_threshold_gb = val
	if #self.storage.drives > 0 then
		evaluate_storage(self, self.storage.drives)
	else
		self.storage_low = false
		self.storage.low = false
	end
end

-- Execute an authenticated XCCS HTTP request with single 401 re-auth.
local function xccs_http(self, method, path, body_tbl, cb, reauth)
	if not self.env.auth then
		if cb then cb(false, "not signed in") end
		return
	end
	self.env.auth:header(function(ok, header, text)
		if not ok then
			if cb then cb(false, text or "not signed in") end
			return
		end
		local headers = {
			Authorization = header,
			["x-xbl-contract-version"] = "4",
			skillplatform = "RemoteManagement",
			Accept = "application/json",
		}
		local body = nil
		if body_tbl ~= nil then
			headers["Content-Type"] = "application/json"
			body = util.json_encode(body_tbl)
		end
		self.env.http({
			method = method,
			url = X.BASE .. path,
			headers = headers,
			body = body,
		}, function(r)
			if r.code == 401 and not reauth then
				self.env.auth:invalidate()
				return xccs_http(self, method, path, body_tbl, cb, true)
			end
			if cb then cb(true, r) end
		end)
	end)
end

-- Ingest raw /lists/devices result array (can be fed directly from power.lua to avoid duplicate HTTP).
function X:ingest_devices(raw_result)
	if type(raw_result) ~= "table" then return self.devices end
	local list = {}
	local target_id = self.env.live_id and self.env.live_id() or nil
	local matched_storage = nil

	for _, d in ipairs(raw_result) do
		if type(d) == "table" then
			local ctype, model_key = normalize_console_type(d.consoleType)
			local id = tostring(d.id or "")
			local name = type(d.name) == "string" and util.trim(d.name) or id
			local item = {
				id = id,
				name = name,
				console_type = ctype,
				console_model_key = model_key,
				power_state = tostring(d.powerState or "Unknown"),
				remote_enabled = util.to_bool(d.remoteManagementEnabled),
			}
			list[#list + 1] = item
			if type(d.storageDevices) == "table" and #d.storageDevices > 0 then
				if target_id and id:upper() == target_id:upper() then
					matched_storage = d.storageDevices
				elseif not matched_storage and not target_id then
					matched_storage = d.storageDevices
				end
			end
		end
	end
	self.devices = list
	if matched_storage then
		evaluate_storage(self, parse_storage_drives(matched_storage))
	end
	return self.devices
end

function X:list_devices(cb)
	xccs_http(self, "GET", "/lists/devices?queryCurrentDevice=false&includeStorageDevices=true", nil, function(ok, r)
		if not ok then
			if cb then cb(false, r) end
			return
		end
		local j = type(r.json) == "table" and r.json or nil
		if r.ok and j and type(j.result) == "table" then
			local devs = self:ingest_devices(j.result)
			if cb then cb(true, devs) end
		else
			local err = r.err or ("HTTP " .. tostring(r.code))
			if cb then cb(false, err) end
		end
	end)
end

function X:poll_storage(cb)
	local id = self.env.live_id and self.env.live_id() or nil
	if not id then
		if cb then cb(false, "Live ID is empty") end
		return
	end
	local path = "/lists/storageDevices?deviceId=" .. util.url_encode(id)
	xccs_http(self, "GET", path, nil, function(ok, r)
		if not ok then
			if cb then cb(false, r) end
			return
		end
		local j = type(r.json) == "table" and r.json or nil
		if r.ok and j and type(j.result) == "table" and #j.result > 0 then
			local summary = evaluate_storage(self, parse_storage_drives(j.result))
			if cb then cb(true, summary) end
			return
		end
		-- Fallback to /lists/devices?includeStorageDevices=true
		self:list_devices(function(dok, derr)
			if dok then
				if cb then cb(true, self.storage) end
			else
				if cb then cb(false, derr) end
			end
		end)
	end)
end

function X:start_storage_polling()
	self:stop_storage_polling()
	self.storage_polling = true
	local function schedule()
		if not self.storage_polling then return end
		self.storage_timer = self.env.after(X.STORAGE_POLL_SEC, function()
			self.storage_timer = nil
			if not self.storage_polling then return end
			self:poll_storage()
			schedule()
		end)
	end
	self:poll_storage()
	schedule()
end

function X:stop_storage_polling()
	self.storage_polling = false
	if self.storage_timer then
		self.storage_timer()
		self.storage_timer = nil
	end
end

function X:get_storage()
	return self.storage
end

function X:get_devices()
	return self.devices
end

local function by_name_asc(a, b)
	return tostring(a.name or ""):lower() < tostring(b.name or ""):lower()
end

function X:list_installed_apps(cb)
	local id = self.env.live_id and self.env.live_id() or nil
	if not id then
		if cb then cb(false, "Live ID is empty") end
		return
	end
	local path = "/lists/installedApps?deviceId=" .. util.url_encode(id)
	xccs_http(self, "GET", path, nil, function(ok, r)
		if not ok then
			if cb then cb(false, r) end
			return
		end
		local j = type(r.json) == "table" and r.json or nil
		if not (r.ok and j and type(j.result) == "table") then
			if cb then cb(false, r.err or ("HTTP " .. tostring(r.code))) end
			return
		end
		local games, apps, all = {}, {}, {}
		for _, raw in ipairs(j.result) do
			if type(raw) == "table" then
				local prod_id = tostring(raw.oneStoreProductId or raw.productId or "")
				local content_type = tostring(raw.contentType or "")
				local name = tostring(raw.name or "")
				local aumid = tostring(raw.aumid or "")
				local title_id = tonumber(raw.titleId) or raw.titleId
				local is_game = util.to_bool(raw.isGame) or (content_type:lower() == "game")
				if self.env.catalog and type(self.env.catalog.is_game) == "function" then
					is_game = self.env.catalog:is_game({
						title_id = title_id,
						aumid = aumid,
						name = name,
						is_game = is_game,
						content_type = content_type,
					})
				end
				local size_bytes = tonumber(raw.sizeInBytes) or 0
				local cached_art = nil
				if self.env.catalog and type(self.env.catalog.get_cached_art) == "function" then
					cached_art = (prod_id ~= "" and self.env.catalog:get_cached_art(prod_id))
						or (title_id and self.env.catalog:get_cached_art(tostring(title_id)))
				end
				local item = {
					id = prod_id,
					oneStoreProductId = prod_id,
					title_id = title_id,
					aumid = aumid,
					name = name,
					is_game = is_game,
					content_type = content_type ~= "" and content_type or (is_game and "Game" or "App"),
					size_bytes = size_bytes,
					size_gb = round1(size_bytes / X.BYTES_PER_GB),
					last_active_time = raw.lastActiveTime,
					art = cached_art or "",
				}
				all[#all + 1] = item
				if is_game then games[#games + 1] = item else apps[#apps + 1] = item end
			end
		end
		table.sort(games, by_name_asc)
		table.sort(apps, by_name_asc)
		table.sort(all, by_name_asc)
		self.installed = {
			games = games,
			apps = apps,
			all = all,
			updated_at = self.env.now(),
		}
		if self.env.on_apps_updated then self.env.on_apps_updated(self.installed) end
		if cb then cb(true, self.installed) end
	end)
end

function X:get_installed_apps()
	return self.installed
end

-- Execute an XCCS /commands request with ErrorCallingWNS, 5xx, transport, and 429 retry handling.
function X:send_command(cmd_type, cmd_name, parameters, cb)
	local id = self.env.live_id and self.env.live_id() or nil
	if not id then
		if cb then cb(false, "Live ID is empty") end
		return
	end
	local tries = 0
	local function attempt()
		local body_tbl = {
			destination = "Xbox",
			type = cmd_type,
			command = cmd_name,
			sessionId = self.env.session_id(),
			sourceId = "com.microsoft.smartglass",
			parameters = parameters or { {} },
			linkedXboxId = type(id) == "string" and id:upper() or id,
		}
		xccs_http(self, "POST", "/commands", body_tbl, function(ok, r)
			if not ok then
				if cb then cb(false, r) end
				return
			end
			local j = type(r.json) == "table" and r.json or {}
			local ec = type(j.status) == "table" and j.status.errorCode or nil
			local em = type(j.status) == "table" and j.status.errorMessage or nil
			if r.ok and (ec == nil or ec == "OK") then
				if cb then cb(true, j) end
				return
			end
			self.env.log("warn", "xccs: %s/%s failed (HTTP %s, errorCode=%s, errorMessage=%s)",
				cmd_type, cmd_name, tostring(r.code), tostring(ec), util.snippet(em or r.err or "", 80))
			local retryable = (r.err ~= nil)
				or (r.code and r.code >= 500)
				or (r.code == 429)
				or (r.ok and ec and X.RETRY_ERRORS[ec])
			if retryable then
				tries = tries + 1
				if tries < X.TRIES then
					local gap = X.RETRY_GAPS[tries] or 5
					if r.code == 429 and r.retry_after then
						gap = math.max(1, math.min(r.retry_after, X.RETRY_AFTER_MAX))
					end
					self.env.log("info", "xccs: %s/%s retrying (%s) in %d s", cmd_type, cmd_name,
						tostring(ec or r.err or r.code), gap)
					self.env.after(gap, attempt)
					return
				end
			end
			local reason = (ec and (X.ERRORS[ec] or tostring(ec)))
				or r.err
				or ("HTTP " .. tostring(r.code) .. " " .. util.snippet(r.body, 80))
			if cmd_type == "Power" and cmd_name == "WakeUp" and (ec == "ErrorCallingWNS" or not r.ok) then
				reason = reason .. " — check Xbox Settings > General > Power options > Sleep (Shutdown/energy-saving disables remote wake)"
			end
			if cb then cb(false, reason) end
		end)
	end
	attempt()
end

function X:launch_app(product_id, cb)
	if type(product_id) ~= "string" or product_id == "" then
		if cb then cb(false, "missing product id") end
		return
	end
	if product_id:find("://", 1, true) then
		return self:launch_uri(product_id, cb)
	end
	self:send_command("Shell", "ActivateApplicationWithOneStoreProductId",
		{ { oneStoreProductId = product_id } }, cb)
end

function X:launch_uri(uri, cb)
	if type(uri) ~= "string" or uri == "" then
		if cb then cb(false, "missing application uri") end
		return
	end
	self:send_command("Shell", "ActivateApplicationWithUri", { { uri = uri } }, cb)
end

function X:terminate_app(aumid, cb)
	if type(aumid) ~= "string" or aumid == "" then
		if cb then cb(false, "missing aumid") end
		return
	end
	self:send_command("Shell", "TerminateApplication", { { aumid = aumid } }, cb)
end

function X:go_home(cb)
	self:send_command("Shell", "GoHome", { {} }, cb)
end

function X:go_back(cb)
	self:send_command("Shell", "GoBack", { {} }, cb)
end

function X:reboot(cb)
	self:send_command("Power", "Reboot", { {} }, cb)
end

function X:wake_up(cb)
	self:send_command("Power", "WakeUp", { {} }, cb)
end

function X:turn_off(cb)
	self:send_command("Power", "TurnOff", { {} }, cb)
end

function X:media_command(cmd, cb)
	local mapped = X.MEDIA_COMMANDS[cmd]
	if not mapped then
		if cb then cb(false, "unsupported media command: " .. tostring(cmd)) end
		return
	end
	self:send_command("Media", mapped, { {} }, cb)
end

function X:clear()
	self:stop_storage_polling()
	self.devices = {}
	self.storage_low = false
	self.storage = {
		drives = {},
		default_free_gb = 0,
		default_total_gb = 0,
		default_free_pct = 0,
		low = false,
		text = "",
	}
	self.installed = { games = {}, apps = {}, all = {}, updated_at = 0 }
end

return X
