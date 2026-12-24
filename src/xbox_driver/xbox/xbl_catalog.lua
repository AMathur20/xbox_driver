-- Copyright 2026 amathur20.
-- Licensed under the Apache License, Version 2.0.
--
-- Microsoft DisplayCatalog v7.0 unauthenticated artwork batch lookup, TitleHub title image/type
-- resolver, bounded LRU persistence cache (200 entries, 14-day TTL), and game vs app classifier.
-- Zero direct C4 calls; strict Lua 5.1.

local util = require("xbox.util")

local C = {}
C.__index = C

C.MAX_CACHE = 200
C.CACHE_TTL_SEC = 14 * 86400
C.BATCH_SIZE = 20
C.STORE_KEY = "artwork_cache"
C.DISPLAY_CATALOG_URL = "https://displaycatalog.mp.microsoft.com/v7.0/products"
C.TITLEHUB_BATCH_URL = "https://titlehub.xboxlive.com/users/xuid(%s)/titles/batch/decoration/image"

C.IMAGE_PRIORITY = {
	"BoxArt",
	"BrandedKeyArt",
	"Tile",
	"Logo",
	"Poster",
	"TitledHeroArt",
	"SuperHeroArt",
}

-- Known system / dashboard / non-game Title IDs
C.NON_GAME_TITLE_IDS = {
	["714681658"]  = true, -- Xbox Home / Dashboard
	["1652248101"] = true, -- Settings
	["1297287259"] = true, -- System Settings
	["1536478497"] = true, -- Microsoft Store
	["1814140343"] = true, -- Microsoft Edge
	["1144039928"] = true, -- Media Player
	["1072692534"] = true, -- Blu-ray Player
}

-- Normalized lowercase names for system shells and media apps (must NOT trigger Game Started)
C.NON_GAME_NAMES = {
	["home"] = true,
	["xbox home"] = true,
	["dashboard"] = true,
	["guide"] = true,
	["settings"] = true,
	["store"] = true,
	["microsoft store"] = true,
	["my games & apps"] = true,
	["netflix"] = true,
	["youtube"] = true,
	["youtube tv"] = true,
	["hulu"] = true,
	["disney+"] = true,
	["disney plus"] = true,
	["prime video"] = true,
	["amazon prime video"] = true,
	["plex"] = true,
	["spotify"] = true,
	["apple tv"] = true,
	["apple music"] = true,
	["max"] = true,
	["hbo max"] = true,
	["peacock"] = true,
	["peacock tv"] = true,
	["paramount+"] = true,
	["paramount plus"] = true,
	["twitch"] = true,
	["crunchyroll"] = true,
	["edge"] = true,
	["microsoft edge"] = true,
	["media player"] = true,
	["movies & tv"] = true,
	["blu-ray"] = true,
	["blu-ray player"] = true,
	["espn"] = true,
	["fubo"] = true,
	["sling"] = true,
	["sling tv"] = true,
	["vudu"] = true,
	["fandango at home"] = true,
	["pandora"] = true,
	["iheartradio"] = true,
	["tidal"] = true,
	["kodi"] = true,
	["vlc"] = true,
	["xbox accessories"] = true,
	["xbox assist"] = true,
	["file explorer"] = true,
	["captures"] = true,
	["community"] = true,
}

C.NON_GAME_AUMID_PATTERNS = {
	"xbox%.dashboard",
	"xbox%.home",
	"xbox%.settings",
	"microsoft%.windowsstore",
	"microsoft%.microsoftedge",
	"microsoft%.mediaplayer",
	"microsoft%.zunemusic",
	"microsoft%.zunevideo",
	"microsoft%.xboxaccessories",
	"netflix",
	"youtube",
	"hulu",
	"disney",
	"amazonvideo",
	"primevideo",
	"plex",
	"spotify",
	"appletv",
	"hbomax",
	"warnermedia",
	"peacock",
	"paramount",
	"twitch",
	"crunchyroll",
	"bluray",
}

