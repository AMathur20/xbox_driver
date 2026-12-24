-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: adapted default driver paths for src/xbox_driver and added 3-proxy (5001/5002/5003), SendDataToUI, MSP, and room volume helpers.
--
-- Minimal stand-in for the DriverWorks runtime: the C4 calls the drivers
-- make, recorded so specs can assert on them. Ported from
-- corytron/c4-appletv-companion@4f065da tests/helpers/fake_c4.lua, which took it from
-- the owner's AWOL and Modern Forms projects (corytron/c4-modernforms-driver at
-- b73ec58), which took it from the Hue project (corytron/c4-hue-driver), where each
-- fake was added when a driver started using that documented API. Here only the module
-- prefixes, the default driver file and the comments change. Add a method here when a
-- driver starts using a new documented API, with the SDK file it follows. Shapes marked
-- [verified: hardware] were seen on the owner's controller (OS 3.4.2) by the
-- Hue project.
--
-- The project model
-- -----------------
-- fake.project is one Control4 project shared by every runtime of a harness
-- run (several drivers loaded, then fake.pair):
--
--   fake.project.rooms[id]   = { name, floor_id, floor_name [, variables] [, watch] [, listen] }
--                              variables[var] = "value" (fake.room_variable gives the defaults),
--                              watch / listen = { { id = proxy, type = "HDMI" }, ... }
--   fake.project.devices[id] = { name, room_id, c4i, driver_name, proxy_id, proxy_binding }  -- a protocol driver
--                            | { name, room_id, c4i, driver_name, protocol_id }              -- its proxy device
--
-- A driver.xml with several <proxy> elements (the Modern Forms fan driver:
-- the fan on 5001, the light_v2 on 5002) gets one proxy device per element,
-- in the order the xml declares them: proxy_id and proxy_binding are the first one's, and the
-- others are listed in `more_proxies = { { id, binding }, ... }`, a key only
-- a driver with two or more proxies has. fake.proxy_id(env, binding) is the
-- proxy device on one of them. GetBoundConsumerDevices(device, binding) and
-- GetBoundProviderDevice(proxy, binding) answer for each of them.
--
-- `name` is the Composer display name; `driver_name` the driver's <name>,
-- which is what GetBoundConsumerDevices reports. Shapes of the lookups
-- (numeric roomId, nested GetProjectHierarchy with numeric types, no proxies
-- key for a combo driver) follow the OS 3.4.2 hardware notes in the comments.
--
-- Reset rule: fake.install_c4 and fake.load_driver start a fresh project
-- (they already start fresh driver modules and routes) holding the default
-- room 7 "Room A" on floor 3 "Main" and the new runtime's own device
-- (id C4:GetDeviceID(), room 7, name and proxies from src/<driver>/driver.xml).
-- fake.pair registers both drivers too, so load every driver first, then add
-- rooms or move devices, then pair. fake.reset_project() from a spec goes
-- back to the default room plus the loaded drivers' own devices.
--
-- A driver this project does not ship (a keypad, a light_v2 device in a
-- spec) is described with fake.define_driver(name, xml): AddDevice then
-- registers it with the name and proxies its xml declares.
--
-- C4:AddDevice registers the new device and, when the driver's xml declares
-- a <proxy> (one that is not the driver itself), its proxy device (ids
-- 3001, 3002, ...; the callback still gets (id, {})). The protocol <-> proxy
-- binding is implied by the project rather than listed in c4.bindings
-- (which specs count), and GetBoundConsumerDevices(protocolId, 5001)
-- answers from it [verified: hardware]. Every runtime registers its own
-- device the same way, so a runtime of a driver with proxies already holds
-- the first ids (3001, 3002, ... in the order its xml declares them) and the
-- first proxy AddDevice hands out is the next one. A combo driver (the
-- skeleton driver) holds none, and AddDevice's first proxy is 3001.
--
-- C4:Bind and C4:Unbind deliver OnBindingChanged(binding, class, bound,
-- otherId, otherBinding) to both drivers when both ends of the binding are
-- loaded drivers (after fake.pair), provider first; otherwise nothing fires
-- and the spec calls OnBindingChanged itself, as single-driver specs do.
-- fake.pair's own Bind runs before the pair is routed and stays silent, like
-- a binding that already existed at project load.
--
-- fake.delete_device(id) is Composer's Delete: the driver's
-- OnDriverRemovedFromProject(), then OnDriverDestroyed("DIT_LOADED") with
-- its timers killed [verified: API 22/_26, 22/_24], its queued SendToDevice
-- messages delivered, then every binding of the device removed with
-- OnBindingChanged(..., false, ...) to the other side [assumed: that Director
-- notifies on delete], then the device and its proxies leave the project.
--
-- Added in the Modern Forms project for its fan driver's specs: several
-- proxies per driver (fake.proxy_id); c4.proxy_messages(binding) and the
-- COMMAND / NOTIFY argument SendToProxy records; c4.advance(ms), which moves
-- the clock and fires what falls due on the way; t:fail(code, msg),
-- t.finished and c4.open_transfers() for url transfers; c4.json_decode_raises;
-- fake.link_keypad / fake.unlink_keypad for a keypad button on a Button Link;
-- the dynamic network calls (CreateNetworkConnection, NetPortOptions,
-- NetConnect, NetDisconnect, SendToNetwork) and fake.network_receive.
--
-- Added for native crypto testing:
-- - Native crypto, on request: fake.install_c4(properties, { crypto = true }),
--   fake.load_driver(driver, properties, { crypto = true }) or
--   fake.install_crypto(c4) give a fake C4 the C4:Hash, C4:HMAC, C4:Encrypt,
--   C4:GetSupportedDigests and C4:GetSupportedCiphers of
--   tests/helpers/c4_crypto.lua (over the local lua-openssl 0.8.5); every
--   call is recorded (c4.calls_to("HMAC")). When that file is not there, or
--   fails to load (no lua-openssl), each of them raises with the reason;
--   fake.crypto_available() says which. Without the request a fake C4 has
--   none of them, as before (common/devloop.lua's specs count on a runtime
--   without C4:HMAC).
-- - Persistence keeps a copy of what was stored, refuses what the SDK says
--   it cannot store, and remembers whether a value was stored encrypted
--   (c4.persist_encrypted); C4:PersistDeleteAll.
-- - Rooms carry variables (fake.project.rooms[id].variables, defaults of a
--   room that is off), which C4:RegisterVariableListener watches like a
--   device's, with the immediate first OnWatchedVariableChanged;
--   C4:UnregisterAllVariableListeners.
-- - C4:SendToDevice returns what the controller returns: c4.send_results
--   (a spec's value, or function, per command) first, then the room's own
--   answers to SELECT_VIDEO_DEVICE and GET_WATCH_DEVICES /
--   GET_LISTEN_DEVICES (fake.project.rooms[id].watch / .listen); and
--   fake.pump() plays the room's part for SELECT_VIDEO_DEVICE and ROOM_OFF,
--   its variables changing in the order measured on the house controller.
-- - C4:FireEvent by name; FireEvent and FireEventByID refuse an event the
--   loaded driver's driver.xml does not declare, once it declares <events>.

local json = require("dkjson")

local fake = {}

-- Project constants: the location ids and names of the default tree
-- [assumed]; the location types GetProjectHierarchy reports are the
-- controller's numbers [verified: hardware OS 3.4.2].
local SITE_ID, SITE_NAME = 1, "Home"
local BUILDING_ID, BUILDING_NAME = 2, "House"
local DEFAULT_FLOOR_ID, DEFAULT_FLOOR_NAME = 3, "Main"
local DEFAULT_ROOM_ID, DEFAULT_ROOM_NAME = 7, "Room A"
local FIRST_PROXY_ID = 3001
local ROOM_C4I = "roomdevice.c4i"   -- [verified: Snap One's common lib, lib.lua HideProxyInAllRooms; hardware]
fake.location_types = { site = 2, building = 3, floor = 4, room = 8 }

-- Driver xml, read once per driver directory under src/; nil when absent.
-- fake.define_driver's entries come first.
local xml_cache = {}
local defined = {}
local function driver_xml(driver)
	if defined[driver] then
		return defined[driver]
	end
	if xml_cache[driver] == nil then
		local file = io.open("src/" .. driver .. "/driver.xml")
		xml_cache[driver] = file and file:read("*a") or false
		if file then file:close() end
	end
	return xml_cache[driver] or nil
end

-- Describe a driver that has no src/<name>/driver.xml, by the xml Composer
-- would read from it (at least its <name>, and a <proxy> if it has one), so
-- AddDevice("<name>.c4z") registers it as Composer would. nil forgets it.
-- It cannot stand in for one of the project's own drivers.
function fake.define_driver(name, xml)
	assert(type(name) == "string" and name ~= "", "fake.define_driver: a driver name")
	if xml ~= nil then
		local file = io.open("src/" .. name .. "/driver.xml")
		if file then
			file:close()
			error("fake.define_driver: src/" .. name .. "/driver.xml exists; load that driver instead")
		end
	end
	defined[name] = xml
end

-- Every <proxy> a driver xml declares, in order: { { c4i = "tv.c4i",
-- binding = 5001 }, ... }. "<proxy>" or "<proxy attr=...>", never the
-- enclosing "<proxies>". A combo driver's proxy names the driver itself and
-- is no separate device: such a driver lists without a proxies key
-- [verified: hardware].
local function declared_proxies(xml, base)
	local out = {}
	local text = xml:gsub("<proxy>", "<proxy >")
	for attrs, name in text:gmatch("<proxy%s([^>]*)>(.-)</proxy>") do
		if name ~= base then
			out[#out + 1] = { c4i = name .. ".c4i", binding = tonumber(attrs:match('proxybindingid="(%d+)"')) or 5001 }
		end
	end
	return out
end

-- What Composer would take from a driver file: its display name and the
-- proxies it declares, if any. Unknown drivers get their base name, no proxy.
local function driver_info(file)
	local base = tostring(file):gsub("%.c4[iz]$", "")
	local xml = driver_xml(base)
	if not xml then
		return { name = base, proxies = {} }
	end
	return {
		name = xml:match("<name>(.-)</name>") or base,
		proxies = declared_proxies(xml, base),
	}
end

-- A device and its proxy share the Composer name AddDevice gave them, and
-- both remember the driver's <name> (driver_name), which is what
-- GetBoundConsumerDevices reports [verified: hardware].
local function add_device_entry(id, file, name, room_id)
	local info = driver_info(file)
	local rec = { name = name or info.name, room_id = room_id, c4i = file, driver_name = info.name }
	fake.project.devices[id] = rec
	for i, proxy in ipairs(info.proxies) do
		local pid = fake.project.next_proxy_id
		fake.project.next_proxy_id = pid + 1
		if i == 1 then
			rec.proxy_id, rec.proxy_binding = pid, proxy.binding
		else
			rec.more_proxies = rec.more_proxies or {}
			table.insert(rec.more_proxies, { id = pid, binding = proxy.binding })
		end
		fake.project.devices[pid] = { name = rec.name, room_id = room_id, c4i = proxy.c4i, protocol_id = id,
			driver_name = info.name }
	end
	return rec
end

-- The proxy devices of a protocol device's record, the first declared first:
-- { { id, binding }, ... }; none for a driver without a proxy, or no record.
local function proxies_of(rec)
	local out = {}
	if rec and rec.proxy_id then
		out[1] = { id = rec.proxy_id, binding = rec.proxy_binding }
		for _, proxy in ipairs(rec.more_proxies or {}) do
			out[#out + 1] = proxy
		end
	end
	return out
end

-- The protocol device behind an id that may name its proxy.
local function protocol_id_of(id)
	local rec = fake.project.devices[id]
	return rec and rec.protocol_id or id
end

local function remove_device_entry(id)
	id = protocol_id_of(id)
	local rec = fake.project.devices[id]
	if not rec then return nil end
	fake.project.devices[id] = nil
	for _, proxy in ipairs(proxies_of(rec)) do
		fake.project.devices[proxy.id] = nil
	end
	return rec, id
end

-- The name the bound-device lookups report: the driver's <name>, not the
-- Composer display name [verified: hardware]; "Device N" when unknown.
local function bound_name(id)
	local rec = fake.project.devices[id]
	return rec and rec.driver_name or ("Device " .. tostring(id))
end

-- "22,34,56" (the documented filter shape [verified: API 22/_9]) -> set.
-- A table raises, as on the controller [verified: hardware].
local function csv_set(value, what, numeric)
	assert(type(value) ~= "table", what .. " should be a string")
	local set = {}
	for item in tostring(value):gmatch("[^,%s]+") do
		set[numeric and tonumber(item) or item] = true
	end
	return set
end

-- The events a driver.xml text declares in <events>: { names = { [name] =
-- id }, ids = { [id] = name } }, or nil when it has no <events> element
-- (then FireEvent and FireEventByID check nothing). fake.load_driver puts
-- the loaded driver's in c4.declared_events.
function fake.declared_events(xml)
	local block = xml and xml:match("<events>(.-)</events>")
	if not block then
		return nil
	end
	local out = { names = {}, ids = {} }
	for body in block:gmatch("<event>(.-)</event>") do
		local id = tonumber(body:match("<id>%s*(%d+)%s*</id>"))
		local name = body:match("<name>(.-)</name>")
		if id then out.ids[id] = name or true end
		if name then out.names[name] = id or true end
	end
	return out
end

-- The native crypto calls [SDK 6_encryption/_9-Hash.md, _10-HMAC.md,
-- _2-Encrypt.md, _4-Decrypt.md, _8-GetSupportedDigests.md,
-- _7-GetSupportedCiphers.md], provided by tests/helpers/c4_crypto.lua over
-- the local lua-openssl 0.8.5 with Director's measured behaviour. That module either has
-- install(c4), which sets the methods on a fake C4, or has the methods
-- themselves (function M:Hash(...)), which are copied onto it. It is loaded
-- once (pcall(require)), the first time a spec asks for crypto: when it is
-- not there, or fails to load (no lua-openssl), each method raises with the
-- reason when called.
local CRYPTO_METHODS = { "Hash", "HMAC", "Encrypt", "Decrypt", "GetSupportedDigests", "GetSupportedCiphers" }
local crypto_state

local function crypto_helper()
	if crypto_state == nil then
		local ok, result = pcall(require, "helpers.c4_crypto")
		if ok and type(result) == "table" then
			crypto_state = { module = result }
		elseif ok then
			crypto_state = { error = "tests/helpers/c4_crypto.lua returned no table" }
		elseif tostring(result):find("module 'helpers.c4_crypto' not found", 1, true) then
			crypto_state = { error = "tests/helpers/c4_crypto.lua is not there" }
		else
			crypto_state = { error = "tests/helpers/c4_crypto.lua did not load: " .. tostring(result) }
		end
	end
	return crypto_state
end

-- Whether the native crypto calls work in this run, and why not: true, or
-- false and the reason. A helper that loads but says available = false (it
-- found no lua-openssl) gives its load_error as the reason.
function fake.crypto_available()
	local state = crypto_helper()
	if not state.module then
		return false, state.error
	end
	if state.module.available == false then
		return false, "tests/helpers/c4_crypto.lua has no lua-openssl: " .. tostring(state.module.load_error)
	end
	return true
end

-- Give a fake C4 the native crypto calls, each recorded in c4.calls before
-- it runs (see above). Returns the C4.
function fake.install_crypto(c4)
	local function record(name, ...)
		table.insert(c4.calls, { name = name, args = { ... } })
	end
	local state = crypto_helper()
	local m = state.module
	if m and type(m.install) == "function" then
		m.install(c4)
	elseif m then
		for _, name in ipairs(CRYPTO_METHODS) do
			if type(m[name]) == "function" then c4[name] = m[name] end
		end
	end
	for _, name in ipairs(CRYPTO_METHODS) do
		local method = c4[name]
		if type(method) == "function" then
			c4[name] = function(self, ...)
				record(name, ...)
				return method(self, ...)
			end
		else
			local why = state.error or "tests/helpers/c4_crypto.lua does not provide it"
			c4[name] = function()
				error("C4:" .. name .. ": " .. why, 2)
			end
		end
	end
	return c4
end

-- What C4:PersistSetValue can store [SDK 26.5_persistence/_4-PersistSetValue.md]:
-- a number, string, boolean or table, a table holding only those (nested
-- tables included). Anything else "will fail"; here it raises [assumed: how
-- it fails]. The value is copied in and out, as a database would.
local PERSISTABLE = { number = true, string = true, boolean = true, table = true }

local function persist_copy(value, path, seen)
	local kind = type(value)
	if not PERSISTABLE[kind] then
		error("C4:PersistSetValue: cannot persist a " .. kind .. " (" .. path .. ")", 3)
	end
	if kind ~= "table" then
		return value
	end
	seen = seen or {}
	assert(not seen[value], "C4:PersistSetValue: the table holds itself (" .. path .. ")")
	seen[value] = true
	local out = {}
	for k, v in pairs(value) do
		out[persist_copy(k, path .. " key", seen)] = persist_copy(v, path .. "." .. tostring(k), seen)
	end
	seen[value] = nil
	return out
end

-- Room variables [SDK 36_variable/_12-ListofRoomVariables.md: the list
-- starts at 1000; Director rooms answer ids up to 1038]. A room has every id from 1000 to 1038 [assumed: the ids
-- in between exist on every room]; the defaults are those of a room that is
-- off: 1000 CURRENT_SELECTED_DEVICE "0" [verified: probes K1, K3], 1002
-- CURRENT_VIDEO_DEVICE "0" and 1010 POWER_STATE "0" [verified: probes K3],
-- 1001 CURRENT_AUDIO_DEVICE "0", 1026 ROOMOFF_IS_LINKED "0" and 1027
-- SELECTIONS_LINKED "0" [assumed: a room linked to nothing], every other
-- one "" [assumed].
local FIRST_ROOM_VARIABLE, LAST_ROOM_VARIABLE = 1000, 1038
local ROOM_VARIABLE_DEFAULTS = {
	[1000] = "0",
	[1001] = "0",
	[1002] = "0",
	[1010] = "0",
	[1011] = "25",
	[1012] = "0",
	[1026] = "0",
	[1027] = "0",
}
fake.room_variable_ids = {
	CURRENT_SELECTED_DEVICE = 1000,
	CURRENT_AUDIO_DEVICE = 1001,
	CURRENT_VIDEO_DEVICE = 1002,
	CURRENT_VIDEO_PATH = 1008,
	POWER_STATE = 1010,
	CURRENT_VOLUME = 1011,
	IS_MUTED = 1012,
	ROOMOFF_IS_LINKED = 1026,
	SELECTIONS_LINKED = 1027,
}

local function is_room_variable(var)
	var = tonumber(var)
	return var ~= nil and var >= FIRST_ROOM_VARIABLE and var <= LAST_ROOM_VARIABLE and var % 1 == 0
end

-- What a room answers to C4:SendToDevice. The SDK documents no return value
-- [SDK 32_serial_network_device/_19-SendToDevice.md], verified on OS 3.4.3:
-- SELECT_VIDEO_DEVICE answers "<device>ID</device>"; GET_WATCH_DEVICES and
-- GET_LISTEN_DEVICES answer the room's Watch or Listen list as
-- "<sources><source><id>ID</id><type>TYPE</type></source>...</sources>",
-- from room.watch / room.listen ({ { id = 9002, type = "HDMI" }, ... }; an
-- empty list reads "<sources></sources>" [assumed]). Anything else is nil.
local function room_answer(room, command, params)
	if command == "SELECT_VIDEO_DEVICE" then
		return "<device>" .. tostring(params and params.deviceid) .. "</device>"
	end
	local list
	if command == "GET_WATCH_DEVICES" then
		list = room.watch or {}
	elseif command == "GET_LISTEN_DEVICES" then
		list = room.listen or {}
	else
		return nil
	end
	local parts = { "<sources>" }
	for _, source in ipairs(list) do
		parts[#parts + 1] = "<source><id>" .. tostring(source.id) .. "</id><type>" .. tostring(source.type)
			.. "</type></source>"
	end
	parts[#parts + 1] = "</sources>"
	return table.concat(parts)
end

-- A C4LuaUrl look-alike: records the request, and lets a spec drive the
-- response through respond_headers()/chunk()/done(), or respond() for the
-- common one-shot case, or redirect() for a 3xx.
--
-- A true returned from OnHeaders or OnBodyChunk aborts the transfer [SDK
-- 35_url/_9-OnHeaders, 35_url/_7-OnBodyChunk]: `aborted` and `cancelled`
-- are set and later chunks are not delivered (a spec clears `cancelled` to
-- model a transfer that keeps calling back). With the low-level
-- respond_headers()/chunk() the spec ends an aborted transfer itself
-- (done(-1)); respond() and redirect() end it with errCode -1, as Director
-- does for an aborted transfer [SDK 35_url/_8-OnDone], and deliver no body
-- after an aborting OnHeaders.
--
-- `finished` is set once OnDone has been delivered (by done(), respond(),
-- redirect() or fail(): the transfer is over, or would be, whether or not the
-- driver set an OnDone), and c4.open_transfers() lists the started transfers
-- that are neither finished nor cancelled.
local function new_transfer(c4)
	local t = {
		options = {},
		callbacks = {},
		cancelled = false,
		aborted = false,
		started = false,
		finished = false,
	}

	local function setter(name)
		return function(self, fn)
			self.callbacks[name] = fn
			return self
		end
	end
	t.OnDone = setter("done")
	t.OnHeaders = setter("headers")
	t.OnBody = setter("body")
	t.OnBodyChunk = setter("chunk")

	function t:SetOption(name, value)
		self.options[name] = value
		return self
	end

	function t:SetOptions(opts)
		for k, v in pairs(opts) do
			self.options[k] = v
		end
		return self
	end

	local function start(self, method, url, data, headers)
		assert(not self.started, "transfer already started")
		self.started = true
		self.method, self.url, self.data, self.headers = method, url, data, headers or {}
		table.insert(c4.transfers, self)
		return self
	end
	function t:Get(url, headers) return start(self, "GET", url, nil, headers) end
	function t:Post(url, data, headers) return start(self, "POST", url, data, headers) end
	function t:Put(url, data, headers) return start(self, "PUT", url, data, headers) end
	function t:Delete(url, headers) return start(self, "DELETE", url, nil, headers) end
	function t:Custom(url, method, data, headers) return start(self, method, url, data, headers) end

	function t:Cancel()
		self.cancelled = true
		return self
	end

	function t:TicketId()
		return self.started and 1 or 0
	end

	-- Spec-side drivers of the response.
	t.responses = {}

	function t:respond_headers(code, headers)
		local response = { code = code, headers = headers or {} }
		table.insert(self.responses, response)
		if self.callbacks.headers then
			local abort = self.callbacks.headers(self, response)
			if abort then self.cancelled, self.aborted = true, true end
		end
		return response
	end

	function t:chunk(data)
		assert(#self.responses > 0, "respond_headers() before chunk()")
		if self.callbacks.chunk and not self.cancelled then
			local abort = self.callbacks.chunk(self, self.responses[#self.responses], data)
			if abort then self.cancelled, self.aborted = true, true end
		end
	end

	function t:done(err_code, err_msg)
		self.finished = true
		if self.callbacks.done then
			self.callbacks.done(self, self.responses, err_code or 0, err_msg)
		end
	end

	-- The transfer failed before any response came (a refused connection, a
	-- timeout): OnDone gets that error and no responses [SDK 35_url/_8-OnDone:
	-- a number as errCode, the details in errMsg]. An error after headers is
	-- done(code, msg).
	function t:fail(err_code, err_msg)
		assert(type(err_code) == "number" and err_code ~= 0, "t:fail needs the error code, a number other than 0")
		self.finished = true
		if self.callbacks.done then
			self.callbacks.done(self, {}, err_code, err_msg)
		end
	end

	-- Complete the transfer with one response. Mirrors the controller: with no
	-- OnBodyChunk callback the body is aggregated into response.body. An
	-- aborted transfer (see above) gets no body after its headers and ends
	-- with errCode -1.
	function t:respond(code, body, headers)
		local response = self:respond_headers(code, headers)
		if self.aborted then
			return self:done(-1, nil)
		end
		if self.callbacks.chunk then
			self:chunk(body or "")
		else
			response.body = body or ""
			if self.callbacks.body then
				self.callbacks.body(self, response)
			end
		end
		self:done(self.aborted and -1 or 0, nil)
	end

	-- A redirect: a 3xx response (302 by default) with a Location header.
	-- C4:url follows it by itself, OnHeaders running once per response [SDK
	-- 35_url/_9-OnHeaders], so the spec answers the followed request with
	-- respond() on the same transfer and OnDone gets both responses. When
	-- OnHeaders aborts on the 3xx, the transfer ends at once with errCode -1.
	function t:redirect(code, location)
		self:respond_headers(code or 302, { Location = location })
		if self.aborted then
			self:done(-1, nil)
		end
	end

	return t
end

-- The loaded runtimes of this harness run (fake.load_driver / install_c4
-- start a new list, fake.pair adds both drivers), and lookups over them.
local envs = {}

local function add_env(env)
	for _, e in ipairs(envs) do
		if e == env then return end
	end
	table.insert(envs, env)
end

-- The loaded driver whose device id this is, or nil (deleted drivers never match).
local function env_for(id)
	for _, env in ipairs(envs) do
		if env.C4.device_id == id and not env.C4.removed then return env end
	end
	return nil
end

-- Forward declared: runs fn with env's globals in place (defined below).
local as

local function deliver_binding_changed(env, binding, class, bound, other_id, other_binding)
	if env and type(env.OnBindingChanged) == "function" then
		as(env, env.OnBindingChanged, binding, class, bound, other_id, other_binding)
	end
end

-- Both sides hear about a binding only when both are loaded drivers.
local function notify_binding(b, bound)
	local provider, consumer = env_for(b.provider), env_for(b.consumer)
	if not (provider and consumer) then return end
	deliver_binding_changed(provider, b.provider_binding, b.class, bound, b.consumer, b.consumer_binding)
	deliver_binding_changed(consumer, b.consumer_binding, b.class, bound, b.provider, b.provider_binding)
end

local function new_c4(env)
	local c4 = {
		calls = {},
		config_info = { version = "1" },
		transfers = {},
		timers = {},
		persist = {},
		persist_encrypted = {},  -- name → true when PersistSetValue was told to encrypt it
		property_lists = {},
		property_attribs = {},  -- name → 1 hidden, 0 shown (SetPropertyAttribs)
		-- What SendToDevice returns, per command: a value, or a function(id,
		-- command, params) whose result is returned; see SendToDevice.
		send_results = {},
	}

	local function record(name, ...)
		table.insert(c4.calls, { name = name, args = { ... } })
	end


	function c4:UpdateProperty(name, value)
		record("UpdateProperty", name, value)
		env.Properties[name] = value
	end

	-- C4:UpdatePropertyList(name, "a,b,c", value): the drop-down of a
	-- DYNAMIC_LIST property (kept in c4.property_lists) and what its row shows.
	-- C4:SetPropertyAttribs(name, 1) hides a property row, 0 shows it.
	function c4:SetPropertyAttribs(name, attribs)
		record("SetPropertyAttribs", name, attribs)
		c4.property_attribs[name] = attribs
	end

	function c4:UpdatePropertyList(name, list, value)
		record("UpdatePropertyList", name, list, value)
		c4.property_lists[name] = list
		env.Properties[name] = value
	end

	function c4:GetDriverConfigInfo(tag)
		record("GetDriverConfigInfo", tag)
		return c4.config_info[tag]
	end

	-- The fourth argument, COMMAND or NOTIFY [SDK 25_proxy/_6-SendToProxy], is
	-- recorded with the rest: nil when the driver left it out, where Director
	-- decides by the binding number (a NOTIFY from 1000 up, else a COMMAND).
	function c4:SendToProxy(binding, command, params, kind, allow_empty)
		record("SendToProxy", binding, command, params, kind, allow_empty)
	end

	-- C4:SendDataToUI(command, params) or C4:DataToUI(idBinding, command, params)
	-- Records WebView UI push messages (e.g. XBOX_UI with SNAPSHOT/PATCH/RESULT).
	c4.ui_messages = {}
	function c4:SendDataToUI(command, params)
		record("SendDataToUI", command, params)
		table.insert(c4.ui_messages, { command = command, params = params })
	end

	function c4:DataToUI(binding, command, params)
		record("DataToUI", binding, command, params)
		table.insert(c4.ui_messages, { binding = binding, command = command, params = params })
	end

	-- C4:RoomGetDeviceHidden(roomId, deviceId) -> boolean (for Show Controller In Watch tests)
	c4.hidden_devices = {}
	function c4:RoomGetDeviceHidden(room_id, device_id)
		record("RoomGetDeviceHidden", room_id, device_id)
		local rm = c4.hidden_devices[tonumber(room_id)]
		return rm and rm[tonumber(device_id)] == true or false
	end

	function c4:RoomSetDeviceHidden(room_id, device_id, hidden)
		record("RoomSetDeviceHidden", room_id, device_id, hidden)
		local rid = tonumber(room_id)
		c4.hidden_devices[rid] = c4.hidden_devices[rid] or {}
		c4.hidden_devices[rid][tonumber(device_id)] = (hidden == true)
	end

	-- C4:GetProxyDevices([deviceId]) -> CSV string or single id of proxy devices.
	function c4:GetProxyDevices(device_id)
		record("GetProxyDevices", device_id)
		local rec = fake.project.devices[device_id or c4.device_id]
		local ids = {}
		for _, proxy in ipairs(proxies_of(rec)) do
			ids[#ids + 1] = tostring(proxy.id)
		end
		if #ids == 0 then return nil end
		if #ids == 1 then return tonumber(ids[1]) end
		return table.concat(ids, ",")
	end

	-- C4:GetDeviceVariable(deviceId, varId)
	function c4:GetDeviceVariable(id, var)
		record("GetDeviceVariable", id, var)
		return fake.variable_value(id, var)
	end

	-- Pure-Lua Base64 encode/decode matching DriverWorks C4:Base64Encode / C4:Base64Decode.
	local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	function c4:Base64Encode(data)
		data = tostring(data or "")
		return ((data:gsub(".", function(x)
			local r, b = "", x:byte()
			for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
			return r
		end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
			if #x < 6 then return "" end
			local c = 0
			for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
			return B64:sub(c + 1, c + 1)
		end) .. ({ "", "==", "=" })[#data % 3 + 1])
	end

	function c4:Base64Decode(data)
		data = tostring(data or ""):gsub("[^" .. B64 .. "=]", "")
		return (data:gsub(".", function(x)
			if x == "=" then return "" end
			local r, f = "", (B64:find(x, 1, true) - 1)
			for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0") end
			return r
		end):gsub("%d%d%d?%d?%d?%d?%d?%d?", function(x)
			if #x ~= 8 then return "" end
			local c = 0
			for i = 1, 8 do c = c + (x:sub(i, i) == "1" and 2 ^ (8 - i) or 0) end
			return string.char(c)
		end))
	end

	function c4:ErrorLog(msg)
		record("ErrorLog", msg)
	end

	function c4:DebugLog(msg)
		record("DebugLog", msg)
	end

	function c4:SetDeviceHidden(device_id, hidden)
		record("SetDeviceHidden", device_id, hidden)
	end

	function c4:HideProxyInAllRooms(proxy_id)
		record("HideProxyInAllRooms", proxy_id)
	end

	-- Every SendToProxy to one binding, in order: { command, params, kind }.
	function c4.proxy_messages(binding)
		local out = {}
		for _, args in ipairs(c4.calls_to("SendToProxy")) do
			if tonumber(args[1]) == tonumber(binding) then
				out[#out + 1] = { args[2], args[3], args[4] }
			end
		end
		return out
	end

	-- The dynamic network connection calls, recorded only [SDK
	-- 32_serial_network_device/_1-CreateNetworkConnection, _25-NetPortOptions,
	-- _23-NetConnect, _24-NetDisconnect, _20-SendToNetwork]: nothing connects
	-- and nothing answers. A spec feeds the driver's ReceivedFromNetwork with
	-- fake.network_receive.
	function c4:CreateNetworkConnection(binding, address, kind)
		record("CreateNetworkConnection", binding, address, kind)
	end

	function c4:NetPortOptions(binding, port, kind, options)
		record("NetPortOptions", binding, port, kind, options)
	end

	function c4:NetConnect(binding, port, kind, suppress_events)
		record("NetConnect", binding, port, kind, suppress_events)
	end

	function c4:NetDisconnect(binding, port)
		record("NetDisconnect", binding, port)
	end

	function c4:SendToNetwork(binding, port, data)
		record("SendToNetwork", binding, port, data)
	end

	function c4:url()
		return new_transfer(c4)
	end

	-- C4:SetTimer(delay, callback, repeat) answers a timer whose Cancel()
	-- stops it; the callback gets the timer and, for a repeating one, the
	-- number of firings Director skipped (always 0 here) [SDK
	-- 34_timer/_1-SetTimer.md, the timer API the SDK documents; the older
	-- AddTimer / KillTimer / OnTimerExpired appear there only as what SetTimer
	-- replaces, so the fake has none of them]. c4.fire_timers and c4.advance
	-- (below) make them fall due. `due` is the time (c4.now_ms) the timer
	-- falls due, for c4.advance.
	function c4:SetTimer(delay_ms, callback, repeating)
		assert(delay_ms > 0, "timer delay must be > 0")
		local timer = { delay = delay_ms, callback = callback, repeating = repeating or false, active = true,
			due = c4.now_ms + delay_ms }
		function timer:Cancel()
			self.active = false
		end
		table.insert(c4.timers, timer)
		record("SetTimer", delay_ms, repeating or false)
		return timer
	end

	-- Persistence [SDK 26.5_persistence/_4-PersistSetValue.md,
	-- _3-PersistGetValue.md, _2-PersistDeleteValue.md, _1-PersistDeleteAll.md]:
	-- c4.persist[name] holds a copy of the value stored (a later change to the
	-- driver's table does not reach it) and PersistGetValue answers a copy, or
	-- nil for a name never stored. A value of a kind the SDK says it cannot
	-- store raises (see persist_copy). c4.persist_encrypted[name] is true for
	-- a value stored with encrypted = true, so a spec can check that secrets
	-- were; what the controller answers when the flag of a read differs from
	-- that of the write is not documented, and the fake answers the value.
	function c4:PersistSetValue(name, value, encrypted)
		record("PersistSetValue", name, value, encrypted or false)
		assert(type(name) == "string", "C4:PersistSetValue: the name is a string")
		c4.persist[name] = persist_copy(value, name)
		c4.persist_encrypted[name] = encrypted and true or nil
	end

	function c4:PersistGetValue(name, encrypted)
		record("PersistGetValue", name, encrypted or false)
		local value = c4.persist[name]
		if type(value) == "table" then
			return persist_copy(value, name)
		end
		return value
	end

	function c4:PersistDeleteAll()
		record("PersistDeleteAll")
		for name in pairs(c4.persist) do c4.persist[name] = nil end
		for name in pairs(c4.persist_encrypted) do c4.persist_encrypted[name] = nil end
	end

	-- Director's version table [SDK 5_director_command/_2-GetVersionInfo];
	-- a spec sets c4.director_version, or nil for a controller that answers
	-- nothing.
	c4.director_version = "3.4.2.746094"
	function c4:GetVersionInfo()
		record("GetVersionInfo")
		if c4.director_version == nil then
			return nil
		end
		return { version = c4.director_version }
	end

	function c4:PersistDeleteValue(name)
		record("PersistDeleteValue", name)
		c4.persist[name] = nil
		c4.persist_encrypted[name] = nil
	end

	-- File API: one name -> contents table per alias directory, with the
	-- File API's current directory selectable through FileSetDir, as on the
	-- controller. c4.files is the SANDBOX directory for convenience. Handles
	-- mirror the controller: FileOpen positions at end-of-file.
	c4.sandbox_dir = "/control4/drivers/lua/sandbox/15"
	c4.dirs = { SANDBOX = {}, C4Z = {} }
	c4.files = c4.dirs.SANDBOX
	c4.cwd = "SANDBOX"
	c4.handles = {}

	local function cwd() return c4.dirs[c4.cwd] end

	-- Millisecond clock; specs advance c4.now_ms to simulate elapsed time.
	c4.now_ms = 1000000
	function c4:GetTime() return c4.now_ms end

	c4.driver_file = "xbox_driver.c4z"   -- fake.load_driver sets the real one
	function c4:GetSandboxDir() return c4.sandbox_dir end
	function c4:GetC4zDir() return "/opt/control4/var/drivers/c4z" end
	function c4:GetDriverFileName() return c4.driver_file end

	-- Devices, bindings and inter-driver messages. Bindings live in a table
	-- that fake.pair() shares between two loaded drivers; SendToDevice queues
	-- into an outbox that fake.pump() delivers (Director delivers
	-- asynchronously too).
	c4.device_id = 15
	c4.room_id = 7      -- the room this driver is registered in when the project does not say
	c4.next_device_id = 2001
	c4.added = {}       -- { id, driver, room, name } per AddDevice
	c4.bindings = {}    -- { provider, provider_binding, consumer, consumer_binding, class }
	c4.sent = {}        -- every SendToDevice { id, command, params }
	c4.outbox = {}      -- not yet delivered by fake.pump()
	c4.renamed = {}     -- every RenameDevice { id, name }

	function c4:GetDeviceID() return c4.device_id end

	-- The room containing this driver [verified: API 22/_33].
	function c4:RoomGetId()
		local rec = fake.project.devices[c4.device_id]
		return rec and rec.room_id or c4.room_id
	end

	-- C4:AddDevice(driver [, room [, name]], callback) [verified: API 9/_0.1];
	-- the callback gets the new device id at once (Director calls it later;
	-- specs see no difference). The room defaults to the caller's and must
	-- exist in the project; the device and its proxy are registered there.
	function c4:AddDevice(driver, a, b, cb)
		local room, name, callback
		if type(a) == "function" then
			callback = a
		elseif type(b) == "function" then
			room, callback = a, b
		else
			room, name, callback = a, b, cb
		end
		local room_id = room or c4:RoomGetId()
		assert(fake.project.rooms[room_id],
			"C4:AddDevice: unknown room " .. tostring(room_id) .. "; fake.add_room() it first")
		local id = c4.next_device_id
		c4.next_device_id = id + 1
		table.insert(c4.added, { id = id, driver = driver, room = room, name = name })
		record("AddDevice", driver, room, name)
		remove_device_entry(id)
		add_device_entry(id, driver, name, room_id)
		callback(id, {})
	end

	-- [verified: API 9/_1]; OnBindingChanged(true) to both sides when both are loaded drivers.
	function c4:Bind(provider, provider_binding, consumer, consumer_binding, class)
		record("Bind", provider, provider_binding, consumer, consumer_binding, class)
		local b = { provider = provider, provider_binding = provider_binding,
			consumer = consumer, consumer_binding = consumer_binding, class = class }
		table.insert(c4.bindings, b)
		notify_binding(b, true)
	end

	-- [verified: API 9/_19]; the mirror of Bind: removes the consumer's binding
	-- and delivers OnBindingChanged(false) to both sides when both are loaded.
	function c4:Unbind(consumer, consumer_binding)
		record("Unbind", consumer, consumer_binding)
		local removed = {}
		for i = #c4.bindings, 1, -1 do
			local b = c4.bindings[i]
			if b.consumer == consumer and b.consumer_binding == consumer_binding then
				table.remove(c4.bindings, i)
				table.insert(removed, 1, b)
			end
		end
		for _, b in ipairs(removed) do
			notify_binding(b, false)
		end
	end

	-- Returns deviceId -> driver <name>, or nil when nothing is bound
	-- [verified: API 32/_3; hardware for the name]. A protocol driver's proxy
	-- binding answers from the project.
	function c4:GetBoundConsumerDevices(device, binding)
		local out, any = {}, false
		for _, b in ipairs(c4.bindings) do
			if b.provider == device and b.provider_binding == binding then
				out[b.consumer] = bound_name(b.consumer)
				any = true
			end
		end
		for _, proxy in ipairs(proxies_of(fake.project.devices[device])) do
			if binding == proxy.binding then
				out[proxy.id] = bound_name(proxy.id)
				any = true
			end
		end
		return any and out or nil
	end

	-- [verified: API 32/_4]; a proxy's protocol driver answers from the
	-- project [assumed: the binding reads the same way from the proxy side].
	-- Nothing bound answers nil here; OS 3.4.2 answers the number 0 [verified:
	-- hardware, the Hue project], which a spec models by replacing this.
	function c4:GetBoundProviderDevice(device, binding)
		for _, b in ipairs(c4.bindings) do
			if b.consumer == device and b.consumer_binding == binding then
				return b.provider
			end
		end
		-- Each proxy of a driver is bound on its own binding only.
		local rec = fake.project.devices[device]
		if rec and rec.protocol_id then
			for _, proxy in ipairs(proxies_of(fake.project.devices[rec.protocol_id])) do
				if proxy.id == device and binding == proxy.binding then
					return rec.protocol_id
				end
			end
		end
		return nil
	end

	-- [verified: API 22/_32]; renames just the id named (a proxy rename leaves
	-- the protocol driver's own name alone [assumed]).
	function c4:RenameDevice(id, name)
		record("RenameDevice", id, name)
		table.insert(c4.renamed, { id = id, name = name })
		local rec = fake.project.devices[id]
		if rec then rec.name = name end
	end

	-- The Composer name of a device (protocol or proxy id), this one when no
	-- id is given [verified: API 32/_6; hardware]; nil for an unknown id [assumed].
	function c4:GetDeviceDisplayName(id)
		record("GetDeviceDisplayName", id)
		local rec = fake.project.devices[id or c4.device_id]
		return rec and rec.name or nil
	end

	-- The GetDevices entry for a device [verified: API 22/_9 examples 1-3;
	-- hardware: roomId is a number and a driver without proxies has no
	-- proxies key]. Rooms are devices of roomdevice.c4i [assumed].
	local function device_info(rec)
		local room = fake.project.rooms[rec.room_id]
		local out = { deviceName = rec.name, roomId = rec.room_id, roomName = room and room.name or "",
			driverFileName = rec.c4i }
		for _, p in ipairs(proxies_of(rec)) do
			local proxy = fake.project.devices[p.id]
			out.proxies = out.proxies or {}
			out.proxies[p.id] = { driverFileName = proxy.c4i, deviceName = proxy.name }
		end
		if rec.protocol_id then
			local protocol = fake.project.devices[rec.protocol_id]
			out.protocol = { [rec.protocol_id] = { driverFileName = protocol.c4i, deviceName = protocol.name } }
		end
		return out
	end

	local function room_info(id, room)
		return { deviceName = room.name, roomId = id, roomName = room.name, driverFileName = ROOM_C4I }
	end

	-- A location filter names rooms, floors, the building or the site.
	local function in_locations(room_id, locations)
		local room = fake.project.rooms[room_id]
		return locations[room_id] or (room and locations[room.floor_id]) or locations[BUILDING_ID] or locations[SITE_ID]
			or false
	end

	-- C4:GetDevices(tFilter, locationFilter) [verified: API 22/_9; hardware]:
	-- tFilter is nil, {}, { DeviceIds = "22,34" } (proxy or device ids) or
	-- { C4iNames = "a.c4i,b.c4z" }; locationFilter a comma list of location ids.
	function c4:GetDevices(filter, location_filter)
		record("GetDevices", filter, location_filter)
		assert(filter == nil or type(filter) == "table", "C4:GetDevices: tFilter should be a table")
		local ids, names
		for key, value in pairs(filter or {}) do
			if key == "DeviceIds" then
				ids = csv_set(value, "DeviceIds", true)
			elseif key == "C4iNames" then
				names = csv_set(value, "C4iNames")
			else
				error("C4:GetDevices: unknown filter key " .. tostring(key) .. " (DeviceIds or C4iNames) [API 22/_9]")
			end
		end
		local locations = location_filter and csv_set(location_filter, "locationFilter", true)
		local function wanted(id, c4i, room_id)
			if ids and not ids[id] then return false end
			if names and not names[c4i] then return false end
			if locations and not in_locations(room_id, locations) then return false end
			return true
		end
		local out = {}
		for id, rec in pairs(fake.project.devices) do
			if wanted(id, rec.c4i, rec.room_id) then out[id] = device_info(rec) end
		end
		for id, room in pairs(fake.project.rooms) do
			if wanted(id, ROOM_C4I, id) then out[id] = room_info(id, room) end
		end
		return out
	end

	-- Watching another device's variable [verified: API 36_variable/_10, _11]:
	-- RegisterVariableListener(id, var) on a device of the project calls the
	-- driver's OnWatchedVariableChanged(id, var, value) at once ("called
	-- immediately after the listener is successfully set"; synchronously here,
	-- inside the register call, the harder case [assumed]), then at every
	-- fake.set_variable. A device not in the project raises (the API "will fail
	-- if the variable does not exist"; how it fails is [assumed]).
	-- A room of the project is watched the same way [SDK
	-- 36_variable/_12-ListofRoomVariables.md, its example watches 1000 and
	-- 1019 of C4:RoomGetId(); verified on OS 3.4.3: the listener is set
	-- and the first call comes at once with the current value]; an id outside
	-- the room's variables (1000 to 1038) raises.
	-- c4.listeners["id:var"] = true while watched. Unregistering what is not
	-- watched does nothing (the SDK's own example unregisters first [SDK
	-- 36_variable/_10-RegisterVariableListener.md]).
	c4.listeners = {}
	function c4:RegisterVariableListener(id, var)
		record("RegisterVariableListener", id, var)
		if fake.project.rooms[id] and not fake.project.devices[id] then
			assert(is_room_variable(var), "C4:RegisterVariableListener: room " .. tostring(id)
				.. " has no variable " .. tostring(var))
		else
			assert(fake.project.devices[id], "C4:RegisterVariableListener: no device " .. tostring(id))
		end
		c4.listeners[tostring(id) .. ":" .. tostring(var)] = true
		if type(env.OnWatchedVariableChanged) == "function" then
			env.OnWatchedVariableChanged(id, var, fake.variable_value(id, var))
		end
	end

	function c4:UnregisterVariableListener(id, var)
		record("UnregisterVariableListener", id, var)
		c4.listeners[tostring(id) .. ":" .. tostring(var)] = nil
	end

	-- [SDK 36_variable/_10.5-UnRegisterAllVariableListeners.md, from OS 3.3.0.]
	function c4:UnregisterAllVariableListeners()
		record("UnregisterAllVariableListeners")
		for key in pairs(c4.listeners) do c4.listeners[key] = nil end
	end

	-- id -> name of the devices using that driver file [verified: API 25/_4
	-- documents "a table of device ids"; Snap One's common lib reads it as
	-- id -> name and lists rooms with "roomdevice.c4i", as the hardware does].
	-- Empty table when none [assumed].
	-- C4:GetCodeItems(device, event) [verified: API 9_helper/_5.9; hardware,
	-- 2026-11-15, #247]: the programming of that device's event as nested
	-- codeitems; what fake.set_code_items gave, else no items.
	function c4:GetCodeItems(device, event)
		record("GetCodeItems", device, event)
		local rec = fake.project.devices[device]
		local items = rec and rec.code_items and rec.code_items[event]
		if items == nil then
			return { codeitems = {} }
		end
		return items
	end

	function c4:GetDevicesByC4iName(c4i)
		record("GetDevicesByC4iName", c4i)
		local out = {}
		if c4i == ROOM_C4I then
			for id, room in pairs(fake.project.rooms) do out[id] = room.name end
		else
			for id, rec in pairs(fake.project.devices) do
				if rec.c4i == c4i then out[id] = rec.name end
			end
		end
		return out
	end

	-- The project tree, nested: { [siteId] = { name, type = 2, [buildingId] =
	-- { name, type = 3, [floorId] = { name, type = 4, [roomId] = { name,
	-- type = 8 } } } } }; children are the numeric keys of a node and rooms
	-- have none [verified: hardware OS 3.4.2; API 22/_15]. With `location`,
	-- that node under its own id [assumed from the doc's "including itself"].
	function c4:GetProjectHierarchy(location)
		record("GetProjectHierarchy", location)
		local types = fake.location_types
		local nodes = {}   -- id -> node, for the location lookup
		local site = { name = SITE_NAME, type = types.site }
		local building = { name = BUILDING_NAME, type = types.building }
		site[BUILDING_ID] = building
		nodes[SITE_ID], nodes[BUILDING_ID] = site, building
		for id, room in pairs(fake.project.rooms) do
			local floor = nodes[room.floor_id]
			if not floor then
				floor = { name = room.floor_name, type = types.floor }
				nodes[room.floor_id] = floor
				building[room.floor_id] = floor
			end
			local node = { name = room.name, type = types.room }
			nodes[id] = node
			floor[id] = node
		end
		if location == nil then return { [SITE_ID] = site } end
		local id = tonumber(location)
		return nodes[id] and { [id] = nodes[id] } or {}
	end

	-- allowEmptyValues and logCommand are optional (API 32/_19); logCommand
	-- is nil when the caller left it out (Director then logs the message).
	-- The SDK documents no return value, but the controller returns one for
	-- some commands (room_answer above). What it returns here:
	-- c4.send_results[command] when a spec set it (a function is called with
	-- id, command, params and its result returned), else a room's own answer
	-- when the id is a room of the project, else nil. The message is recorded
	-- (c4.sent) and queued for fake.pump() either way.
	function c4:SendToDevice(id, command, params, allow_empty, log_command)
		record("SendToDevice", id, command, params)
		-- The two flags are readable (m.log_command) but not keys of the
		-- message, so specs comparing messages whole are unaffected.
		local message = setmetatable({ id = id, command = command, params = params },
			{ __index = { allow_empty = allow_empty, log_command = log_command } })
		table.insert(c4.sent, message)
		table.insert(c4.outbox, message)
		local result = c4.send_results[command]
		if type(result) == "function" then
			return result(id, command, params)
		elseif result ~= nil then
			return result
		end
		local room = not fake.project.devices[id] and fake.project.rooms[id]
		if room then
			return room_answer(room, command, params)
		end
		return nil
	end

	-- Colour conversions, approximations of the controller's: Kim et al.
	-- for CCT -> xy (1667-25000 K), McCamy for xy -> CCT. Good to a few
	-- percent, which is what specs should assert.
	function c4:ColorCCTtoXY(k)
		k = math.max(1667, math.min(25000, k))
		local x
		if k <= 4000 then
			x = -0.2661239e9 / k ^ 3 - 0.2343589e6 / k ^ 2 + 0.8776956e3 / k + 0.179910
		else
			x = -3.0258469e9 / k ^ 3 + 2.1070379e6 / k ^ 2 + 0.2226347e3 / k + 0.240390
		end
		local y
		if k <= 2222 then
			y = -1.1063814 * x ^ 3 - 1.34811020 * x ^ 2 + 2.18555832 * x - 0.20219683
		elseif k <= 4000 then
			y = -0.9549476 * x ^ 3 - 1.37418593 * x ^ 2 + 2.09137015 * x - 0.16748867
		else
			y = 3.0817580 * x ^ 3 - 5.87338670 * x ^ 2 + 3.75112997 * x - 0.37001483
		end
		return x, y
	end

	function c4:ColorXYtoCCT(x, y)
		local n = (x - 0.3320) / (0.1858 - y)
		return 449 * n ^ 3 + 3525 * n ^ 2 + 6823.3 * n + 5520.33
	end

	function c4:FileSetDir(alias)
		record("FileSetDir", alias)
		assert(c4.dirs[alias], "unknown path alias " .. tostring(alias))
		c4.cwd = alias
		return true
	end

	function c4:FileExists(name)
		return cwd()[name] ~= nil
	end

	function c4:FileOpen(name)
		record("FileOpen", name)
		local dir = cwd()
		if dir[name] == nil then
			dir[name] = ""
		end
		local fh = #c4.handles + 1
		c4.handles[fh] = { dir = dir, name = name, pos = #dir[name] }
		return fh
	end

	function c4:FileSetPos(fh, pos)
		c4.handles[fh].pos = pos
	end

	function c4:FileGetSize(fh)
		local h = c4.handles[fh]
		return #h.dir[h.name]
	end

	function c4:FileRead(fh, count)
		local h = c4.handles[fh]
		local data = h.dir[h.name]:sub(h.pos + 1, h.pos + count)
		h.pos = h.pos + #data
		return data
	end

	function c4:FileWriteString(fh, text)
		local h = c4.handles[fh]
		h.dir[h.name] = h.dir[h.name] .. text
		h.pos = #h.dir[h.name]
		record("FileWriteString", h.name, #text)
		return #text
	end

	function c4:FileClose(fh)
		c4.handles[fh] = nil
	end

	function c4:FileDelete(name)
		record("FileDelete", name)
		cwd()[name] = nil
	end

	function c4:FileList()
		local names = {}
		for name in pairs(cwd()) do names[#names + 1] = name end
		return names
	end

	function c4:JsonEncode(value)
		return json.encode(value)
	end

	-- Invalid JSON answers nil and the message here; with
	-- c4.json_decode_raises = true it raises, as the parameter table of the
	-- SDK's 12_json/_3-JsonDecode says it does (its opening text says nil and
	-- a message: the two disagree, so a driver must survive both).
	function c4:JsonDecode(text)
		local value, _, err = json.decode(text)
		if err then
			if c4.json_decode_raises then
				error(err, 2)
			end
			return nil, err
		end
		return value
	end

	-- Driver variables [verified: API 36/_1 AddVariable, 36/_7 SetVariable]:
	-- one added by name gets the next id from 1001 in the order added and
	-- AddVariable answers true and the id; a name added twice fails (false).
	-- c4.variables[name] = { id, value, type, read_only, hidden };
	-- c4.variable_names lists the names in the order added. SetVariable on a
	-- variable never added raises, to catch a driver that skipped OnDriverInit
	-- [assumed: the controller would only log it].
	c4.variables = {}
	c4.variable_names = {}
	c4.next_variable_id = 1001

	-- [API 22_miscellaneous/_2-AllowExecute.md] recorded only.
	function c4:AllowExecute(allowed)
		record("AllowExecute", allowed)
	end

	function c4:AddVariable(name, value, var_type, read_only, hidden)
		record("AddVariable", name, value, var_type, read_only, hidden)
		if c4.variables[name] then
			return false
		end
		local id = c4.next_variable_id
		c4.next_variable_id = id + 1
		c4.variables[name] = { id = id, value = value, type = var_type, read_only = read_only or false,
			hidden = hidden or false }
		table.insert(c4.variable_names, name)
		return true, id
	end

	function c4:SetVariable(name, value)
		record("SetVariable", name, value)
		local var = assert(c4.variables[name], "C4:SetVariable: no variable " .. tostring(name)
			.. " (AddVariable it in OnDriverInit)")
		var.value = value
	end

	-- C4:FireEventByID(id) [verified: API 7/_4] and C4:FireEvent(name) [SDK
	-- 7_event/_3-FireEvent.md: an event of the driver, by its name].
	-- c4.events_fired lists every event fired, in order: the id or the name
	-- as given. c4.declared_events is the <events> of the loaded driver's
	-- driver.xml (fake.load_driver sets it; nil for install_c4 or a driver
	-- without <events>): while it is set, an event it does not declare raises,
	-- to catch a misspelt name [assumed: the controller would only log it].
	c4.events_fired = {}
	function c4:FireEventByID(id)
		record("FireEventByID", id)
		if c4.declared_events then
			assert(c4.declared_events.ids[tonumber(id)], "C4:FireEventByID: driver.xml declares no event " .. tostring(id))
		end
		table.insert(c4.events_fired, id)
	end

	function c4:FireEvent(name)
		record("FireEvent", name)
		if c4.declared_events then
			assert(c4.declared_events.names[name], "C4:FireEvent: driver.xml declares no event named " .. tostring(name))
		end
		table.insert(c4.events_fired, name)
	end

	-- [verified: API 22/_27]: "2026-10-26T14:02:31.120Z", or with an offset
	-- ("+01:00", "-0500"), answers a UTC date table (no isdst), the epoch
	-- seconds and the microseconds; anything else answers nothing. Without
	-- `strict`, surrounding whitespace is allowed.
	local function days_from_civil(y, m, d)
		y = m <= 2 and y - 1 or y
		local era = math.floor(y / 400)
		local yoe = y - era * 400
		local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1
		local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
		return era * 146097 + doe - 719468
	end

	function c4:ParseIso8601DateTime(text, strict)
		record("ParseIso8601DateTime", text, strict)
		if type(text) ~= "string" then
			return
		end
		local s = strict and text or text:match("^%s*(.-)%s*$")
		local y, mo, d, h, mi, sec, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
		if not y then
			return
		end
		local frac, zone = rest:match("^%.(%d+)(.*)$")
		if not frac then
			frac, zone = "", rest
		end
		local offset
		if zone == "Z" then
			offset = 0
		else
			local sign, oh, om = zone:match("^([%+%-])(%d%d):?(%d%d)$")
			if not sign then
				return
			end
			offset = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "-" and -1 or 1)
		end
		local epoch = days_from_civil(tonumber(y), tonumber(mo), tonumber(d)) * 86400 + tonumber(h) * 3600
			+ tonumber(mi) * 60 + tonumber(sec) - offset
		local t = os.date("!*t", epoch)
		t.isdst = nil
		local micro = frac ~= "" and math.floor(tonumber("0." .. frac) * 1000000 + 0.5) or 0
		return t, epoch, micro
	end

	-- Every recorded call with the given name, in order.
	function c4.calls_to(name)
		local out = {}
		for _, call in ipairs(c4.calls) do
			if call.name == name then
				table.insert(out, call.args)
			end
		end
		return out
	end

	-- The most recent transfer started, or nil.
	function c4.last_transfer()
		return c4.transfers[#c4.transfers]
	end

	-- The transfers started and not over yet, in the order started: neither
	-- finished (OnDone delivered) nor cancelled.
	function c4.open_transfers()
		local out = {}
		for _, t in ipairs(c4.transfers) do
			if not t.finished and not t.cancelled then
				out[#out + 1] = t
			end
		end
		return out
	end

	-- Fire every active timer once, as if its delay had elapsed. Non-repeating
	-- timers are retired; repeating ones stay armed (their next due time moves
	-- on, so a later c4.advance does not fire them at once).
	function c4.fire_timers()
		local due = {}
		for _, timer in ipairs(c4.timers) do
			if timer.active then table.insert(due, timer) end
		end
		for _, timer in ipairs(due) do
			if timer.repeating then
				timer.due = c4.now_ms + timer.delay
			else
				timer.active = false
			end
			timer.callback(timer, 0)
		end
		return #due
	end

	-- Move the clock forward `ms` and fire the timers that fall due on the
	-- way, in due order (the one armed first goes first at the same time),
	-- including those armed by a callback during the advance. During a
	-- callback c4:GetTime() is the time the timer fell due; a repeating timer
	-- falls due again one delay later, and may fire again within the same
	-- advance. A timer a callback cancels does not fire. Errors in a callback
	-- reach the spec, as fire_timers lets them. 100000 firings in one advance
	-- are taken for a runaway and raise.
	function c4.advance(ms)
		assert(type(ms) == "number" and ms >= 0, "c4.advance: milliseconds to move forward, 0 or more")
		local target = c4.now_ms + ms
		for _ = 1, 100000 do
			local next_timer
			for _, timer in ipairs(c4.timers) do
				if timer.active and timer.due <= target and (next_timer == nil or timer.due < next_timer.due) then
					next_timer = timer
				end
			end
			if next_timer == nil then
				c4.now_ms = target
				return
			end
			if next_timer.due > c4.now_ms then
				c4.now_ms = next_timer.due
			end
			if next_timer.repeating then
				next_timer.due = next_timer.due + next_timer.delay
			else
				next_timer.active = false
			end
			next_timer.callback(next_timer, 0)
		end
		error("c4.advance: more than 100000 timers fired in one advance; a repeating timer on a tiny delay?")
	end

	function c4.active_timers()
		local out = {}
		for _, timer in ipairs(c4.timers) do
			if timer.active then table.insert(out, timer) end
		end
		return out
	end

	return c4
end

-- The modules a driver loads from its package: common.* (src/common) and a
-- driver's own directory (src/xbox_series_x/xbox/ loads as xbox.*, the
-- layout of the owner's other drivers). Add a prefix when a driver gets
-- another one.
local DRIVER_MODULE_PREFIXES = { "common%.", "xbox%." }

-- Drop cached driver modules so each load starts clean. common.log is kept so
-- a spec can silence or capture its sink before loading a driver.
local function forget_driver_modules()
	for name in pairs(package.loaded) do
		for _, prefix in ipairs(DRIVER_MODULE_PREFIXES) do
			if name ~= "common.log" and name:match("^" .. prefix) then
				package.loaded[name] = nil
			end
		end
	end
end

-- A driver's Last Action as the owner reads it: the row and its
-- continuation rows "Last Action (2)" … while they are shown, joined with
-- a space (the Hue Bridge driver word-wraps a long result onto them; a
-- driver without them reads as its one row).
function fake.last_action(env)
	local parts = { env.Properties["Last Action"] or "" }
	for i = 2, 6 do
		local name = string.format("Last Action (%d)", i)
		local value = env.Properties[name]
		-- A row with text counts (the driver hides emptied rows a moment later,
		-- so a non-empty row is what the owner reads).
		if value and value ~= "" then
			parts[#parts + 1] = value
		end
	end
	return table.concat(parts, " ")
end

-- Property names and defaults declared in a driver.xml, as Director would
-- present them in Properties (packaged via ./build.sh).
function fake.declared_properties(driver)
	local xml = assert(driver_xml(driver), "no src/" .. driver .. "/driver.xml")
	local props = {}
	for body in xml:gmatch("<property>(.-)</property>") do
		local name = body:match("<name>(.-)</name>")
		props[name] = body:match("<default>(.-)</default>") or ""
	end
	return props
end

-- Each runtime's own project entry, so a stale one can be moved when
-- fake.pair changes the consumer's device id. Weak keys: envs come and go.
local self_registered = setmetatable({}, { __mode = "k" })

-- Drop a runtime's own entry when its device id has moved on (fake.pair
-- gave the consumer its real id) and the entry is still the placeholder.
local function drop_stale_self(env)
	local old = self_registered[env]
	if old and old.id ~= env.C4.device_id and fake.project.devices[old.id] == old.rec then
		remove_device_entry(old.id)
		-- The placeholder's proxy ids go back when they were the last ones
		-- handed out, so the consumer's proxies come next after the provider's
		-- whichever driver loaded first.
		local proxies = proxies_of(old.rec)
		if #proxies > 0 and proxies[#proxies].id + 1 == fake.project.next_proxy_id then
			fake.project.next_proxy_id = proxies[1].id
		end
		self_registered[env] = nil
	end
end

-- Register a runtime's own device in the project, unless something (an
-- AddDevice, a spec) already described that id: then that entry is adopted.
local function register_self(env)
	local c4 = env.C4
	drop_stale_self(env)
	local rec = fake.project.devices[c4.device_id]
		or add_device_entry(c4.device_id, c4.driver_file, nil, c4.room_id)
	self_registered[env] = { id = c4.device_id, rec = rec }
	return rec
end

-- Back to the default room and the loaded runtimes' own devices; rooms play
-- their part of SELECT_VIDEO_DEVICE and ROOM_OFF again (play_room).
function fake.reset_project()
	fake.rooms_follow_commands = true
	fake.project = {
		rooms = { [DEFAULT_ROOM_ID] = { name = DEFAULT_ROOM_NAME, floor_id = DEFAULT_FLOOR_ID,
			floor_name = DEFAULT_FLOOR_NAME } },
		devices = {},
		next_proxy_id = FIRST_PROXY_ID,
	}
	for _, env in ipairs(envs) do register_self(env) end
end
fake.reset_project()

-- A new runtime starts a new harness run: a fresh project with the loaded
-- runtimes' own devices.
local function begin_run(env)
	envs = {}
	fake.reset_project()
	add_env(env)
	register_self(env)
end

-- A fake C4 for module-level specs that don't load a whole driver. Also
-- installs it as the global C4 so the module under test can see it.
-- opts.crypto = true gives it the native crypto calls (fake.install_crypto).
function fake.install_c4(properties, opts)
	local env = { Properties = properties or {} }
	env.C4 = new_c4(env)
	if opts and opts.crypto then fake.install_crypto(env.C4) end
	rawset(_G, "C4", env.C4)
	rawset(_G, "Properties", env.Properties)
	begin_run(env)
	return env.C4, env
end

-- Run `fn` with the globals C4 and Properties pointing at `env`, as they
-- are whenever Director calls into that driver. Needed when a spec holds
-- two loaded drivers: fire a driver's timers or answer its transfers inside
-- fake.as(env, ...), or use the wrapped c4.fire_timers that fake.pair installs.
function fake.as(env, fn, ...)
	local saved_c4, saved_props = rawget(_G, "C4"), rawget(_G, "Properties")
	rawset(_G, "C4", env.C4)
	rawset(_G, "Properties", env.Properties)
	local results = { pcall(fn, ...) }
	rawset(_G, "C4", saved_c4)
	rawset(_G, "Properties", saved_props)
	if not results[1] then
		error(results[2], 0)
	end
	return select(2, unpack(results))
end
as = fake.as

-- Make two loaded drivers see each other: shared bindings, routed
-- SendToDevice, and c4.fire_timers that runs with the right globals. The
-- consumer gets opts.consumer_id, or the provider's next device id. With
-- opts.bind = { provider_binding = 1, consumer_binding = 1, class = "..." }
-- (each binding id defaults to 1) the consumer's binding is bound to the
-- provider's, as Composer or C4:Bind would; without it nothing is bound.
-- Both drivers' devices are registered in the project (an entry AddDevice
-- made is kept). Returns the consumer's device id.
function fake.pair(provider_env, consumer_env, opts)
	opts = opts or {}
	local p, c = provider_env.C4, consumer_env.C4
	c.device_id = opts.consumer_id or p.next_device_id
	if not opts.consumer_id then p.next_device_id = p.next_device_id + 1 end
	c.bindings = p.bindings
	if type(opts.bind) == "table" then
		assert(opts.bind.class, "fake.pair: opts.bind needs the binding's class")
		p:Bind(p.device_id, opts.bind.provider_binding or 1, c.device_id, opts.bind.consumer_binding or 1,
			opts.bind.class)
	end
	-- Placeholders first (the consumer may have sat on the provider's id), then both.
	drop_stale_self(provider_env)
	drop_stale_self(consumer_env)
	for _, env in ipairs({ provider_env, consumer_env }) do
		add_env(env)
		register_self(env)
		if not env.C4.fire_timers_wrapped then
			local orig, orig_advance = env.C4.fire_timers, env.C4.advance
			env.C4.fire_timers = function() return fake.as(env, orig) end
			env.C4.advance = function(ms) return fake.as(env, orig_advance, ms) end
			env.C4.fire_timers_wrapped = true
		end
	end
	return c.device_id
end

-- A room's part when a queued message reaches it, while
-- fake.rooms_follow_commands is true (the default; a spec that plays the
-- room itself sets it false). SELECT_VIDEO_DEVICE { deviceid = ID } and
-- ROOM_OFF change the room's variables in Director's measured order
-- (verified on OS 3.4.3: 1000 and 1002 become the
-- device, then 1010 POWER_STATE "1"; K3: 1010 "0", then 1002 and 1000 "0";
-- the video path 1008 changes too, but its format was not recorded, so the
-- fake leaves it alone]. Only a variable whose value changes is set, and
-- every listener hears each one [assumed: Director tells listeners of
-- changes only]. Other commands change nothing. True when the room took the
-- message.
local function play_room(m)
	local changes
	if m.command == "SELECT_VIDEO_DEVICE" then
		local device = m.params and tonumber(m.params.deviceid)
		if not device then return true end
		changes = { { 1000, tostring(device) }, { 1002, tostring(device) }, { 1010, "1" } }
	elseif m.command == "ROOM_OFF" then
		changes = { { 1010, "0" }, { 1002, "0" }, { 1000, "0" } }
	elseif m.command == "SET_VOLUME_LEVEL" then
		local lvl = m.params and tonumber(m.params.LEVEL or m.params.level)
		if lvl then
			lvl = math.max(0, math.min(100, math.floor(lvl)))
			changes = { { 1011, tostring(lvl) }, { 1012, "0" } }
		else
			return true
		end
	elseif m.command == "PULSE_VOL_UP" then
		local cur = tonumber(fake.variable_value(m.id, 1011)) or 0
		changes = { { 1011, tostring(math.min(100, cur + 1)) } }
	elseif m.command == "PULSE_VOL_DOWN" then
		local cur = tonumber(fake.variable_value(m.id, 1011)) or 0
		changes = { { 1011, tostring(math.max(0, cur - 1)) } }
	elseif m.command == "MUTE_TOGGLE" then
		local muted = fake.variable_value(m.id, 1012) == "1"
		changes = { { 1012, muted and "0" or "1" } }
	else
		return true
	end
	for _, change in ipairs(changes) do
		if fake.variable_value(m.id, change[1]) ~= change[2] then
			fake.set_variable(m.id, change[1], change[2])
		end
	end
	return true
end

-- At most MAX_DELIVERIES messages are delivered in one fake.pump (or one
-- delete): more are taken for a loop between drivers, or a driver and a
-- room, answering each other, and raise. A loop between the stock driver and
-- ours is a bug (CLAUDE.md, "Edge cases before automation").
local MAX_DELIVERIES = 10000

-- Deliver the queued SendToDevice messages of one runtime (fake.pump's loop body).
local function drain_outbox(env, budget)
	budget = budget or { left = MAX_DELIVERIES }
	local delivered = 0
	local outbox = env.C4.outbox
	while #outbox > 0 do
		budget.left = budget.left - 1
		if budget.left < 0 then
			error("fake.pump: more than " .. MAX_DELIVERIES .. " messages delivered at once; drivers (or a driver"
				.. " and a room) answering each other in a loop?", 0)
		end
		local m = table.remove(outbox, 1)
		local target = env_for(m.id)
		if target and type(target.ExecuteCommand) == "function" then
			local params = {}
			for k, v in pairs(m.params or {}) do params[k] = tostring(v) end
			fake.as(target, target.ExecuteCommand, m.command, params)
			delivered = delivered + 1
		elseif not target and not fake.project.devices[m.id] and fake.project.rooms[m.id]
				and fake.rooms_follow_commands and play_room(m) then
			delivered = delivered + 1
		end
	end
	return delivered
end

-- Deliver queued SendToDevice messages between paired drivers through the
-- receiver's ExecuteCommand, with every param value stringified as Director
-- hands them over. Repeats until nothing is queued. Returns the count.
-- Messages to a room of the project play the room's part (play_room
-- above); MAX_DELIVERIES caps one pump.
function fake.pump()
	local delivered = 0
	local progress = true
	local budget = { left = MAX_DELIVERIES }
	while progress do
		progress = false
		for _, env in ipairs(envs) do
			local n = drain_outbox(env, budget)
			if n > 0 then
				delivered = delivered + n
				progress = true
			end
		end
	end
	return delivered
end

-- Load a driver.lua into a fresh environment, the way Director would.
-- `driver` is a directory under src/ ("xbox_series_x"); `properties`
-- overrides the defaults from driver.xml; opts.device_id sets
-- C4:GetDeviceID(); opts.crypto = true gives it the native crypto calls
-- (fake.install_crypto). Returns the environment (driver globals) and the
-- fake C4.
function fake.load_driver(driver, properties, opts)
	forget_driver_modules()

	local env = setmetatable({}, { __index = _G })
	env.Properties = fake.declared_properties(driver)
	for k, v in pairs(properties or {}) do
		assert(env.Properties[k], "property not declared in driver.xml: " .. k)
		env.Properties[k] = v
	end
	env.C4 = new_c4(env)
	env.C4.driver_file = driver .. ".c4z"
	env.C4.declared_events = fake.declared_events(driver_xml(driver))
	if opts and opts.device_id then env.C4.device_id = opts.device_id end
	if opts and opts.crypto then fake.install_crypto(env.C4) end
	env._G = env
	begin_run(env)

	-- Modules loaded with require() resolve globals through the real _G, so
	-- point C4 and Properties there too, as on the controller.
	rawset(_G, "C4", env.C4)
	rawset(_G, "Properties", env.Properties)

	local chunk = assert(loadfile("src/" .. driver .. "/driver.lua"))
	setfenv(chunk, env)
	chunk()

	return env, env.C4
end

-- Project helpers (what the dealer does in Composer) ------------------------

function fake.add_room(id, name, floor_id, floor_name)
	assert(not fake.project.rooms[id], "fake.add_room: room " .. tostring(id) .. " exists")
	local room = { name = name, floor_id = floor_id or DEFAULT_FLOOR_ID,
		floor_name = floor_name or (floor_id and ("Floor " .. tostring(floor_id))) or DEFAULT_FLOOR_NAME }
	fake.project.rooms[id] = room
	return room
end

function fake.rename_room(id, name)
	local room = assert(fake.project.rooms[id], "fake.rename_room: unknown room " .. tostring(id))
	room.name = name
end

-- Composer asks to move the devices out first; the fake insists on it.
function fake.delete_room(id)
	assert(fake.project.rooms[id], "fake.delete_room: unknown room " .. tostring(id))
	for device_id, rec in pairs(fake.project.devices) do
		assert(rec.room_id ~= id, "fake.delete_room: room " .. tostring(id) .. " still holds device " .. tostring(device_id))
	end
	fake.project.rooms[id] = nil
end

-- A light of another driver, as a light_v2 proxy device in a room (the
-- default room unless given), its Light State (variable 1000) "0". Returns
-- its id.
function fake.add_light(name, room_id)
	local id = fake.project.next_proxy_id
	fake.project.next_proxy_id = id + 1
	fake.project.devices[id] = { name = name, room_id = room_id or DEFAULT_ROOM_ID, c4i = "light_v2.c4i",
		driver_name = name, variables = { [1000] = "0" } }
	return id
end

-- The programming of a device's event, as C4:GetCodeItems returns it (#247).
function fake.set_code_items(id, event, items)
	local rec = assert(fake.project.devices[id], "fake.set_code_items: no device " .. tostring(id))
	rec.code_items = rec.code_items or {}
	rec.code_items[event] = items
end

-- A device or room variable's value as Director would report it: what
-- fake.set_variable (or a spec, in rec.variables) set, else "0" for a
-- light_v2 proxy's Light State (1000), else a room's default (the
-- ROOM_VARIABLE_DEFAULTS of a room that is off), else "". A device id wins
-- over a room of the same id.
function fake.variable_value(id, var)
	local rec = fake.project.devices[id]
	local room = not rec and fake.project.rooms[id]
	local vars = (rec or room or {}).variables
	local key = tonumber(var) or var
	if vars and vars[key] ~= nil then
		return vars[key]
	end
	if rec and rec.c4i == "light_v2.c4i" and var == 1000 then
		return "0"
	end
	if room and is_room_variable(var) then
		return ROOM_VARIABLE_DEFAULTS[tonumber(var)] or ""
	end
	return ""
end

-- Change a device's or a room's variable; every loaded driver watching it
-- hears OnWatchedVariableChanged(id, var, value), with its globals in place.
-- The value is kept and delivered as a string, as Director hands it over
-- [SDK 36_variable/_9-OnWatchedVariableChanged.md: strValue]. A room has the
-- variables 1000 to 1038 only.
function fake.set_variable(id, var, value)
	local rec = fake.project.devices[id]
	if not rec then
		rec = assert(fake.project.rooms[id], "fake.set_variable: unknown device or room " .. tostring(id))
		assert(is_room_variable(var), "fake.set_variable: room " .. tostring(id) .. " has no variable " .. tostring(var))
	end
	value = tostring(value)
	rec.variables = rec.variables or {}
	rec.variables[tonumber(var) or var] = value
	for _, env in ipairs(envs) do
		local c4 = env.C4
		if not c4.removed and c4.listeners and c4.listeners[tostring(id) .. ":" .. tostring(var)]
			and type(env.OnWatchedVariableChanged) == "function" then
			as(env, env.OnWatchedVariableChanged, id, tonumber(var) or var, value)
		end
	end
end

-- Move a device (by its protocol or proxy id) and its other half to a room.
function fake.move_device(id, room_id)
	assert(fake.project.rooms[room_id], "fake.move_device: unknown room " .. tostring(room_id))
	local protocol_id = protocol_id_of(id)
	local rec = assert(fake.project.devices[protocol_id], "fake.move_device: unknown device " .. tostring(id))
	rec.room_id = room_id
	for _, proxy in ipairs(proxies_of(rec)) do
		fake.project.devices[proxy.id].room_id = room_id
	end
end

-- Delete a device (by its protocol or proxy id) as Composer would; see the
-- file header for the sequence. Returns the removed project entry.
function fake.delete_device(id)
	local protocol_id = protocol_id_of(id)
	local rec = assert(fake.project.devices[protocol_id], "fake.delete_device: unknown device " .. tostring(id))
	local env = env_for(protocol_id)
	if env then
		fake.as(env, function()
			if type(env.OnDriverRemovedFromProject) == "function" then env.OnDriverRemovedFromProject() end
			if type(env.OnDriverDestroyed) == "function" then env.OnDriverDestroyed("DIT_LOADED") end
		end)
		for _, timer in ipairs(env.C4.timers) do timer.active = false end
		drain_outbox(env)
		env.C4.removed = true
	end

	-- Every binding touching the device or its proxy, in every loaded
	-- runtime's table (paired runtimes share one).
	local mine = { [protocol_id] = true }
	for _, proxy in ipairs(proxies_of(rec)) do
		mine[proxy.id] = true
	end
	local seen = {}
	local tables = {}
	for _, e in ipairs(envs) do
		if not seen[e.C4.bindings] then
			seen[e.C4.bindings] = true
			table.insert(tables, e.C4.bindings)
		end
	end
	for _, bindings in ipairs(tables) do
		for i = #bindings, 1, -1 do
			local b = bindings[i]
			if mine[b.provider] or mine[b.consumer] then
				table.remove(bindings, i)
				if mine[b.provider] then
					deliver_binding_changed(env_for(b.consumer), b.consumer_binding, b.class, false,
						b.provider, b.provider_binding)
				else
					deliver_binding_changed(env_for(b.provider), b.provider_binding, b.class, false,
						b.consumer, b.consumer_binding)
				end
			end
		end
	end

	remove_device_entry(protocol_id)
	return rec
end

-- Call a driver's CUSTOM_SELECT list function (a global of its env) with
-- its globals in place and return what it returns.
function fake.custom_select(env, fn_name, ...)
	local fn = env[fn_name]
	assert(type(fn) == "function", "fake.custom_select: " .. tostring(fn_name) .. " is not a function of that driver")
	return fake.as(env, fn, ...)
end

-- The proxy device (the id GetBoundConsumerDevices reports) on one of a
-- loaded driver's proxy bindings, e.g. 5001 for a driver's first proxy; the
-- first-declared proxy when no binding is given; nil when there is none.
function fake.proxy_id(env, binding)
	local proxies = proxies_of(fake.project.devices[env.C4.device_id])
	if binding == nil then
		return proxies[1] and proxies[1].id or nil
	end
	for _, proxy in ipairs(proxies) do
		if proxy.binding == tonumber(binding) then
			return proxy.id
		end
	end
	return nil
end

-- A keypad button bound to one of the driver's Button Link connections, as
-- Composer's drag in Connections makes it: the driver is the provider on
-- `link` (200, 300, ...), the keypad (a device this harness does not run, so
-- `keypad_id` is any id) the consumer on `keypad_binding`, class BUTTON_LINK.
-- Only the driver hears of it, OnBindingChanged(link, "BUTTON_LINK", true,
-- keypad_id, keypad_binding), and GetBoundConsumerDevices(driver, link) lists
-- the keypad. Its name for GetDeviceDisplayName is the spec's to give:
-- fake.project.devices[keypad_id] = { name = "Example Keypad", room_id = 7,
-- c4i = "keypad.c4i", driver_name = "Example Keypad" }; without an entry the
-- lookups answer nil (the name) and "Device N" (the bound-device lookups).
function fake.link_keypad(env, link, keypad_id, keypad_binding)
	assert(link ~= nil and keypad_id ~= nil and keypad_binding ~= nil,
		"fake.link_keypad(env, link, keypad_id, keypad_binding)")
	local c4 = env.C4
	table.insert(c4.bindings, { provider = c4.device_id, provider_binding = link, consumer = keypad_id,
		consumer_binding = keypad_binding, class = "BUTTON_LINK" })
	deliver_binding_changed(env, link, "BUTTON_LINK", true, keypad_id, keypad_binding)
end

-- The mirror of link_keypad: the keypad's button disconnected from the link
-- (any of the keypad's bindings when `keypad_binding` is left out). The driver
-- alone hears OnBindingChanged(link, "BUTTON_LINK", false, keypad_id,
-- keypad_binding) once per binding removed; a keypad that was not linked says
-- nothing.
function fake.unlink_keypad(env, link, keypad_id, keypad_binding)
	assert(link ~= nil and keypad_id ~= nil, "fake.unlink_keypad(env, link, keypad_id [, keypad_binding])")
	local c4 = env.C4
	local removed = {}
	for i = #c4.bindings, 1, -1 do
		local b = c4.bindings[i]
		if b.provider == c4.device_id and b.provider_binding == link and b.consumer == keypad_id
				and (keypad_binding == nil or b.consumer_binding == keypad_binding) then
			table.remove(c4.bindings, i)
			table.insert(removed, 1, b)
		end
	end
	for _, b in ipairs(removed) do
		deliver_binding_changed(env, link, b.class, false, b.consumer, b.consumer_binding)
	end
end

-- Data arriving on a network binding the driver connected (C4:NetConnect):
-- the driver's ReceivedFromNetwork(binding, port, data, from), with its own
-- globals in place; `from` is the sender's address, which Director passes
-- from OS 4.0.0 [SDK 32_serial_network_device/_15-ReceivedFromNetwork]. A
-- driver without that entry point hears nothing, as on the controller.
function fake.network_receive(env, binding, port, data, from)
	if type(env.ReceivedFromNetwork) == "function" then
		as(env, env.ReceivedFromNetwork, binding, port, data, from)
	end
end

return fake
