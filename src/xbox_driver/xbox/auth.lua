-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0).
-- Copyright 2026 amathur20. Licensed under the Apache License, Version 2.0.
-- Modified 2026 by amathur20: added zero-config public Xbox Entra ID v2 default client
-- (1f907974-e22b-4810-a9de-d9647380c97e), dual-mode Entra v2 / Live Connect override, QR sign-in
-- metadata, XUID/gamertag extraction, structured creds(), and sign-in lifecycle callbacks.
--
-- Dual-mode Microsoft OAuth 2.0 Device Code + Xbox Live User Token + XSTS authentication:
--   1. Default (OAuth Client ID Override blank): Official Microsoft Xbox public Entra ID v2 client
--      (1f907974-e22b-4810-a9de-d9647380c97e) via consumers/oauth2/v2.0/devicecode + /token,
--      scope = "XboxLive.signin offline_access", RpsTicket = "d=" .. token (with bare/t= fallback).
--      (Legacy Live Connect 0000000048093EE3 + MBI_SSL is rejected by unsigned user.auth with
--      HTTP 403 X-Err: 00000005 and fails Entra v2 with AADSTS70002.)
--   2. Override (custom Azure App Registration UUID or 16-hex Live Connect ID):
--      * UUID -> Entra ID v2 (consumers/oauth2/v2.0/devicecode + /token, XboxLive.signin offline_access).
--      * 16-hex legacy ID -> Live Connect (login.live.com/oauth20_connect.srf + oauth20_token.srf,
--        scope = "service::user.auth.xboxlive.com::MBI_SSL").
--
-- Token chain:
--   refresh token -> MSA access token (~1 h) -> Xbox user token -> XSTS (http://xboxlive.com)
--   -> "XBL3.0 x=<uhs>;<xsts>" + xuid + gamertag.
--
-- Strict rules:
--   * Zero direct C4 calls (injected env only);
--   * Rotated refresh token is persisted before the new access token is used;
--   * invalid_grant: one retry after INVALID_GRANT_RETRY seconds, stored token kept, then "needed";
--   * XSTS 401/403 is never retried (maps XErr to human-readable text); user.auth tries ticket format
--     candidates on 400/401/403 unless a known account-level XErr is returned;
--   * Single in-flight token chain; concurrent header()/creds() callers wait on it;
--   * NEVER logs tokens, refresh tokens, device codes, RpsTicket, or XBL3.0 headers.

local util = require("xbox.util")

local A = {}
A.__index = A

A.DEFAULT_PUBLIC_CLIENT_ID = "1f907974-e22b-4810-a9de-d9647380c97e"

-- Live Connect endpoints (default public Xbox client)
A.LIVE_DEVICE_URL = "https://login.live.com/oauth20_connect.srf"
A.LIVE_TOKEN_URL = "https://login.live.com/oauth20_token.srf"
A.LIVE_SCOPE = "service::user.auth.xboxlive.com::MBI_SSL"

-- Entra ID v2 endpoints (custom Azure App Registration override)
A.LOGIN = "https://login.microsoftonline.com/consumers/oauth2/v2.0/"
A.ENTRA_DEVICE_URL = A.LOGIN .. "devicecode"
A.ENTRA_TOKEN_URL = A.LOGIN .. "token"
A.SCOPE = "XboxLive.signin offline_access"

A.DEFAULT_VERIFY_URI = "https://www.microsoft.com/link"
A.USER_AUTH = "https://user.auth.xboxlive.com/user/authenticate"
A.XSTS = "https://xsts.auth.xboxlive.com/xsts/authorize"

A.MARGIN = 300               -- rebuild user token or XSTS this many seconds before NotAfter
A.ACCESS_MARGIN = 60         -- rebuild access token this many seconds before expiry
A.INVALID_GRANT_RETRY = 60   -- seconds before the single retry of invalid_grant
A.KEEPALIVE = 7 * 86400      -- weekly refresh-grant keep-alive
A.RT_LIFETIME = 90 * 86400   -- Microsoft refresh-token rolling window

A.XERR = {
	["2148916238"] = "child account: the console owner must be an adult or in a Family",
	["2148916233"] = "this Microsoft account has no Xbox profile",
	["2148916227"] = "account banned from Xbox Live",
	["2148916235"] = "Xbox Live is not available in this country",
	["2148916236"] = "adult verification needed",
	["2148916237"] = "adult verification needed",
}

local function trim_str(s)
	if type(s) ~= "string" then return "" end
	if util.trim then return util.trim(s) end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_legacy_live_id(id)
	return type(id) == "string" and #id == 16 and id:match("^%x+$") ~= nil
end

local function mode_endpoints(mode)
	if mode == "live" then
		return A.LIVE_DEVICE_URL, A.LIVE_TOKEN_URL, A.LIVE_SCOPE, ""
	end
	return A.ENTRA_DEVICE_URL, A.ENTRA_TOKEN_URL, A.SCOPE, "d="
end

local function header_ci(headers, name)
	if type(headers) ~= "table" then return nil end
	local want = name:lower()
	for k, v in pairs(headers) do
		if type(k) == "string" and k:lower() == want then return v end
	end
	return nil
end

local function scrub_diag(s, max_len)
	if type(s) ~= "string" or s == "" then return "" end
	local cleaned = s:gsub("[%c]+", " ")
	-- Redact any long opaque token-like runs (JWTs, base64 tickets, hex secrets >= 32 chars)
	cleaned = cleaned:gsub("[%w%-%._~+/=]+", function(tok)
		if #tok >= 32 then return "[redacted]" end
		return tok
	end)
	cleaned = trim_str(cleaned)
	local cap = max_len or 120
	if #cleaned > cap then cleaned = cleaned:sub(1, cap) .. "..." end
	return cleaned
end

local function extract_xbl_diag(r, j)
	local xerr = ""
	if type(j) == "table" and j.XErr ~= nil and tostring(j.XErr) ~= "" then
		xerr = tostring(j.XErr)
	else
		local hdr = header_ci(r and r.headers, "X-Err")
		if hdr ~= nil and tostring(hdr) ~= "" then
			xerr = trim_str(tostring(hdr))
		end
	end
	local detail = ""
	if type(j) == "table" then
		local m = j.Message or j.error_description or j.error
		if type(m) == "string" and m ~= "" then
			detail = scrub_diag(m, 120)
		end
	end
	if detail == "" and type(r) == "table" and type(r.body) == "string" and r.body ~= "" then
		detail = scrub_diag(r.body, 120)
	end
	return xerr, detail
end

local function format_ticket(token, prefix)
	if type(token) ~= "string" then return "" end
	local raw = token
	if raw:sub(1, 2) == "d=" or raw:sub(1, 2) == "t=" then
		raw = raw:sub(3)
	end
	if prefix == "" then return raw end
	return prefix .. raw
end

local function ticket_candidates(self, mode)
	local base
	if mode == "live" then
		base = {
			{ prefix = "", contract = "1", label = "bare/v1" },
			{ prefix = "d=", contract = "1", label = "d=/v1" },
			{ prefix = "t=", contract = "1", label = "t=/v1" },
			{ prefix = "t=", contract = "0", label = "t=/v0" },
		}
	else
		base = {
			{ prefix = "d=", contract = "1", label = "d=/v1" },
			{ prefix = "", contract = "1", label = "bare/v1" },
			{ prefix = "t=", contract = "1", label = "t=/v1" },
		}
	end
	local pref = self.rps_pref and self.rps_pref[mode]
	if not pref then return base end
	local out = { pref }
	for _, c in ipairs(base) do
		if c.label ~= pref.label then out[#out + 1] = c end
	end
	return out
end

function A.new(env, client_id_override)
	local self = setmetatable({ env = env }, A)
	self.status = "none" -- none | code | ok | retry | needed
	self.reason = nil
	self.waiters = {}
	self.busy = false
	self.grant_failures = 0
	self.calls = 0
	self.xuid = nil
	self.gamertag = nil
	self.client_mode = nil
	self.signed_in_at = nil
	self.rps_pref = {}
	self:set_client_override(client_id_override)
	return self
end

function A:effective_client()
	if not self.client_override or self.client_override == "" then
		return A.DEFAULT_PUBLIC_CLIENT_ID, "entra"
	end
	if is_legacy_live_id(self.client_override) then
		return self.client_override, "live"
	end
	return self.client_override, "entra"
end

function A:set_client_override(id)
	local trimmed = trim_str(id)
	local new_override = (trimmed ~= "" and trimmed) or nil
	local changed = (new_override ~= self.client_override)
	self.client_override = new_override
	local cid, mode = self:effective_client()
	self.client_id = cid
	if changed then
		self.access, self.user, self.xsts = nil, nil, nil
		self.rps_pref = {}
		if not self.rt then self.client_mode = mode end
	end
end

-- Backwards-compatible alias for starter callers/tests.
function A:set_client(id)
	self:set_client_override(id)
end

-- Restore persisted sign-in state from encrypted store.
function A:load()
	local s = self.env.store
	self.rt = s.get("rt")
	self.gamertag = s.get("gamertag")
	self.xuid = s.get("xuid")
	self.rt_at = tonumber(s.get("rt_at"))
	self.keepalive_due = tonumber(s.get("keepalive_due"))
	self.signed_in_at = tonumber(s.get("signed_in_at")) or self.rt_at
	local eff_cid, eff_mode = self:effective_client()
	local stored_mode = s.get("client_mode")
	local stored_cid = s.get("client_id")
	-- Invalidate persisted refresh token if it came from a different client ID or incompatible auth mode
	-- (e.g., migrating off legacy Live Connect 0000000048093EE3 to Entra ID v2).
	local stale = false
	if self.rt then
		if stored_cid and stored_cid ~= "" and stored_cid ~= eff_cid then
			stale = true
		elseif (stored_mode == "live" or stored_mode == "entra") and stored_mode ~= eff_mode then
			stale = true
		end
	end
	if stale then
		for _, k in ipairs({ "rt", "rt_at", "keepalive_due", "client_mode", "client_id" }) do
			s.del(k)
		end
		self.rt, self.rt_at, self.keepalive_due = nil, nil, nil
		self.access, self.user, self.xsts = nil, nil, nil
		self.rps_pref = {}
		self.client_mode = eff_mode
		self.rt_client_id = nil
		self.status = "none"
		self.env.log("info", "cleared stale saved sign-in from previous client/mode (%s -> %s)",
			tostring(stored_mode or "unknown"), eff_mode)
		self.env.changed()
		return
	end
	if stored_mode == "live" or stored_mode == "entra" then
		self.client_mode = stored_mode
	else
		self.client_mode = eff_mode
	end
	self.rt_client_id = (stored_cid and stored_cid ~= "" and stored_cid) or eff_cid
	self.status = self.rt and "ok" or "none"
	self.env.changed()
end

local function persist(self)
	local s = self.env.store
	s.set("rt", self.rt)
	s.set("rt_at", tostring(self.rt_at))
	s.set("keepalive_due", tostring(self.keepalive_due))
	if self.client_mode then s.set("client_mode", self.client_mode) end
	if self.rt_client_id then s.set("client_id", self.rt_client_id) end
	if self.signed_in_at then s.set("signed_in_at", tostring(self.signed_in_at)) end
end

function A:signed_in()
	return self.status == "ok" or self.status == "retry"
end

function A:get_xuid()
	return self.xuid
end

function A:get_gamertag()
	return self.gamertag
end

function A:view()
	local _, eff_mode = self:effective_client()
	local v = {
		reason = self.reason or "",
		gamertag = self.gamertag,
		xuid = self.xuid,
		mode = self.client_mode or eff_mode,
		raw_status = self.status,
		expires_at = 0,
	}
	if self.status == "none" then
		v.status = "Not signed in"
	elseif self.status == "code" then
		v.status = "Waiting for code: enter it at the Sign-in URL, then approve access"
	elseif self.status == "ok" then
		v.status = "Signed in as " .. (self.gamertag or "?")
	elseif self.status == "retry" then
		v.status = "Sign-in refused once, retrying"
	else
		v.status = "Sign-in needed (" .. tostring(self.reason or "unknown error") .. ")"
	end
	if self.status == "code" and self.device then
		v.code = self.device.user_code
		v.url = self.device.uri
		v.qr_url = self.device.qr_url
		v.expires_at = self.device.expires or 0
	end
	if self.rt and self.rt_at then
		v.expires = util.date_of(self.rt_at + A.RT_LIFETIME)
	end
	return v
end

local function header_of(self)
	local uhs = (self.xsts and self.xsts.uhs) or (self.user and self.user.uhs) or ""
	return "XBL3.0 x=" .. uhs .. ";" .. self.xsts.token
end

local function creds_of(self)
	local uhs = (self.xsts and self.xsts.uhs) or (self.user and self.user.uhs) or ""
	return {
		header = "XBL3.0 x=" .. uhs .. ";" .. self.xsts.token,
		uhs = uhs,
		xsts = self.xsts.token,
		xuid = self.xuid,
		gamertag = self.gamertag,
	}
end

local function finish(self, ok, kind, text)
	local w = self.waiters
	self.waiters = {}
	for _, entry in ipairs(w) do
		if ok then
			if entry.mode == "creds" then
				entry.cb(true, creds_of(self))
			else
				entry.cb(true, header_of(self))
			end
		else
			entry.cb(false, kind, text)
		end
	end
end

local function set_status(self, status, reason)
	local prev = self.status
	self.status, self.reason = status, reason
	self.env.changed()
	if status == "needed" and prev ~= "needed" and self.env.on_signin_problem then
		self.env.on_signin_problem(reason or "sign-in needed")
	end
end

local function needed(self, reason)
	self.busy = false
	self.access, self.user, self.xsts = nil, nil, nil
	set_status(self, "needed", reason)
	self.env.log("warn", "sign-in needed: %s", tostring(reason))
	finish(self, false, "signin", "sign-in needed (" .. tostring(reason) .. ")")
end

local advance

local function active_client(self)
	return self:effective_client()
end

local function refresh_grant(self)
	self.calls = self.calls + 1
	local cid, mode = active_client(self)
	local _, token_url, scope = mode_endpoints(mode)
	local body = util.form({
		{ "client_id", cid },
		{ "grant_type", "refresh_token" },
		{ "refresh_token", self.rt },
		{ "scope", scope },
	})
	self.env.http({
		method = "POST",
		url = token_url,
		body = body,
		headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
	}, function(r)
		local j = type(r.json) == "table" and r.json or {}
		if r.ok and j.access_token then
			local now = self.env.now()
			if j.refresh_token and j.refresh_token ~= self.rt then
				self.rt = j.refresh_token
			end
			self.rt_at = now
			self.keepalive_due = now + A.KEEPALIVE
			self.client_mode = mode
			self.rt_client_id = cid
			persist(self) -- store rotated refresh token before using new access token
			self.access = {
				token = j.access_token,
				exp = now + (tonumber(j.expires_in) or 3600),
				mode = mode,
			}
			self.grant_failures = 0
			if self.status == "retry" then set_status(self, "ok") end
			self.busy = false
			advance(self)
		elseif r.code and r.code >= 400 and r.code < 500 and r.code ~= 429 then
			local err = tostring(j.error or ("HTTP " .. tostring(r.code)))
			if err == "invalid_grant" then
				self.grant_failures = self.grant_failures + 1
				if self.grant_failures >= 2 then
					return needed(self, "refresh token refused twice: invalid_grant")
				end
				self.busy = false
				set_status(self, "retry")
				self.env.log("warn", "refresh token refused (invalid_grant): one retry in %d s", A.INVALID_GRANT_RETRY)
				finish(self, false, "retry", "sign-in refused once, retrying")
				self.env.after(A.INVALID_GRANT_RETRY, function()
					if self.status == "retry" and not self.busy then
						self.busy = true
						refresh_grant(self)
					end
				end)
			else
				needed(self, err .. ": " .. util.snippet(j.error_description, 80))
			end
		else
			self.busy = false
			finish(self, false, "net", "token endpoint unreachable: " .. tostring(r.err or ("HTTP " .. tostring(r.code))))
		end
	end)
end

local function xsts_call(self)
	local payload = util.json_encode({
		RelyingParty = "http://xboxlive.com",
		TokenType = "JWT",
		Properties = {
			UserTokens = { self.user.token },
			SandboxId = "RETAIL",
		},
	})
	self.env.http({
		method = "POST",
		url = A.XSTS,
		body = payload,
		headers = {
			["x-xbl-contract-version"] = "1",
			["Content-Type"] = "application/json",
			Accept = "application/json",
		},
	}, function(r)
		local j = type(r.json) == "table" and r.json or {}
		local na = util.iso_to_epoch(j.NotAfter)
		if r.ok and j.Token and na then
			local xui = type(j.DisplayClaims) == "table" and type(j.DisplayClaims.xui) == "table" and j.DisplayClaims.xui[1]
			local uhs = (type(xui) == "table" and xui.uhs) or self.user.uhs
			local gtg = type(xui) == "table" and xui.gtg or nil
			local xid = type(xui) == "table" and xui.xid or nil
			self.xsts = { token = j.Token, uhs = uhs, na = na }
			local changed = false
			if gtg and gtg ~= self.gamertag then
				self.gamertag = tostring(gtg)
				self.env.store.set("gamertag", self.gamertag)
				changed = true
			end
			if xid and tostring(xid) ~= self.xuid then
				self.xuid = tostring(xid)
				self.env.store.set("xuid", self.xuid)
				changed = true
			end
			if changed then self.env.changed() end
			self.busy = false
			advance(self)
		elseif r.code == 401 or r.code == 403 then
			local x, detail = extract_xbl_diag(r, j)
			self.env.log("warn", "xsts refused (HTTP %s, xerr=%s, detail=%s)",
				tostring(r.code), x ~= "" and x or "none", detail ~= "" and detail or "empty")
			needed(self, A.XERR[x] or ("Xbox Live refused the account" .. (x ~= "" and (", XErr " .. x) or "")))
		else
			self.busy = false
			finish(self, false, "net", "xsts unreachable: " .. tostring(r.err or ("HTTP " .. tostring(r.code))))
		end
	end)
end

local function user_call(self)
	local mode = (self.access and self.access.mode) or self.client_mode or select(2, self:effective_client())
	local candidates = ticket_candidates(self, mode)
	local access_token = self.access and self.access.token
	if not access_token then
		self.busy = false
		return finish(self, false, "signin", "missing access token")
	end

	local tried = {}

	local function attempt(idx)
		local cand = candidates[idx]
		local payload = util.json_encode({
			RelyingParty = "http://auth.xboxlive.com",
			TokenType = "JWT",
			Properties = {
				AuthMethod = "RPS",
				SiteName = "user.auth.xboxlive.com",
				RpsTicket = format_ticket(access_token, cand.prefix),
			},
		})
		self.env.http({
			method = "POST",
			url = A.USER_AUTH,
			body = payload,
			headers = {
				["x-xbl-contract-version"] = cand.contract,
				["Content-Type"] = "application/json",
				Accept = "application/json",
			},
		}, function(r)
			if not self.access or self.access.token ~= access_token then return end
			local j = type(r.json) == "table" and r.json or {}
			local na = util.iso_to_epoch(j.NotAfter)
			local xui = type(j.DisplayClaims) == "table" and type(j.DisplayClaims.xui) == "table" and j.DisplayClaims.xui[1]
			local uhs = type(xui) == "table" and xui.uhs or nil
			if r.ok and j.Token and na and uhs then
				if self.rps_pref then self.rps_pref[mode] = cand end
				self.env.log("debug", "user.auth ok (%s mode, %s)", tostring(mode), cand.label)
				self.user = { token = j.Token, uhs = uhs, na = na }
				self.busy = false
				advance(self)
			elseif r.code == 400 or r.code == 401 or r.code == 403 then
				local x, detail = extract_xbl_diag(r, j)
				tried[#tried + 1] = cand.label .. ":HTTP" .. tostring(r.code) .. (x ~= "" and ("/" .. x) or "")
				local known = x ~= "" and A.XERR[x] or nil
				if known then
					self.env.log("warn", "user.auth refused (HTTP %s, format=%s, xerr=%s, detail=%s)",
						tostring(r.code), cand.label, x, detail ~= "" and detail or "empty")
					return needed(self, known)
				end
				if idx < #candidates then
					self.env.log("debug", "user.auth HTTP %s with %s (xerr=%s, detail=%s); trying %s",
						tostring(r.code), cand.label, x ~= "" and x or "none",
						detail ~= "" and detail or "empty", candidates[idx + 1].label)
					return attempt(idx + 1)
				end
				self.env.log("warn", "user.auth refused after %d formats (%s; detail=%s)",
					#candidates, table.concat(tried, ", "), detail ~= "" and detail or "empty")
				if r.code == 403 and x == "00000005" then
					-- Persistent 403/00000005 means this OAuth client/token cannot mint an unsigned XAU token;
					-- drop persisted rt so restarts do not loop on the rejected token.
					local s = self.env.store
					for _, k in ipairs({ "rt", "rt_at", "keepalive_due", "client_mode", "client_id" }) do
						s.del(k)
					end
					self.rt, self.rt_at, self.keepalive_due, self.rt_client_id = nil, nil, nil, nil
				end
				local msg = "Xbox Live refused the Microsoft sign-in (HTTP " .. tostring(r.code)
				if x ~= "" then msg = msg .. ", XErr " .. x end
				if detail ~= "" then msg = msg .. ": " .. detail end
				msg = msg .. ")"
				if r.code == 403 then
					msg = msg .. "; if this persists, set an Entra ID OAuth Client ID Override"
				end
				needed(self, msg)
			else
				self.busy = false
				finish(self, false, "net", "user.auth unreachable: " .. tostring(r.err or ("HTTP " .. tostring(r.code))))
			end
		end)
	end

	attempt(1)
end

advance = function(self)
	if self.busy or #self.waiters == 0 then return end
	if self.status == "retry" then
		return finish(self, false, "retry", "sign-in refused once, retrying")
	end
	if self.status ~= "ok" or not self.rt then
		return finish(self, false, "signin",
			self.status == "needed" and ("sign-in needed (" .. tostring(self.reason) .. ")") or "not signed in")
	end
	local now = self.env.now()
	if self.xsts and self.user and now < self.xsts.na - A.MARGIN then
		return finish(self, true)
	end
	self.busy = true
	if self.user and now < self.user.na - A.MARGIN then
		xsts_call(self)
	elseif self.access and now < self.access.exp - A.ACCESS_MARGIN then
		user_call(self)
	else
		refresh_grant(self)
	end
end

-- cb(true, "XBL3.0 x=<uhs>;<xsts>") or cb(false, kind, text)
function A:header(cb)
	self.waiters[#self.waiters + 1] = { mode = "header", cb = cb }
	advance(self)
end

-- cb(true, { header, uhs, xsts, xuid, gamertag }) or cb(false, kind, text)
function A:creds(cb)
	self.waiters[#self.waiters + 1] = { mode = "creds", cb = cb }
	advance(self)
end

-- Force user token and XSTS rebuild on next header()/creds() call (e.g., after HTTP 401).
function A:invalidate()
	self.user, self.xsts = nil, nil
end

-- Weekly refresh-grant keep-alive. Returns seconds until next check.
function A:keepalive()
	local now = self.env.now()
	if self.status == "ok" and self.rt and not self.busy then
		if not self.keepalive_due or now >= self.keepalive_due then
			self.busy = true
			refresh_grant(self)
			return 86400
		end
		return math.max(60, math.min(86400, self.keepalive_due - now))
	end
	return 86400
end

local function end_code(self, reason)
	if self.poll_cancel then self.poll_cancel() self.poll_cancel = nil end
	self.device = nil
	if self.rt and self.before_code ~= "needed" then
		set_status(self, "ok")
	else
		set_status(self, self.rt and "needed" or "none", reason)
	end
	if reason then self.env.log("warn", "sign-in ended: %s", reason) end
end

-- Start OAuth2 Device Code sign-in (Live Connect default or Entra ID v2 override).
function A:start_signin()
	if self.poll_cancel then self.poll_cancel() self.poll_cancel = nil end
	local cid, mode = self:effective_client()
	local device_url, _, scope = mode_endpoints(mode)
	local params = {
		{ "client_id", cid },
		{ "scope", scope },
	}
	if mode == "live" then
		params[#params + 1] = { "response_type", "device_code" }
	end
	self.env.http({
		method = "POST",
		url = device_url,
		body = util.form(params),
		headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
	}, function(r)
		local j = type(r.json) == "table" and r.json or {}
		if r.ok and j.device_code and j.user_code then
			local now = self.env.now()
			local user_code = tostring(j.user_code)
			local uri = j.verification_uri or j.verification_url or A.DEFAULT_VERIFY_URI
			local qr_url = "https://www.microsoft.com/link?otc=" .. util.url_encode(user_code)
			self.device = {
				code = j.device_code,
				user_code = user_code,
				uri = uri,
				qr_url = qr_url,
				interval = tonumber(j.interval) or 5,
				expires = now + (tonumber(j.expires_in) or 900),
				client_id = cid,
				mode = mode,
			}
			self.before_code = self.status
			set_status(self, "code")
			self:schedule_poll()
		else
			set_status(self, "needed",
				tostring(j.error or r.err or ("HTTP " .. tostring(r.code))) .. ": " .. util.snippet(j.error_description, 80))
		end
	end)
end

-- Cancel active device-code polling without erasing any existing valid refresh token.
function A:cancel_signin()
	if self.poll_cancel then self.poll_cancel() self.poll_cancel = nil end
	if not self.device and self.status ~= "code" then return end
	self.device = nil
	if self.rt and self.before_code ~= "needed" then
		set_status(self, "ok")
	else
		set_status(self, self.rt and "needed" or "none", self.reason)
	end
	self.env.log("info", "sign-in cancelled")
end

function A:schedule_poll()
	if not self.device then return end
	self.env.log("debug", "sign-in: next poll in %d s", self.device.interval)
	self.poll_cancel = self.env.after(self.device.interval, function()
		self.poll_cancel = nil
		self:poll()
	end)
end

function A:poll()
	local d = self.device
	if not d or self.status ~= "code" then return end
	if self.env.now() >= d.expires then
		return end_code(self, "the code expired before anyone signed in")
	end
	local _, token_url = mode_endpoints(d.mode)
	local body = util.form({
		{ "client_id", d.client_id },
		{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
		{ "device_code", d.code },
	})
	self.env.http({
		method = "POST",
		url = token_url,
		body = body,
		headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
	}, function(r)
		if self.device ~= d then return end
		local j = type(r.json) == "table" and r.json or {}
		self.env.log("debug", "sign-in poll: HTTP %s%s%s", tostring(r.code),
			j.error and (" " .. tostring(j.error)) or "", r.err and (" (" .. tostring(r.err) .. ")") or "")
		if r.ok and j.access_token and j.refresh_token then
			local now = self.env.now()
			self.rt = j.refresh_token
			self.rt_at = now
			self.signed_in_at = now
			self.keepalive_due = now + A.KEEPALIVE
			self.client_mode = d.mode
			self.rt_client_id = d.client_id
			persist(self)
			self.access = {
				token = j.access_token,
				exp = now + (tonumber(j.expires_in) or 3600),
				mode = d.mode,
			}
			self.user, self.xsts, self.device = nil, nil, nil
			self.grant_failures = 0
			set_status(self, "ok")
			self.env.log("info", "signed in (%s mode)", d.mode)
			if self.on_signed_in then self.on_signed_in() end
		elseif j.error == "authorization_pending" then
			self:schedule_poll()
		elseif j.error == "slow_down" then
			d.interval = d.interval + 5
			self:schedule_poll()
		elseif r.err or (r.code and r.code >= 500) then
			self:schedule_poll()
		else
			end_code(self, tostring(j.error or ("HTTP " .. tostring(r.code))))
		end
	end)
end

-- Clear all persisted tokens and identity.
function A:sign_out()
	if self.poll_cancel then self.poll_cancel() self.poll_cancel = nil end
	local s = self.env.store
	for _, k in ipairs({ "rt", "rt_at", "keepalive_due", "gamertag", "xuid", "client_mode", "client_id", "signed_in_at" }) do
		s.del(k)
	end
	self.rt, self.rt_at, self.keepalive_due, self.rt_client_id = nil, nil, nil, nil
	self.gamertag, self.xuid, self.signed_in_at = nil, nil, nil
	self.access, self.user, self.xsts, self.device = nil, nil, nil, nil
	self.rps_pref = {}
	self.grant_failures = 0
	self.busy = false
	set_status(self, "none")
	finish(self, false, "signin", "signed out")
end

return A
