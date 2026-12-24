-- Copyright 2026 amathur20.
-- Licensed under the Apache License, Version 2.0.
--
-- Two-step Xbox Live Achievement polling & unlock notification queue:
--   * Step 1: Lightweight TitleHub title history check (1 min while a game is active, 15 min idle)
--   * Step 2: Fetch unlocked achievements from achievements.xboxlive.com only when a title's
--     currentAchievements count increases above baseline
--   * Suppresses historic achievements earned before sign-in or older than 1 hour (3600 s)
--   * Queues multiple simultaneous unlocks to fire 2 seconds apart so Control4 announcements
--     read distinct LAST_ACHIEVEMENT* variables.

local util = require("xbox.util")

local A = {}
A.__index = A

A.GAMING_POLL_SEC = 60
A.IDLE_POLL_SEC = 900
A.FIRE_GAP_SEC = 2
A.MAX_AGE_SEC = 3600
A.MAX_SEEN = 200
A.STORE_KEY = "achievements_state"

A.TITLEHUB_URL = "https://titlehub.xboxlive.com/users/xuid(%s)/titles/titlehistory/decoration/achievement,image?maxItems=5"
A.ACHIEVEMENTS_URL = "https://achievements.xboxlive.com/users/xuid(%s)/achievements?titleId=%s&unlockedOnly=true&maxItems=15"