-- Compact pure-Lua RFC 8259 JSON decoder fallback (strict Lua 5.1, zero C4 dependency).
local function json_decode_fallback(str)
	if type(str) ~= "string" or str == "" then return nil end
	local pos, len = 1, #str

	local function skip_ws()
		local _, e = str:find("^[ \t\r\n]+", pos)
		if e then pos = e + 1 end
	end

	local parse_value

	local function parse_string()
		pos = pos + 1 -- skip opening quote
		local out = {}
		while pos <= len do
			local c = str:sub(pos, pos)
			if c == '"' then
				pos = pos + 1
				return table.concat(out)
			elseif c == "\\" then
				pos = pos + 1
				local esc = str:sub(pos, pos)
				pos = pos + 1
				if esc == '"' or esc == "\\" or esc == "/" then
					out[#out + 1] = esc
				elseif esc == "b" then out[#out + 1] = "\b"
				elseif esc == "f" then out[#out + 1] = "\f"
				elseif esc == "n" then out[#out + 1] = "\n"
				elseif esc == "r" then out[#out + 1] = "\r"
				elseif esc == "t" then out[#out + 1] = "\t"
				elseif esc == "u" then
					local hex = str:sub(pos, pos + 3)
					local code = tonumber(hex, 16)
					pos = pos + 4
					if code and code < 128 then
						out[#out + 1] = string.char(code)
					elseif code and code < 2048 then
						out[#out + 1] = string.char(192 + math.floor(code / 64), 128 + (code % 64))
					elseif code then
						out[#out + 1] = string.char(
							224 + math.floor(code / 4096),
							128 + (math.floor(code / 64) % 64),
							128 + (code % 64)
						)
					end
				end
			else
				local nxt = str:find('["\\]', pos)
				if not nxt then return nil end
				out[#out + 1] = str:sub(pos, nxt - 1)
				pos = nxt
			end
		end
		return nil
	end

	local function parse_array()
		pos = pos + 1
		local arr = {}
		skip_ws()
		if str:sub(pos, pos) == "]" then pos = pos + 1 return arr end
		while pos <= len do
			local v, ok = parse_value()
			if not ok then return nil end
			arr[#arr + 1] = v
			skip_ws()
			local c = str:sub(pos, pos)
			if c == "]" then pos = pos + 1 return arr end
			if c ~= "," then return nil end
			pos = pos + 1
		end
		return nil
	end

	local function parse_object()
		pos = pos + 1
		local obj = {}
		skip_ws()
		if str:sub(pos, pos) == "}" then pos = pos + 1 return obj end
		while pos <= len do
			skip_ws()
			if str:sub(pos, pos) ~= '"' then return nil end
			local k = parse_string()
			if not k then return nil end
			skip_ws()
			if str:sub(pos, pos) ~= ":" then return nil end
			pos = pos + 1
			local v, ok = parse_value()
			if not ok then return nil end
			obj[k] = v
			skip_ws()
			local c = str:sub(pos, pos)
			if c == "}" then pos = pos + 1 return obj end
			if c ~= "," then return nil end
			pos = pos + 1
		end
		return nil
	end

	parse_value = function()
		skip_ws()
		local c = str:sub(pos, pos)
		if c == '"' then
			local s = parse_string()
			return s, s ~= nil
		elseif c == "{" then
			local o = parse_object()
			return o, o ~= nil
		elseif c == "[" then
			local a = parse_array()
			return a, a ~= nil
		elseif str:sub(pos, pos + 3) == "true" then
			pos = pos + 4
			return true, true
		elseif str:sub(pos, pos + 4) == "false" then
			pos = pos + 5
			return false, true
		elseif str:sub(pos, pos + 3) == "null" then
			pos = pos + 4
			return nil, true
		else
			local num = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
			if num and num ~= "" then
				pos = pos + #num
				return tonumber(num), true
			end
		end
		return nil, false
	end

	local val, ok = parse_value()
	if not ok then return nil end
	return val
end

local function decode_json(env, raw)
	if type(raw) ~= "string" or raw == "" then return nil end
	if env and type(env.json_decode) == "function" then
		local ok, v = pcall(env.json_decode, raw)
		if ok then return v end
	end
	local ok, v = pcall(json_decode_fallback, raw)
	return ok and v or nil
end

local function normalize_url(uri)
	if type(uri) ~= "string" or uri == "" then return nil end
	if uri:sub(1, 2) == "//" then
		return "https:" .. uri
	end
	return uri
end

local function pick_best_image(images)
	if type(images) ~= "table" then return nil end
	local by_purpose = {}
	local fallback_uri = nil
	for _, img in ipairs(images) do
		if type(img) == "table" then
			local uri = normalize_url(img.Uri or img.url or img.uri)
			local purpose = img.ImagePurpose or img.type
			if uri then
				if not fallback_uri then fallback_uri = uri end
				if type(purpose) == "string" and not by_purpose[purpose] then
					by_purpose[purpose] = uri
				end
			end
		end
	end
	for _, purpose in ipairs(C.IMAGE_PRIORITY) do
		if by_purpose[purpose] then return by_purpose[purpose] end
	end
	return fallback_uri
end

function C.new(env)
	local self = setmetatable({ env = env }, C)
	self.cache = {}
	return self
end

local function prune_cache(self)
	local now = self.env.now()
	local entries = {}
	for k, v in pairs(self.cache) do
		if type(v) == "table" and type(v.url) == "string" and v.url ~= "" then
			local ts = tonumber(v.ts) or 0
			if (now - ts) <= C.CACHE_TTL_SEC then
				entries[#entries + 1] = { key = k, used = tonumber(v.used) or ts, entry = v }
			else
				self.cache[k] = nil
			end
		else
			self.cache[k] = nil
		end
	end
	if #entries > C.MAX_CACHE then
		table.sort(entries, function(a, b) return a.used > b.used end)
		for i = C.MAX_CACHE + 1, #entries do
			self.cache[entries[i].key] = nil
		end
	end
end

function C:load_cache()
	if not (self.env.store and self.env.store.get) then return end
	local raw = self.env.store.get(C.STORE_KEY)
	local decoded = decode_json(self.env, raw)
	if type(decoded) == "table" then
		self.cache = decoded
		prune_cache(self)
	end
end

function C:save_cache()
	if not (self.env.store and self.env.store.set) then return end
	prune_cache(self)
	self.env.store.set(C.STORE_KEY, util.json_encode(self.cache))
end

local function set_cache_entry(self, key, url, meta)
	if not key or key == "" or type(url) ~= "string" or url == "" then return end
	local now = self.env.now()
	local entry = {
		url = url,
		ts = now,
		used = now,
	}
	if type(meta) == "table" then
		if meta.name then entry.name = meta.name end
		if meta.is_game ~= nil then entry.is_game = meta.is_game and true or false end
	end
	self.cache[tostring(key)] = entry
	prune_cache(self)
end

-- Classifies Home, Settings, Store, and media apps as non-game (false);
-- respects explicit is_game == true / content_type == "Game" otherwise.
function C:is_game(title_info)
	if title_info == nil then return false end
	local info = type(title_info) == "table" and title_info or { name = tostring(title_info) }

	local tid = info.title_id or info.titleId
	if tid ~= nil and C.NON_GAME_TITLE_IDS[tostring(tid)] then
		return false
	end

	local name = util.trim(tostring(info.name or "")):lower()
	if name ~= "" and C.NON_GAME_NAMES[name] then
		return false
	end

	local aumid = tostring(info.aumid or info.aum or ""):lower()
	if aumid ~= "" then
		for _, pat in ipairs(C.NON_GAME_AUMID_PATTERNS) do
			if aumid:find(pat) then return false end
		end
	end

	if info.is_game ~= nil then return util.to_bool(info.is_game) end
	if info.isGame ~= nil then return util.to_bool(info.isGame) end

	local ctype = tostring(info.content_type or info.contentType or info.type or ""):lower()
	if ctype == "game" or ctype == "games" then return true end
	if ctype == "app" or ctype == "apps" or ctype == "application" or ctype == "system" then return false end

	if name ~= "" or (tid ~= nil and tonumber(tid) ~= 0) then
		return true
	end
	return false
end

function C:get_cached_art(key)
	if key == nil then return nil end
	local k = tostring(key)
	local entry = self.cache[k]
	if type(entry) ~= "table" or type(entry.url) ~= "string" then return nil end
	local now = self.env.now()
	if (now - (tonumber(entry.ts) or 0)) > C.CACHE_TTL_SEC then
		self.cache[k] = nil
		return nil
	end
	entry.used = now
	return entry.url
end

-- Unauthenticated DisplayCatalog v7.0 batch artwork lookup (20 bigIds per request).
function C:resolve_products(product_ids, cb)
	local art_map = {}
	local missing = {}
	local seen = {}

	if type(product_ids) == "table" then
		for _, raw_id in ipairs(product_ids) do
			local pid = util.trim(tostring(raw_id or ""))
			if pid ~= "" and not seen[pid] then
				seen[pid] = true
				local cached = self:get_cached_art(pid)
				if cached then
					art_map[pid] = cached
				else
					missing[#missing + 1] = pid
				end
			end
		end
	end

	if #missing == 0 then
		if cb then cb(art_map) end
		return
	end

	local batches = {}
	local i = 1
	while i <= #missing do
		local slice = {}
		local stop = math.min(i + C.BATCH_SIZE - 1, #missing)
		for j = i, stop do slice[#slice + 1] = missing[j] end
		batches[#batches + 1] = slice
		i = stop + 1
	end

	local idx = 0
	local dirty = false

	local function next_batch()
		idx = idx + 1
		if idx > #batches then
			if dirty then self:save_cache() end
			if cb then cb(art_map) end
			return
		end
		local ids_csv = table.concat(batches[idx], ",")
		local url = C.DISPLAY_CATALOG_URL
			.. "?bigIds=" .. util.url_encode(ids_csv)
			.. "&market=US&languages=en-us&MS-CV=DGU1mcuYo0WMMp+F.1"
		self.env.http({
			method = "GET",
			url = url,
			headers = { Accept = "application/json" },
		}, function(r)
			local j = type(r.json) == "table" and r.json or nil
			if r.ok and j and type(j.Products) == "table" then
				for _, prod in ipairs(j.Products) do
					if type(prod) == "table" and type(prod.ProductId) == "string" then
						local lp = type(prod.LocalizedProperties) == "table" and prod.LocalizedProperties[1] or nil
						local uri = lp and pick_best_image(lp.Images) or nil
						if uri then
							local fam = prod.ProductFamily
							local is_g = fam and tostring(fam):lower() == "games" or nil
							local title_name = lp and lp.ProductTitle or nil
							set_cache_entry(self, prod.ProductId, uri, { name = title_name, is_game = is_g })
							art_map[prod.ProductId] = uri
							dirty = true
						end
					end
				end
			elseif self.env.log then
				self.env.log("debug", "catalog: DisplayCatalog batch failed (%s)", tostring(r.err or r.code))
			end
			next_batch()
		end)
	end

	next_batch()
end

-- Authenticated TitleHub title image & classification lookup by numeric Title ID.
function C:resolve_title(title_id, cb)
	if title_id == nil or tostring(title_id) == "" then
		if cb then cb(nil, "missing title_id") end
		return
	end
	local tid_str = tostring(title_id)
	if not self.env.auth then
		local cached = self:get_cached_art(tid_str)
		if cached then
			local entry = self.cache[tid_str] or {}
			if cb then
				cb({
					title_id = tonumber(title_id) or title_id,
					name = entry.name or "",
					art = cached,
					is_game = entry.is_game ~= nil and entry.is_game or self:is_game({ title_id = title_id, name = entry.name }),
				})
			end
			return
		end
		if cb then cb(nil, "not signed in") end
		return
	end

	local function query(reauth)
		self.env.auth:creds(function(ok, creds, text)
			if not ok or type(creds) ~= "table" or not creds.xuid then
				if cb then cb(nil, text or "missing xuid") end
				return
			end
			local url = string.format(C.TITLEHUB_BATCH_URL, util.url_encode(tostring(creds.xuid)))
			local body = util.json_encode({ titleIds = { tid_str } })
			self.env.http({
				method = "POST",
				url = url,
				body = body,
				headers = {
					Authorization = creds.header,
					["x-xbl-contract-version"] = "2",
					["Content-Type"] = "application/json",
					Accept = "application/json",
					["Accept-Language"] = "en-US",
				},
			}, function(r)
				if r.code == 401 and not reauth then
					self.env.auth:invalidate()
					return query(true)
				end
				local j = type(r.json) == "table" and r.json or nil
				local t = r.ok and j and type(j.titles) == "table" and j.titles[1] or nil
				if type(t) ~= "table" then
					if cb then cb(nil, r.err or ("HTTP " .. tostring(r.code))) end
					return
				end
				local name = tostring(t.name or "")
				local art = normalize_url(t.displayImage) or pick_best_image(t.images) or ""
				local is_g = self:is_game({
					title_id = tid_str,
					name = name,
					content_type = t.type,
				})
				if art ~= "" then
					set_cache_entry(self, tid_str, art, { name = name, is_game = is_g })
					self:save_cache()
				end
				if cb then
					cb({
						title_id = tonumber(title_id) or title_id,
						name = name,
						art = art,
						is_game = is_g,
					})
				end
			end)
		end)
	end

	query(false)
end

return C
