-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0).
-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
-- Modified 2026 by amathur20: added trim(), to_bool(), full RFC 8259 json_encode() with EMPTY_ARRAY
-- sentinel and cycle detection, and pure-Lua 5.1 b64_encode()/b64_decode().
--
-- Pure-Lua helpers shared by all xbox modules (zero Director C4 calls, strict Lua 5.1).

local M = {}

local floor = math.floor
local char, byte, sub = string.char, string.byte, string.sub
local concat, sort = table.concat, table.sort

-- Sentinel table that serializes as "[]" in util.json_encode.
M.EMPTY_ARRAY = {}

-- Days from 1970-01-01 to y-m-d (proleptic Gregorian), Howard Hinnant's days_from_civil.
local function days_from_civil(y, m, d)
	if m <= 2 then y = y - 1 end
	local era = floor(y / 400)
	local yoe = y - era * 400
	local mp = (m + 9) % 12
	local doy = floor((153 * mp + 2) / 5) + d - 1
	local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

-- "2026-12-12T19:03:18.1796683Z" -> UTC epoch seconds, or nil.
function M.iso_to_epoch(s)
	if type(s) ~= "string" then return nil end
	local y, mo, d, h, mi, se = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
	if not y then return nil end
	return days_from_civil(tonumber(y), tonumber(mo), tonumber(d)) * 86400
		+ tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se)
end

-- Epoch seconds -> "YYYY-MM-DD" (UTC).
function M.date_of(t)
	local z = floor(t / 86400) + 719468
	local era = floor(z / 146097)
	local doe = z - era * 146097
	local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
	local mp = floor((5 * doy + 2) / 153)
	local d = doy - floor((153 * mp + 2) / 5) + 1
	local m = mp < 10 and mp + 3 or mp - 9
	if m <= 2 then y = y + 1 end
	return string.format("%04d-%02d-%02d", y, m, d)
end

function M.trim(s)
	if type(s) ~= "string" then return "" end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.to_bool(v)
	if v == true or v == 1 then return true end
	if type(v) == "string" then
		local l = v:lower()
		return l == "true" or l == "1" or l == "yes" or l == "on"
	end
	return false
end

-- JSON string literal (RFC 8259).
function M.json_str(s)
	s = tostring(s)
	s = s:gsub('[%c"\\]', function(c)
		if c == '"' then return '\\"' end
		if c == "\\" then return "\\\\" end
		if c == "\b" then return "\\b" end
		if c == "\f" then return "\\f" end
		if c == "\n" then return "\\n" end
		if c == "\r" then return "\\r" end
		if c == "\t" then return "\\t" end
		return string.format("\\u%04x", byte(c))
	end)
	return '"' .. s .. '"'
end

-- Clean-room JSON encoder that writes dense 1..N Lua tables as JSON arrays (unlike
-- Director's C4:JsonEncode, which encodes Lua arrays as objects).
local function is_array(t)
	if t == M.EMPTY_ARRAY then return true, 0 end
	local count, max_i = 0, 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k ~= floor(k) then return false, 0 end
		count = count + 1
		if k > max_i then max_i = k end
	end
	if count == 0 then return false, 0 end
	return count == max_i, max_i
end

local function encode_val(v, seen)
	local tv = type(v)
	if tv == "nil" then return "null" end
	if tv == "boolean" then return v and "true" or "false" end
	if tv == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		if v == floor(v) and v >= -9007199254740992 and v <= 9007199254740992 then
			return string.format("%.0f", v)
		end
		return tostring(v)
	end
	if tv == "string" then return M.json_str(v) end
	if tv == "table" then
		if v == M.EMPTY_ARRAY then return "[]" end
		if seen[v] then error("json_encode: cycle detected", 0) end
		seen[v] = true
		local arr, n = is_array(v)
		local out
		if arr then
			local parts = {}
			for i = 1, n do parts[i] = encode_val(v[i], seen) end
			out = "[" .. concat(parts, ",") .. "]"
		else
			local keys = {}
			for k in pairs(v) do
				if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = k end
			end
			sort(keys, function(a, b) return tostring(a) < tostring(b) end)
			local parts = {}
			for i = 1, #keys do
				local k = keys[i]
				parts[i] = M.json_str(tostring(k)) .. ":" .. encode_val(v[k], seen)
			end
			out = "{" .. concat(parts, ",") .. "}"
		end
		seen[v] = nil
		return out
	end
	return "null"
end

function M.json_encode(v)
	return encode_val(v, {})
end

function M.url_encode(s)
	return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", byte(c)) end))
end

-- application/x-www-form-urlencoded body from ordered { key, value } pairs.
function M.form(pairs_list)
	local out = {}
	for _, kv in ipairs(pairs_list) do
		out[#out + 1] = M.url_encode(kv[1]) .. "=" .. M.url_encode(kv[2])
	end
	return concat(out, "&")
end

-- Version 4 UUID using rand(n) returning integer in [0, n).
function M.uuid(rand)
	local hex = "0123456789abcdef"
	local s = ("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"):gsub("[xy]", function(c)
		local v = c == "x" and rand(16) or 8 + rand(4)
		return sub(hex, v + 1, v + 1)
	end)
	return s
end

-- Short, single-line snippet for status/error strings.
function M.snippet(body, max)
	if type(body) ~= "string" then return "" end
	body = body:gsub("%s+", " ")
	max = max or 120
	if #body > max then body = sub(body, 1, max) .. "..." end
	return body
end

-- Pure-Lua Base64 encode/decode (Lua 5.1 arithmetic, no bit library required).
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_INV = {}
for i = 1, #B64 do B64_INV[byte(B64, i)] = i - 1 end

function M.b64_encode(data)
	if type(data) ~= "string" or #data == 0 then return "" end
	local out, len = {}, #data
	local i = 1
	while i <= len do
		local a = byte(data, i)
		local b = byte(data, i + 1)
		local c = byte(data, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local c1 = floor(n / 262144) % 64
		local c2 = floor(n / 4096) % 64
		local c3 = floor(n / 64) % 64
		local c4 = n % 64
		out[#out + 1] = sub(B64, c1 + 1, c1 + 1)
			.. sub(B64, c2 + 1, c2 + 1)
			.. (b and sub(B64, c3 + 1, c3 + 1) or "=")
			.. (c and sub(B64, c4 + 1, c4 + 1) or "=")
		i = i + 3
	end
	return concat(out)
end

function M.b64_decode(str)
	if type(str) ~= "string" then return nil end
	str = str:gsub("%s+", "")
	if #str == 0 then return "" end
	if #str % 4 ~= 0 then return nil end
	local out = {}
	local i = 1
	while i <= #str do
		local a, b, c, d = byte(str, i, i + 3)
		local v1, v2 = B64_INV[a], B64_INV[b]
		if not v1 or not v2 then return nil end
		local pad_c = (c == 61)
		local pad_d = (d == 61)
		local v3 = pad_c and 0 or B64_INV[c]
		local v4 = pad_d and 0 or B64_INV[d]
		if not v3 or not v4 then return nil end
		local n = v1 * 262144 + v2 * 4096 + v3 * 64 + v4
		local b1 = floor(n / 65536) % 256
		local b2 = floor(n / 256) % 256
		local b3 = n % 256
		if pad_c then
			out[#out + 1] = char(b1)
		elseif pad_d then
			out[#out + 1] = char(b1, b2)
		else
			out[#out + 1] = char(b1, b2, b3)
		end
		i = i + 4
	end
	return concat(out)
end

return M