local function parse_json_string(s, pos)
	-- pos points to opening '"'
	local out = {}
	local i = pos + 1
	local n = #s
	while i <= n do
		local ch = s:sub(i, i)
		if ch == '"' then
			return table.concat(out), i + 1
		elseif ch == "\\" and i < n then
			local nxt = s:sub(i + 1, i + 1)
			if nxt == "n" then out[#out + 1] = "\n"
			elseif nxt == "r" then out[#out + 1] = "\r"
			elseif nxt == "t" then out[#out + 1] = "\t"
			elseif nxt == '"' or nxt == "\\" or nxt == "/" then out[#out + 1] = nxt
			elseif nxt == "u" and i + 5 <= n then
				local code = tonumber(s:sub(i + 2, i + 5), 16)
				out[#out + 1] = (code and code >= 32 and code < 127) and string.char(code) or ""
				i = i + 4
			else
				out[#out + 1] = nxt
			end
			i = i + 2
		else
			out[#out + 1] = ch
			i = i + 1
		end
	end
	return nil, pos
end

local function decode_persisted_json(self, raw)
	if type(raw) ~= "string" or raw == "" then return nil end
	if self.env.json_decode then
		local ok, val = pcall(self.env.json_decode, raw)
		if ok and type(val) == "table" then return val end
	end
	-- Pure-Lua fallback for the flat JSON object produced by util.json_encode(self.last).
	local out = {}
	local any = false
	local i, n = 1, #raw
	while i <= n do
		local q = raw:find('"', i, true)
		if not q then break end
		local key, after_k = parse_json_string(raw, q)
		if not key then break end
		local colon = raw:match("^%s*:%s*()", after_k)
		if colon then
			local c = raw:sub(colon, colon)
			if c == '"' then
				local val, after_v = parse_json_string(raw, colon)
				if val ~= nil then
					out[key] = val
					any = true
					i = after_v
				else
					break
				end
			else
				local num_str, after_v = raw:match("^(%-?%d+%.?%d*)()", colon)
				if num_str then
					out[key] = tonumber(num_str)
					any = true
					i = after_v
				else
					i = colon + 1
				end
			end
		else
			i = after_k
		end
	end
	return any and out or nil
end

local function load_persisted(self)
	if not (self.env.store and self.env.store.get) then return end
	local raw = self.env.store.get(A.STORE_KEY)
	local dec = decode_persisted_json(self, raw)
	if type(dec) == "table" and dec.name and dec.name ~= "" then
		self.last = {
			name = tostring(dec.name or ""),
			game = tostring(dec.game or ""),
			description = tostring(dec.description or ""),
			gamerscore = tonumber(dec.gamerscore) or 0,
			rarity = tostring(dec.rarity or ""),
			icon_url = tostring(dec.icon_url or ""),
			time_unlocked = tostring(dec.time_unlocked or ""),
		}
	end
end

function A.new(env)
	local self = setmetatable({ env = env }, A)
	self.running = false
	self.is_gaming = false
	self.signed_in_at = nil
	self.counts = {}
	self.baselined = false
	self.seen = {}
	self.queue = {}
	self.firing = false
	self.last = nil
	self.poll_timer = nil
	self.fire_timer = nil
	self.in_flight = false
	load_persisted(self)
	return self
end

function A:load()
	load_persisted(self)
	return self.last
end

local function prune_seen(self)
	local list = {}
	for k, ts in pairs(self.seen) do
		list[#list + 1] = { k = k, ts = tonumber(ts) or 0 }
	end
	if #list <= A.MAX_SEEN then return end
	table.sort(list, function(a, b) return a.ts > b.ts end)
	for i = A.MAX_SEEN + 1, #list do
		self.seen[list[i].k] = nil
	end
end

local function persist_last(self)
	if not (self.env.store and self.env.store.set) then return end
	if not self.last then return end
	self.env.store.set(A.STORE_KEY, util.json_encode(self.last))
end

local function schedule_poll(self)
	if self.poll_timer then self.poll_timer() self.poll_timer = nil end
	if not self.running then return end
	local interval = self.is_gaming and A.GAMING_POLL_SEC or A.IDLE_POLL_SEC
	self.poll_timer = self.env.after(interval, function()
		self.poll_timer = nil
		if not self.running then return end
		self:poll_now()
		schedule_poll(self)
	end)
end

local function drain_queue(self)
	if #self.queue == 0 then
		self.firing = false
		return
	end
	self.firing = true
	local ach = table.remove(self.queue, 1)
	self.last = ach
	persist_last(self)
	if self.env.on_achievement then
		self.env.on_achievement(ach)
	end
	if #self.queue > 0 then
		self.fire_timer = self.env.after(A.FIRE_GAP_SEC, function()
			self.fire_timer = nil
			drain_queue(self)
		end)
	else
		self.firing = false
	end
end

local function enqueue_achievements(self, list)
	if #list == 0 then return end
	table.sort(list, function(a, b) return (a._epoch or 0) < (b._epoch or 0) end)
	for _, item in ipairs(list) do
		item._epoch = nil
		self.queue[#self.queue + 1] = item
	end
	if not self.firing then
		drain_queue(self)
	end
end

local function extract_gamerscore(a)
	if type(a.rewards) == "table" then
		for _, r in ipairs(a.rewards) do
			if type(r) == "table" and tostring(r.type or ""):lower() == "gamerscore" then
				return tonumber(r.value) or 0
			end
		end
	end
	return tonumber(a.gamerscore) or 0
end

local function extract_icon_url(a)
	if type(a.mediaAssets) == "table" then
		for _, m in ipairs(a.mediaAssets) do
			if type(m) == "table" and tostring(m.type or ""):lower() == "icon" and type(m.url) == "string" then
				return m.url
			end
		end
	end
	return ""
end

local function extract_rarity(a)
	if type(a.rarity) == "table" then
		local pct = tonumber(a.rarity.currentPercentage)
		if pct then return string.format("%.1f%%", pct) end
		if type(a.rarity.currentCategory) == "string" then return a.rarity.currentCategory end
	end
	return ""
end

local function fetch_title_achievements(self, header, xuid, title_id, title_name, done_cb)
	local url = string.format(A.ACHIEVEMENTS_URL, util.url_encode(tostring(xuid)), util.url_encode(tostring(title_id)))
	self.env.http({
		method = "GET",
		url = url,
		headers = {
			Authorization = header,
			["x-xbl-contract-version"] = "2",
			Accept = "application/json",
			["Accept-Language"] = "en-US",
		},
	}, function(r)
		local j = type(r.json) == "table" and r.json or nil
		if r.ok and j and type(j.achievements) == "table" then
			local now = self.env.now()
			local fresh = {}
			for _, a in ipairs(j.achievements) do
				if type(a) == "table" then
					local achieved = (a.progressState == "Achieved") or (a.unlocked == true)
					local time_str = (type(a.progression) == "table" and a.progression.timeUnlocked) or a.timeUnlocked
					local epoch = util.iso_to_epoch(time_str)
					local key = tostring(title_id) .. ":" .. tostring(a.id or a.name or "")
					if achieved and epoch and not self.seen[key] then
						local after_signin = (not self.signed_in_at) or (epoch >= self.signed_in_at)
						local recent_enough = (now - epoch) <= A.MAX_AGE_SEC
						if after_signin and recent_enough then
							self.seen[key] = epoch
							local assoc = type(a.titleAssociations) == "table" and a.titleAssociations[1] or nil
							local game_name = (type(assoc) == "table" and assoc.name) or title_name or ""
							fresh[#fresh + 1] = {
								name = tostring(a.name or ""),
								game = tostring(game_name),
								description = tostring(a.description or a.lockedDescription or ""),
								gamerscore = extract_gamerscore(a),
								rarity = extract_rarity(a),
								icon_url = extract_icon_url(a),
								time_unlocked = tostring(time_str),
								_epoch = epoch,
							}
						else
							-- Mark stale/pre-signin achievements as seen so they are never reconsidered.
							self.seen[key] = epoch
						end
					end
				end
			end
			prune_seen(self)
			enqueue_achievements(self, fresh)
		elseif self.env.log then
			self.env.log("debug", "achievements: title %s query failed (%s)",
				tostring(title_id), tostring(r.err or r.code))
		end
		done_cb()
	end)
end

function A:start(signed_in_at)
	self:stop()
	self.signed_in_at = tonumber(signed_in_at) or self.signed_in_at or self.env.now()
	self.running = true
	self:poll_now()
	schedule_poll(self)
end

function A:stop()
	self.running = false
	if self.poll_timer then self.poll_timer() self.poll_timer = nil end
	if self.fire_timer then self.fire_timer() self.fire_timer = nil end
	self.firing = false
end

function A:clear()
	self:stop()
	self.counts = {}
	self.seen = {}
	self.queue = {}
	self.last = nil
	self.baselined = false
	self.signed_in_at = nil
	self.in_flight = false
	if self.env.store then
		if type(self.env.store.del) == "function" then
			self.env.store.del(A.STORE_KEY)
		elseif type(self.env.store.set) == "function" then
			self.env.store.set(A.STORE_KEY, nil)
		end
	end
end

function A:set_gaming(is_gaming)
	local gaming = (is_gaming == true)
	if gaming == self.is_gaming then return end
	self.is_gaming = gaming
	if self.running then
		schedule_poll(self)
	end
end

function A:poll_now()
	if self.in_flight then return end
	if not self.env.auth then return end
	if type(self.env.auth.signed_in) == "function" and not self.env.auth:signed_in() then return end

	self.in_flight = true
	local function query_titlehub(reauth)
		self.env.auth:creds(function(ok, creds)
			if not ok or type(creds) ~= "table" or not creds.xuid then
				self.in_flight = false
				return
			end
			local url = string.format(A.TITLEHUB_URL, util.url_encode(tostring(creds.xuid)))
			self.env.http({
				method = "GET",
				url = url,
				headers = {
					Authorization = creds.header,
					["x-xbl-contract-version"] = "2",
					Accept = "application/json",
					["Accept-Language"] = "en-US",
				},
			}, function(r)
				if r.code == 401 and not reauth then
					self.env.auth:invalidate()
					return query_titlehub(true)
				end
				local j = type(r.json) == "table" and r.json or nil
				if not (r.ok and j and type(j.titles) == "table") then
					self.in_flight = false
					return
				end

				if not self.baselined then
					for _, t in ipairs(j.titles) do
						if type(t) == "table" and t.titleId then
							local ach_obj = type(t.achievement) == "table" and t.achievement or {}
							self.counts[tostring(t.titleId)] = tonumber(ach_obj.currentAchievements) or 0
						end
					end
					self.baselined = true
					self.in_flight = false
					return
				end

				local changed = {}
				for _, t in ipairs(j.titles) do
					if type(t) == "table" and t.titleId then
						local tid = tostring(t.titleId)
						local ach_obj = type(t.achievement) == "table" and t.achievement or {}
						local cur = tonumber(ach_obj.currentAchievements) or 0
						local prev = self.counts[tid] or 0
						if cur > prev then
							changed[#changed + 1] = { tid = tid, name = tostring(t.name or "") }
						end
						self.counts[tid] = cur
					end
				end

				if #changed == 0 then
					self.in_flight = false
					return
				end

				local idx = 0
				local function next_title()
					idx = idx + 1
					if idx > #changed then
						self.in_flight = false
						return
					end
					local item = changed[idx]
					fetch_title_achievements(self, creds.header, creds.xuid, item.tid, item.name, next_title)
				end
				next_title()
			end)
		end)
	end

	query_titlehub(false)
end

function A:get_last()
	return self.last
end

return A
