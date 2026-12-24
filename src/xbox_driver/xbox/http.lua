-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0).
-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
-- Modified 2026 by amathur20: added 4-slot FIFO concurrency queue, pending_count(), re-entrancy
-- finish guard, PUT/DELETE/Custom HTTP methods, and conditional redirect opt-in without auth headers.
--
-- Control4 C4:url() HTTPS wrapper for Microsoft OAuth, Xbox Live, XCCS, and DisplayCatalog:
--   * 4-slot FIFO concurrency queue enforcing Director's simultaneous transfer limit;
--   * fail_on_error = false so HTTP 400 (authorization_pending) and 401 (XErr) bodies parse cleanly;
--   * ssl_verify_peer = true always;
--   * 3xx redirects refused unless follow_redirects == true AND no Authorization header is present;
--   * custom User-Agent required by xccs.xboxlive.com;
--   * strict secret safety: never logs headers, URLs, or payloads.

local H = {}

H.USER_AGENT = "Control4-Xbox-Driver/2.0"
H.MAX_BODY = 512 * 1024
H.MAX_CONCURRENT = 4
H.DEFAULT_TIMEOUT = 20
H.DEFAULT_CONNECT_TIMEOUT = 10

local active = 0
local queue = {}

local function header_value(headers, name)
	if type(headers) ~= "table" then return nil end
	local lower = name:lower()
	for k, v in pairs(headers) do
		if type(k) == "string" and k:lower() == lower then return v end
	end
	return nil
end

local function has_header(headers, name)
	return header_value(headers, name) ~= nil
end

function H.pending_count()
	return active + #queue
end

local drain

local function start_transfer(req, cb)
	active = active + 1
	local done_called = false

	local function finish(res)
		if done_called then return end
		done_called = true
		active = active - 1
		if active < 0 then active = 0 end
		drain()
		if cb then cb(res) end
	end

	local headers = {}
	if type(req.headers) == "table" then
		for k, v in pairs(req.headers) do headers[k] = v end
	end
	if not has_header(headers, "User-Agent") then
		headers["User-Agent"] = H.USER_AGENT
	end

	local allow_redirect = (req.follow_redirects == true) and (not has_header(headers, "Authorization"))
	local refused = nil
	local timeout = tonumber(req.timeout) or H.DEFAULT_TIMEOUT
	local connect_timeout = tonumber(req.connect_timeout) or H.DEFAULT_CONNECT_TIMEOUT

	local ok_init, t = pcall(function() return C4:url() end)
	if not ok_init or not t then
		return finish({ ok = false, err = "could not create C4:url transfer" })
	end

	t:SetOptions({
		fail_on_error = false,
		timeout = timeout,
		connect_timeout = connect_timeout,
		ssl_verify_peer = true,
	})

	t:OnHeaders(function(_, response)
		local code = type(response) == "table" and tonumber(response.code) or nil
		if code and code >= 300 and code <= 399 and not allow_redirect then
			refused = code
			return true
		end
		return false
	end)

	t:OnDone(function(_, responses, err_code, err_msg)
		local ok, res = pcall(function()
			if refused then
				return { ok = false, code = refused, err = "redirect refused (HTTP " .. tostring(refused) .. ")", headers = {} }
			end
			if err_code ~= 0 then
				return { ok = false, err = "transfer failed (" .. tostring(err_code) .. "): " .. tostring(err_msg), headers = {} }
			end
			local r = type(responses) == "table" and responses[#responses] or nil
			if type(r) ~= "table" or type(r.code) ~= "number" then
				return { ok = false, err = "no response", headers = {} }
			end
			local body = type(r.body) == "string" and r.body or ""
			local resp_headers = type(r.headers) == "table" and r.headers or {}
			if #body > H.MAX_BODY then
				return { ok = false, code = r.code, err = "response too large", headers = resp_headers }
			end
			local json
			if body ~= "" then
				local dok, v = pcall(C4.JsonDecode, C4, body)
				if dok then json = v end
			end
			return {
				ok = r.code >= 200 and r.code < 300,
				code = r.code,
				body = body,
				json = json,
				retry_after = tonumber(header_value(resp_headers, "Retry-After")),
				headers = resp_headers,
			}
		end)
		if not ok then
			res = { ok = false, err = "done handler: " .. tostring(res), headers = {} }
		end
		finish(res)
	end)

	local method = tostring(req.method or "GET"):upper()
	local started, err = pcall(function()
		if method == "POST" then
			t:Post(req.url, req.body or "", headers)
		elseif method == "PUT" then
			if type(t.Put) == "function" then
				t:Put(req.url, req.body or "", headers)
			else
				t:Custom(req.url, "PUT", req.body or "", headers)
			end
		elseif method == "DELETE" then
			if type(t.Delete) == "function" then
				t:Delete(req.url, headers)
			else
				t:Custom(req.url, "DELETE", req.body or "", headers)
			end
		elseif method == "GET" then
			t:Get(req.url, headers)
		else
			t:Custom(req.url, method, req.body or "", headers)
		end
	end)
	if not started then
		finish({ ok = false, err = "could not start: " .. tostring(err), headers = {} })
	end
end

drain = function()
	while active < H.MAX_CONCURRENT and #queue > 0 do
		local next_item = table.remove(queue, 1)
		start_transfer(next_item.req, next_item.cb)
	end
end

-- req = { method = "GET"|"POST"|"PUT"|"DELETE", url, headers?, body?, timeout?, follow_redirects? }
-- cb(res) where res = { ok, code, json, body, err, retry_after, headers }
function H.request(req, cb)
	if type(req) ~= "table" or type(req.url) ~= "string" or req.url == "" then
		if cb then cb({ ok = false, err = "invalid http request", headers = {} }) end
		return
	end
	if active >= H.MAX_CONCURRENT then
		queue[#queue + 1] = { req = req, cb = cb }
		return
	end
	start_transfer(req, cb)
end

return H
