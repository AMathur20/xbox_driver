-- SmartGlass protocol layer (UDP 5050 binary wire protocol + P-256 ECDH / SHA-512 / AES-128-CBC /
-- HMAC-SHA256). Pure Lua 5.1: zero C4 calls, no sockets, no timers, no global state.
--
-- Derived in part from corytron/c4-xbox-driver (Apache-2.0) and OpenXbox protocol specifications.
-- Modified to add PowerOff, TitleLaunch, MediaCommand Seek, full MediaState, SystemText* messages,
-- ActiveSurfaceChange, PowerOn (0xDD02), discovery auth flags, bounded fragment reassembly,
-- unauthenticated header-only packet flagging, and injectable crypto backend support.
--
-- 64-BIT VALUES ARE 8-BYTE BIG-ENDIAN STRINGS (never Lua numbers, since LuaJIT/5.1 doubles keep
-- only 53 bits of integer precision). Helpers: sg.u64(n), sg.u64_num(s), sg.u64_ticks_to_sec(s),
-- sg.same_channel(a, b), sg.CHANNEL_CORE, sg.CHANNEL_ACK.

local ok_ssl, openssl = pcall(require, "openssl")
if not ok_ssl then openssl = nil end

local sg = {}

local char, byte, sub, concat = string.char, string.byte, string.sub, table.concat
local floor = math.floor

------------------------------------------------------------------------------------------------
-- Constants
------------------------------------------------------------------------------------------------

local function unhex(h)
	return (h:gsub("%x%x", function(x) return char(tonumber(x, 16)) end))
end

sg.CHANNEL_CORE = string.rep("\0", 8)
sg.CHANNEL_ACK = "\16\0\0\0\0\0\0\0" -- 0x1000000000000000, the channel the console acks on

sg.BUTTONS = {
	Clear = 0,
	Enroll = 1,
	Nexu = 2,
	Menu = 4,
	View = 8,
	PadA = 16,
	PadB = 32,
	PadX = 64,
	PadY = 128,
	DPadUp = 256,
	DPadDown = 512,
	DPadLeft = 1024,
	DPadRight = 2048,
	LeftShoulder = 4096,
	RightShoulder = 8192,
	LeftThumbstick = 16384,
	RightThumbstick = 32768,
}

-- 16-byte service UUIDs (big-endian text order). SystemBroadcast is deliberately absent:
-- opening it on Series X holds/drops gamepad input and wedges new connects for minutes.
sg.SERVICES = {
	SystemInput = unhex("fa20b8ca66fb46e0adb60b978a59d35f"),
	SystemInputTVRemote = unhex("d451e3b360bb4c71b3dbf994b1aca3a7"),
	SystemMedia = unhex("48a9ca24eb6d4e128c43d57469edd3cd"),
	SystemText = unhex("7af3e6a2488b40cba93179c04b7da3a0"),
}

sg.MSG_TYPES = {
	Null = 0x0,
	Ack = 0x1,
	Group = 0x2,
	LocalJoin = 0x3,
	StopActivity = 0x5,
	AuxilaryStream = 0x19,
	ActiveSurfaceChange = 0x1a,
	Navigate = 0x1b,
	Json = 0x1c,
	Tunnel = 0x1d,
	ConsoleStatus = 0x1e,
	TitleTextConfiguration = 0x1f,
	TitleTextInput = 0x20,
	TitleTextSelection = 0x21,
	MirroringRequest = 0x22,
	TitleLaunch = 0x23,
	StartChannelRequest = 0x26,
	StartChannelResponse = 0x27,
	StopChannel = 0x28,
	System = 0x29,
	Disconnect = 0x2a,
	TitleTouch = 0x2e,
	Accelerometer = 0x2f,
	Gyrometer = 0x30,
	Inclinometer = 0x31,
	Compass = 0x32,
	Orientation = 0x33,
	PairedIdentityStateChanged = 0x36,
	Unsnap = 0x37,
	GameDvrRecord = 0x38,
	PowerOff = 0x39,
	MediaControllerRemoved = 0xf00,
	MediaCommand = 0xf01,
	MediaCommandResult = 0xf02,
	MediaState = 0xf03,
	Gamepad = 0xf0a,
	SystemTextConfiguration = 0xf2b,
	SystemTextInput = 0xf2c,
	SystemTouch = 0xf2e,
	SystemTextAck = 0xf34,
	SystemTextDone = 0xf35,
}
local TYPE_NAMES = {}
for name, n in pairs(sg.MSG_TYPES) do TYPE_NAMES[n] = name end

-- Media control commands (SystemMedia channel).
sg.MEDIA = {
	Play = 0x2,
	Pause = 0x4,
	PlayPauseToggle = 0x8,
	Stop = 0x10,
	Record = 0x20,
	NextTrack = 0x40,
	PreviousTrack = 0x80,
	FastForward = 0x100,
	Rewind = 0x200,
	ChannelUp = 0x400,
	ChannelDown = 0x800,
	Back = 0x1000,
	View = 0x2000,
	Menu = 0x4000,
	Seek = 0x8000,
}

-- The LocalJoin sent by the official Android SmartGlass app.
sg.ANDROID_JOIN = {
	device_type = 8,
	native_width = 600,
	native_height = 1024,
	dpi_x = 160,
	dpi_y = 160,
	device_capabilities = string.rep("\255", 8),
	client_version = 160916000,
	os_major_version = 22,
	os_minor_version = 0,
	display_name = "com.microsoft.xboxone.smartglass.beta",
}

-- Fragment reassembly safety bounds.
sg.MAX_FRAG_SPAN = 64
sg.MAX_FRAG_ENTRIES = 128
sg.FRAG_TTL = 15

local PKT_CONNECT_REQUEST = 0xCC00
local PKT_CONNECT_RESPONSE = 0xCC01
local PKT_DISCOVERY_RESPONSE = 0xDD01
local PKT_POWER_ON = 0xDD02
local PKT_MESSAGE = 0xD00D
local MSG_HEADER_LEN = 26
local MAC_LEN = 32

-- Fixed salts of the hardware-verified SmartGlass KDF: SALT_PRE .. secret .. SALT_POST -> SHA-512.
local SALT_PRE = unhex("D637F1AAE2F0418C")
local SALT_POST = unhex("A8F81A574E228AB7")
-- DER prefix wrapping a raw 65-byte uncompressed P-256 point into SubjectPublicKeyInfo.
local SPKI_PREFIX = unhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
local ZERO16 = string.rep("\0", 16)

-- Optional injectable crypto backend for unit tests.
function sg.set_crypto_backend(backend)
	openssl = backend
end

------------------------------------------------------------------------------------------------
-- Packing & Reading (Lua 5.1 arithmetic only; errors thrown at level 0 and caught publicly)
------------------------------------------------------------------------------------------------

local function uint(n, max, what)
	if type(n) ~= "number" or n ~= n or n < 0 or n > max or n ~= floor(n) then
		error("bad " .. what .. ": " .. tostring(n), 0)
	end
	return n
end

local function u16(n)
	uint(n, 65535, "u16")
	return char(floor(n / 256), n % 256)
end

local function u32(n)
	uint(n, 4294967295, "u32")
	return char(floor(n / 16777216) % 256, floor(n / 65536) % 256, floor(n / 256) % 256, n % 256)
end

local function i32(n)
	if type(n) ~= "number" or n ~= n or n < -2147483648 or n > 2147483647 or n ~= floor(n) then
		error("bad i32: " .. tostring(n), 0)
	end
	if n < 0 then n = n + 4294967296 end
	return u32(n)
end

-- 64-bit: a number up to 2^53 becomes 8 bytes; an 8-byte string passes through.
function sg.u64(n)
	if type(n) == "string" then
		if #n ~= 8 then error("bad u64 string", 0) end
		return n
	end
	uint(n, 9007199254740992, "u64")
	return u32(floor(n / 4294967296)) .. u32(n % 4294967296)
end
local u64 = sg.u64

-- 8-byte string -> number, or nil when it does not fit a double exactly.
function sg.u64_num(s)
	if type(s) ~= "string" or #s ~= 8 then return nil end
	local hi = byte(s, 1) * 16777216 + byte(s, 2) * 65536 + byte(s, 3) * 256 + byte(s, 4)
	local lo = byte(s, 5) * 16777216 + byte(s, 6) * 65536 + byte(s, 7) * 256 + byte(s, 8)
	if hi >= 2097152 then return nil end
	return hi * 4294967296 + lo
end

-- Convert 8-byte big-endian 100ns tick count to seconds accurately even above 2^32.
function sg.u64_ticks_to_sec(s)
	if type(s) == "number" then
		if s ~= s or s < 0 then return 0 end
		return s / 10000000
	end
	if type(s) ~= "string" or #s ~= 8 then return 0 end
	local hi = byte(s, 1) * 16777216 + byte(s, 2) * 65536 + byte(s, 3) * 256 + byte(s, 4)
	local lo = byte(s, 5) * 16777216 + byte(s, 6) * 65536 + byte(s, 7) * 256 + byte(s, 8)
	return (hi * 4294967296 + lo) / 10000000
end

-- Channels compare equal whether given as an 8-byte string or a number.
function sg.same_channel(a, b)
	local ok, x = pcall(u64, a)
	local ok2, y = pcall(u64, b)
	return ok and ok2 and x == y
end

local function sgstr(s)
	s = s or ""
	return u16(#s) .. s .. "\0"
end

-- Round to nearest, ties to even (IEEE-754 binary32 rounding).
local function rne(v)
	local f = floor(v)
	local d = v - f
	if d > 0.5 or (d == 0.5 and f % 2 == 1) then f = f + 1 end
	return f
end

-- Big-endian IEEE-754 binary32 of a Lua number.
local function f32(x)
	if type(x) ~= "number" then error("bad float: " .. tostring(x), 0) end
	if x ~= x then return u32(0x7FC00000) end
	local sign = 0
	if x < 0 or (x == 0 and 1 / x < 0) then sign = 2147483648; x = -x end
	if x == math.huge then return u32(sign + 0x7F800000) end
	if x == 0 then return u32(sign) end
	local m, e = math.frexp(x)
	local be = e + 126
	if be <= 0 then
		return u32(sign + rne(x * 2 ^ 149))
	end
	local frac = rne((m * 2 - 1) * 8388608)
	if frac >= 8388608 then frac = 0; be = be + 1 end
	if be >= 255 then return u32(sign + 0x7F800000) end
	return u32(sign + be * 8388608 + frac)
end

local function unf32(bits)
	local sign = bits >= 2147483648
	local e = floor(bits / 8388608) % 256
	local frac = bits % 8388608
	local v
	if e == 255 then
		v = frac == 0 and math.huge or 0 / 0
	elseif e == 0 then
		v = frac * 2 ^ -149
	else
		v = math.ldexp(1 + frac / 8388608, e - 127)
	end
	if sign then v = -v end
	return v
end

local function need(s, p, n)
	if p + n - 1 > #s then error("truncated", 0) end
end

local function r16(s, p)
	need(s, p, 2)
	return byte(s, p) * 256 + byte(s, p + 1), p + 2
end

local function r32(s, p)
	need(s, p, 4)
	local a, b, c, d = byte(s, p, p + 3)
	return a * 16777216 + b * 65536 + c * 256 + d, p + 4
end

local function ri32(s, p)
	local v
	v, p = r32(s, p)
	if v >= 2147483648 then v = v - 4294967296 end
	return v, p
end

local function rbytes(s, p, n)
	need(s, p, n)
	return sub(s, p, p + n - 1), p + n
end

local function rsgstr(s, p)
	local n
	n, p = r16(s, p)
	local v
	v, p = rbytes(s, p, n)
	need(s, p, 1) -- NUL terminator
	return v, p + 1
end

local function rf32(s, p)
	local bits
	bits, p = r32(s, p)
	return unf32(bits), p
end

local function rlist(s, p)
	local n
	n, p = r32(s, p)
	if n > #s then error("truncated", 0) end
	local list = {}
	for i = 1, n do list[i], p = r32(s, p) end
	return list, p
end

local function wlist(list)
	list = list or {}
	local parts = { u32(#list) }
	for i = 1, #list do parts[#parts + 1] = u32(list[i]) end
	return concat(parts)
end

local function uuid16(v, what)
	if type(v) ~= "string" or #v ~= 16 then error("bad " .. what .. " (need 16 bytes)", 0) end
	return v
end

------------------------------------------------------------------------------------------------
-- Message bodies: ENC builds the payload, DEC parses it.
------------------------------------------------------------------------------------------------

local ENC, DEC = {}, {}

ENC.Ack = function(b)
	return u32(b.low_watermark or 0) .. wlist(b.processed_list) .. wlist(b.rejected_list)
end
DEC.Ack = function(s, p)
	local b = {}
	b.low_watermark, p = r32(s, p)
	b.processed_list, p = rlist(s, p)
	b.rejected_list, p = rlist(s, p)
	return b
end

ENC.LocalJoin = function(b)
	return u16(b.device_type) .. u16(b.native_width) .. u16(b.native_height) .. u16(b.dpi_x) .. u16(b.dpi_y)
		.. u64(b.device_capabilities or string.rep("\255", 8)) .. u32(b.client_version)
		.. u32(b.os_major_version) .. u32(b.os_minor_version) .. sgstr(b.display_name)
end
DEC.LocalJoin = function(s, p)
	local b = {}
	b.device_type, p = r16(s, p)
	b.native_width, p = r16(s, p)
	b.native_height, p = r16(s, p)
	b.dpi_x, p = r16(s, p)
	b.dpi_y, p = r16(s, p)
	b.device_capabilities, p = rbytes(s, p, 8)
	b.client_version, p = r32(s, p)
	b.os_major_version, p = r32(s, p)
	b.os_minor_version, p = r32(s, p)
	b.display_name, p = rsgstr(s, p)
	return b
end

ENC.StartChannelRequest = function(b)
	return u32(b.channel_request_id) .. u32(b.title_id or 0) .. uuid16(b.service, "service")
		.. u32(b.activity_id or 0)
end
DEC.StartChannelRequest = function(s, p)
	local b = {}
	b.channel_request_id, p = r32(s, p)
	b.title_id, p = r32(s, p)
	b.service, p = rbytes(s, p, 16)
	b.activity_id, p = r32(s, p)
	return b
end

ENC.StartChannelResponse = function(b)
	return u32(b.channel_request_id) .. u64(b.target_channel_id) .. u32(b.result or 0)
end
DEC.StartChannelResponse = function(s, p)
	local b = {}
	b.channel_request_id, p = r32(s, p)
	b.target_channel_id, p = rbytes(s, p, 8)
	b.result, p = r32(s, p)
	return b
end

ENC.Disconnect = function(b)
	return u32(b.reason or 0) .. u32(b.error_code or 0)
end
DEC.Disconnect = function(s, p)
	local b = {}
	b.reason, p = r32(s, p)
	b.error_code, p = r32(s, p)
	return b
end

ENC.PowerOff = function(b)
	return sgstr(b.live_id)
end
DEC.PowerOff = function(s, p)
	local b = {}
	b.live_id, p = rsgstr(s, p)
	return b
end

ENC.TitleLaunch = function(b)
	return u16(b.location or 0) .. sgstr(b.uri)
end
DEC.TitleLaunch = function(s, p)
	local b = {}
	b.location, p = r16(s, p)
	b.uri, p = rsgstr(s, p)
	return b
end

ENC.ActiveSurfaceChange = function(b)
	return u16(b.surface_type or 0)
		.. u16(b.server_tcp_port or 0)
		.. u16(b.server_udp_port or 0)
		.. uuid16(b.session_id or ZERO16, "session_id")
		.. u16(b.render_width or 0)
		.. u16(b.render_height or 0)
		.. (b.master_session_key or "")
end
DEC.ActiveSurfaceChange = function(s, p)
	local b = {}
	b.surface_type, p = r16(s, p)
	if p + 23 <= #s then
		b.server_tcp_port, p = r16(s, p)
		b.server_udp_port, p = r16(s, p)
		b.session_id, p = rbytes(s, p, 16)
		b.render_width, p = r16(s, p)
		b.render_height, p = r16(s, p)
		b.master_session_key = sub(s, p)
	else
		b.raw = s
	end
	return b
end

ENC.ConsoleStatus = function(b)
	local titles = b.active_titles or {}
	local parts = {
		u32(b.live_tv_provider or 0),
		u32(b.major_version or 0),
		u32(b.minor_version or 0),
		u32(b.build_number or 0),
		sgstr(b.locale),
		u16(#titles),
	}
	for _, t in ipairs(titles) do
		parts[#parts + 1] = u32(t.title_id)
			.. u16((t.has_focus and 32768 or 0) + (t.title_location or 0))
			.. uuid16(t.product_id or ZERO16, "product_id")
			.. uuid16(t.sandbox_id or ZERO16, "sandbox_id")
			.. sgstr(t.aum)
	end
	return concat(parts)
end
DEC.ConsoleStatus = function(s, p)
	local b = {}
	b.live_tv_provider, p = r32(s, p)
	b.major_version, p = r32(s, p)
	b.minor_version, p = r32(s, p)
	b.build_number, p = r32(s, p)
	b.locale, p = rsgstr(s, p)
	local n
	n, p = r16(s, p)
	if n > #s then error("truncated", 0) end
	b.active_titles = {}
	for i = 1, n do
		local t = {}
		t.title_id, p = r32(s, p)
		local disp
		disp, p = r16(s, p)
		t.has_focus = disp >= 32768
		t.title_location = disp % 32768
		t.product_id, p = rbytes(s, p, 16)
		t.sandbox_id, p = rbytes(s, p, 16)
		t.aum, p = rsgstr(s, p)
		b.active_titles[i] = t
	end
	return b
end

local PAD_AXES = {
	"left_trigger",
	"right_trigger",
	"left_thumbstick_x",
	"left_thumbstick_y",
	"right_thumbstick_x",
	"right_thumbstick_y",
}
ENC.Gamepad = function(b)
	local parts = { u64(b.timestamp or 0), u16(b.buttons or 0) }
	for i, k in ipairs(PAD_AXES) do parts[2 + i] = f32(b[k] or 0) end
	return concat(parts)
end
DEC.Gamepad = function(s, p)
	local b = {}
	b.timestamp, p = rbytes(s, p, 8)
	b.buttons, p = r16(s, p)
	for _, k in ipairs(PAD_AXES) do b[k], p = rf32(s, p) end
	return b
end

ENC.MediaCommand = function(b)
	local out = u64(b.request_id or 0) .. u32(b.title_id) .. u32(b.command)
	if b.command == sg.MEDIA.Seek then
		out = out .. u64(b.seek_position or 0)
	end
	return out
end
DEC.MediaCommand = function(s, p)
	local b = {}
	b.request_id, p = rbytes(s, p, 8)
	b.title_id, p = r32(s, p)
	b.command, p = r32(s, p)
	if b.command == sg.MEDIA.Seek and p + 7 <= #s then
		b.seek_position, p = rbytes(s, p, 8)
	end
	return b
end

ENC.MediaState = function(b)
	local meta = b.metadata or {}
	local parts = {
		u32(b.title_id or 0),
		sgstr(b.aum),
		sgstr(b.asset_id),
		u16(b.media_type or 0),
		u16(b.sound_level or 0),
		u32(b.enabled_commands or 0),
		u16(b.playback_status or 0),
		f32(b.rate or 0),
		u64(b.position or 0),
		u64(b.media_start or 0),
		u64(b.media_end or 0),
		u64(b.min_seek or 0),
		u64(b.max_seek or 0),
		u16(#meta),
	}
	for _, entry in ipairs(meta) do
		parts[#parts + 1] = sgstr(entry.name) .. sgstr(entry.value)
	end
	return concat(parts)
end
DEC.MediaState = function(s, p)
	local b = {}
	b.title_id, p = r32(s, p)
	b.aum, p = rsgstr(s, p)
	b.asset_id, p = rsgstr(s, p)
	b.media_type, p = r16(s, p)
	b.sound_level, p = r16(s, p)
	b.enabled_commands, p = r32(s, p)
	b.playback_status, p = r16(s, p)
	b.rate, p = rf32(s, p)
	b.position, p = rbytes(s, p, 8)
	b.media_start, p = rbytes(s, p, 8)
	b.media_end, p = rbytes(s, p, 8)
	b.min_seek, p = rbytes(s, p, 8)
	b.max_seek, p = rbytes(s, p, 8)
	local n
	n, p = r16(s, p)
	if n > #s then error("truncated", 0) end
	b.metadata = {}
	for i = 1, n do
		local name, val
		name, p = rsgstr(s, p)
		val, p = rsgstr(s, p)
		b.metadata[i] = { name = name, value = val }
	end
	return b
end

ENC.SystemTextConfiguration = function(b)
	return u64(b.text_session_id or 0)
		.. u32(b.text_buffer_version or 0)
		.. u32(b.text_options or 0)
		.. u32(b.input_scope or 0)
		.. u32(b.max_text_length or 0)
		.. sgstr(b.locale)
		.. sgstr(b.prompt)
end
DEC.SystemTextConfiguration = function(s, p)
	local b = {}
	b.text_session_id, p = rbytes(s, p, 8)
	b.text_buffer_version, p = r32(s, p)
	b.text_options, p = r32(s, p)
	b.input_scope, p = r32(s, p)
	b.max_text_length, p = r32(s, p)
	b.locale, p = rsgstr(s, p)
	b.prompt, p = rsgstr(s, p)
	return b
end

ENC.SystemTextInput = function(b)
	local chunk = b.text_chunk or ""
	local out = u64(b.text_session_id or 0)
		.. u32(b.base_version or 0)
		.. u32(b.submitted_version or 0)
		.. u32(b.total_text_byte_len or #chunk)
		.. i32(b.selection_start ~= nil and b.selection_start or -1)
		.. i32(b.selection_length ~= nil and b.selection_length or -1)
		.. u16(b.flags or 0)
		.. u32(b.text_chunk_byte_start or 0)
		.. sgstr(chunk)
	if type(b.delta) == "string" and #b.delta > 0 then
		out = out .. b.delta
	end
	return out
end
DEC.SystemTextInput = function(s, p)
	local b = {}
	b.text_session_id, p = rbytes(s, p, 8)
	b.base_version, p = r32(s, p)
	b.submitted_version, p = r32(s, p)
	b.total_text_byte_len, p = r32(s, p)
	b.selection_start, p = ri32(s, p)
	b.selection_length, p = ri32(s, p)
	b.flags, p = r16(s, p)
	b.text_chunk_byte_start, p = r32(s, p)
	b.text_chunk, p = rsgstr(s, p)
	if p <= #s then b.delta = sub(s, p) end
	return b
end

ENC.SystemTextAck = function(b)
	return u64(b.text_session_id or 0) .. u32(b.text_version_ack or 0)
end
DEC.SystemTextAck = function(s, p)
	local b = {}
	b.text_session_id, p = rbytes(s, p, 8)
	b.text_version_ack, p = r32(s, p)
	return b
end

ENC.SystemTextDone = function(b)
	return u64(b.text_session_id or 0)
		.. u32(b.text_version or 0)
		.. u32(b.flags or 0)
		.. u32(b.result or 0)
end
DEC.SystemTextDone = function(s, p)
	local b = {}
	b.text_session_id, p = rbytes(s, p, 8)
	b.text_version, p = r32(s, p)
	b.flags, p = r32(s, p)
	b.result, p = r32(s, p)
	return b
end

local function enc_fragment(b)
	if type(b.data) ~= "string" then error("bad fragment data", 0) end
	return u32(b.sequence_begin) .. u32(b.sequence_end) .. u16(#b.data) .. b.data
end

local function dec_fragment(s, p)
	local b = {}
	b.sequence_begin, p = r32(s, p)
	b.sequence_end, p = r32(s, p)
	local n
	n, p = r16(s, p)
	b.data, p = rbytes(s, p, n)
	return b
end

local function decode_body(tname, payload)
	local f = DEC[tname]
	if f then return (f(payload, 1)) end
	return { raw = payload }
end

------------------------------------------------------------------------------------------------
-- Crypto (ECDH P-256 + SHA-512 KDF + AES-128-CBC + HMAC-SHA256)
------------------------------------------------------------------------------------------------

local function require_ssl()
	if not openssl then error("openssl not available", 0) end
	return openssl
end

local function ctx_from_expanded(secret64)
	return {
		enc_key = sub(secret64, 1, 16),
		iv_key = sub(secret64, 17, 32),
		hash_key = sub(secret64, 33, 64),
		expanded = secret64,
	}
end

function sg.crypto_from_secret(secret64)
	if type(secret64) ~= "string" or #secret64 ~= 64 then return nil, "secret must be 64 bytes" end
	return ctx_from_expanded(secret64)
end

function sg.crypto_new(console_pubkey65, private_pem)
	if type(console_pubkey65) ~= "string" or #console_pubkey65 ~= 65 or byte(console_pubkey65, 1) ~= 4 then
		return nil, "console key must be a 65-byte uncompressed point"
	end
	local ok, ctx = pcall(function()
		local ssl = require_ssl()
		local peer = ssl.pkey.read(SPKI_PREFIX .. console_pubkey65, false, "der")
		local mine
		if private_pem then
			mine = ssl.pkey.read(private_pem, true)
		else
			mine = ssl.pkey.new("ec", "prime256v1")
		end
		local secret = mine:derive(peer)
		local c = ctx_from_expanded(ssl.digest.digest("sha512", SALT_PRE .. secret .. SALT_POST, true))
		c.pubkey = sub(mine:get_public():export("der"), -65)
		return c
	end)
	if not ok then return nil, "key agreement failed: " .. tostring(ctx) end
	return ctx
end

local function aes_enc(key, iv, data)
	return require_ssl().cipher.encrypt("aes-128-cbc", data, key, iv, false)
end

local function aes_dec(key, iv, data)
	return require_ssl().cipher.decrypt("aes-128-cbc", data, key, iv, false)
end

local function mac(ctx, data)
	return require_ssl().hmac.hmac("sha256", data, ctx.hash_key, true)
end

-- Constant-time equality for MAC verification.
local function const_eq(a, b)
	if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
	local diff = 0
	for i = 1, #a do
		if byte(a, i) ~= byte(b, i) then diff = diff + 1 end
	end
	return diff == 0
end

-- PKCS#7 padding only when payload is not already 16-byte aligned (matching hardware/OpenXbox).
local function pad16(s)
	local n = (16 - #s % 16) % 16
	if n == 0 then return s end
	return s .. string.rep(char(n), n)
end

------------------------------------------------------------------------------------------------
-- PowerOn (0xDD02) & DiscoveryResponse (0xDD01)
------------------------------------------------------------------------------------------------

function sg.power_on(live_id)
	if type(live_id) ~= "string" or #live_id == 0 then return nil, "bad live_id" end
	local payload = sgstr(live_id:upper())
	return u16(PKT_POWER_ON) .. u16(#payload) .. u16(0) .. payload
end

local function cert_cn(der)
	local cn, i = nil, 1
	while true do
		local a = der:find("\6\3\85\4\3", i, true)
		if not a then return cn end
		local j = a + 5
		local tag, n = byte(der, j), byte(der, j + 1)
		if tag and n and (tag == 0x0C or tag == 0x13 or tag == 0x16) and n < 0x80 then
			cn = sub(der, j + 2, j + 1 + n)
		end
		i = j
	end
end

function sg.parse_discovery(data)
	local ok, res = pcall(function()
		if type(data) ~= "string" then error("not a string", 0) end
		local ptype, p = r16(data, 1)
		if ptype ~= PKT_DISCOVERY_RESPONSE then error("not a discovery response", 0) end
		local _
		_, p = r16(data, p) -- unprotected payload length
		_, p = r16(data, p) -- version
		local d = {}
		d.flags, p = r32(data, p)
		-- OpenXbox PrimaryDeviceFlag: 0x01 AllowConsoleUsers, 0x02 AllowAuthenticatedUsers, 0x04 AllowAnonymousUsers
		d.accepts_authenticated = (floor(d.flags / 2) % 2) == 1
		d.accepts_anonymous = (floor(d.flags / 4) % 2) == 1
		d.client_type, p = r16(data, p)
		d.name, p = rsgstr(data, p)
		d.uuid, p = rsgstr(data, p)
		d.last_error, p = r32(data, p)
		local n
		n, p = r16(data, p)
		d.cert_der, p = rbytes(data, p, n)
		local a = d.cert_der:find(SPKI_PREFIX, 1, true)
		if not a then error("no P-256 key in the certificate", 0) end
		local k = a + #SPKI_PREFIX
		d.pubkey = sub(d.cert_der, k, k + 64)
		if #d.pubkey ~= 65 or byte(d.pubkey, 1) ~= 4 then error("bad public key in the certificate", 0) end
		d.liveid = cert_cn(d.cert_der)
		return d
	end)
	if not ok then return nil, tostring(res) end
	return res
end

------------------------------------------------------------------------------------------------
-- ConnectRequest (0xCC00) / ConnectResponse (0xCC01)
------------------------------------------------------------------------------------------------

local function build_connect(ctx, client_uuid, iv, userhash, jwt, num, group_start, group_end)
	local unprot = uuid16(client_uuid, "client uuid") .. u16(0) .. sub(ctx.pubkey, 2) .. iv
	local prot = sgstr(userhash) .. sgstr(jwt) .. u32(num) .. u32(group_start) .. u32(group_end)
	local header = u16(PKT_CONNECT_REQUEST) .. u16(#unprot) .. u16(#prot) .. u16(2)
	local buf = header .. unprot .. aes_enc(ctx.enc_key, iv, pad16(prot))
	return buf .. mac(ctx, buf), #unprot + #prot
end

function sg.connect_request(ctx, client_uuid16, request_num, iv16, userhash, xsts)
	local ok, res, err = pcall(function()
		userhash, xsts = userhash or "", xsts or ""
		local ivs = type(iv16) == "table" and iv16 or { iv16 }
		local function iv_for(i)
			local iv = ivs[i + 1] or require_ssl().random(16)
			if type(iv) ~= "string" or #iv ~= 16 then error("bad iv", 0) end
			return iv
		end
		local first, plen = build_connect(ctx, client_uuid16, iv_for(0), userhash, xsts, request_num, request_num,
			request_num + 1)
		if plen < 1024 then return { first } end
		local fixed = 98 + 18
		local max_size = 1024 - fixed
		local total = #userhash + #xsts
		local count = floor(total / max_size)
		if total % max_size > 0 then count = count + 1 end
		if count <= 1 then return nil, "authentication data too small to fragment" end
		local out, pos = {}, 0
		for n = 0, count - 1 do
			local available, hash = max_size, ""
			if n == 0 then hash = userhash; available = available - #hash end
			local part = sub(xsts, pos + 1, pos + available)
			pos = pos + #part
			out[#out + 1] = (build_connect(ctx, client_uuid16, iv_for(n), hash, part, request_num + n, request_num,
				request_num + count))
		end
		return out
	end)
	if not ok then return nil, tostring(res) end
	return res, err
end

------------------------------------------------------------------------------------------------
-- Messages (0xD00D)
------------------------------------------------------------------------------------------------

local function type_id(t)
	if type(t) == "number" then return t end
	local n = sg.MSG_TYPES[t]
	if not n then error("unknown message type: " .. tostring(t), 0) end
	return n
end

local function message_iv(ctx, header16)
	return aes_enc(ctx.iv_key, ZERO16, header16)
end

function sg.encode(ctx, m)
	local ok, res, err = pcall(function()
		local tid = type_id(m.type)
		local tname = TYPE_NAMES[tid]
		local body = m.body or {}
		local payload
		if m.is_fragment then
			payload = enc_fragment(body)
		elseif type(body.raw) == "string" then
			payload = body.raw
		elseif tname and ENC[tname] then
			payload = ENC[tname](body)
		else
			error("cannot encode message type " .. tostring(m.type), 0)
		end
		local flags = (m.version or 2) * 16384 + (m.need_ack and 8192 or 0) + (m.is_fragment and 4096 or 0) + tid
		local header = u16(PKT_MESSAGE) .. u16(#payload) .. u32(m.seq) .. u32(m.tgt or 0) .. u32(m.src or 0)
			.. u16(flags) .. u64(m.channel or sg.CHANNEL_CORE)
		if #payload == 0 then return header end
		local buf = header .. aes_enc(ctx.enc_key, message_iv(ctx, sub(header, 1, 16)), pad16(payload))
		return buf .. mac(ctx, buf)
	end)
	if not ok then return nil, tostring(res) end
	return res, err
end

local function open_payload(ctx, data, body_start, plen, iv_of)
	if #data - body_start + 1 < 16 + MAC_LEN then error("truncated", 0) end
	local signed = sub(data, 1, -(MAC_LEN + 1))
	if not const_eq(mac(ctx, signed), sub(data, -MAC_LEN)) then return nil, "bad hmac" end
	local cipher = sub(signed, body_start)
	if #cipher % 16 ~= 0 or plen > #cipher then return nil, "bad length" end
	return sub(aes_dec(ctx.enc_key, iv_of(), cipher), 1, plen)
end

local function decode_inner(ctx, data)
	if type(data) ~= "string" then return nil, "not a string" end
	local ptype, p = r16(data, 1)
	if ptype == PKT_MESSAGE then
		local plen, seq, tgt, src, flags
		plen, p = r16(data, p)
		seq, p = r32(data, p)
		tgt, p = r32(data, p)
		src, p = r32(data, p)
		flags, p = r16(data, p)
		local channel
		channel, p = rbytes(data, p, 8)
		local tid = flags % 4096
		local has_mac = (#data > MSG_HEADER_LEN)
		local m = {
			kind = "message",
			plen = plen,
			seq = seq,
			src = src,
			tgt = tgt,
			channel = channel,
			need_ack = floor(flags / 8192) % 2 == 1,
			is_fragment = floor(flags / 4096) % 2 == 1,
			version = floor(flags / 16384),
			type = TYPE_NAMES[tid] or tid,
			type_id = tid,
			authenticated = has_mac,
		}
		local payload = ""
		if has_mac then
			if not ctx then return nil, "no crypto" end
			local err
			payload, err = open_payload(ctx, data, MSG_HEADER_LEN + 1, plen, function()
				return message_iv(ctx, sub(data, 1, 16))
			end)
			if not payload then return nil, err end
		end
		if m.is_fragment then
			m.body = dec_fragment(payload, 1)
		elseif #payload == 0 and not DEC[m.type] then
			m.body = { raw = "" }
		else
			m.body = decode_body(m.type, payload)
		end
		return m
	elseif ptype == PKT_CONNECT_RESPONSE then
		if not ctx then return nil, "no crypto" end
		local ulen, plen
		ulen, p = r16(data, p)
		plen, p = r16(data, p)
		if ulen ~= 16 then return nil, "bad length" end
		p = p + 2 -- version
		local iv
		iv, p = rbytes(data, p, 16)
		local payload, err = open_payload(ctx, data, p, plen, function() return iv end)
		if not payload then return nil, err end
		local m = { kind = "connect_response", authenticated = true }
		m.connect_result, p = r16(payload, 1)
		m.pairing_state, p = r16(payload, p)
		m.participant_id, p = r32(payload, p)
		return m
	end
	return nil, "unsupported packet type"
end

function sg.decode(ctx, data)
	local ok, m, err = pcall(decode_inner, ctx, data)
	if not ok then return nil, tostring(m) end
	return m, err
end

------------------------------------------------------------------------------------------------
-- Bounded Fragment Reassembly
------------------------------------------------------------------------------------------------

function sg.reassemble(store, msg, now)
	if not msg or msg.kind ~= "message" then return nil end
	if not msg.is_fragment then return msg end
	local b = msg.body
	if type(b) ~= "table"
		or type(b.sequence_begin) ~= "number"
		or type(b.sequence_end) ~= "number"
		or type(b.data) ~= "string" then
		return nil, "bad fragment"
	end
	local span = b.sequence_end - b.sequence_begin
	if span <= 0 or span > sg.MAX_FRAG_SPAN then
		return nil, "fragment span out of range"
	end
	if type(msg.seq) ~= "number" or msg.seq < b.sequence_begin or msg.seq >= b.sequence_end then
		return nil, "fragment seq out of range"
	end

	-- Evict expired entries and track oldest entry for cap enforcement.
	local count, oldest_seq, oldest_at = 0, nil, nil
	for s, entry in pairs(store) do
		if type(entry) == "table" then
			if now and entry.at and (now - entry.at) > sg.FRAG_TTL then
				store[s] = nil
			else
				count = count + 1
				local t = entry.at or 0
				if oldest_at == nil or t < oldest_at then
					oldest_at = t
					oldest_seq = s
				end
			end
		else
			count = count + 1
			if oldest_at == nil then
				oldest_at = 0
				oldest_seq = s
			end
		end
	end

	if store[msg.seq] == nil and count >= sg.MAX_FRAG_ENTRIES then
		if oldest_seq ~= nil then
			store[oldest_seq] = nil
		else
			return nil, "fragment store full"
		end
	end

	store[msg.seq] = { data = b.data, at = now }

	local parts = {}
	for s = b.sequence_begin, b.sequence_end - 1 do
		local entry = store[s]
		local d = type(entry) == "table" and entry.data or entry
		if type(d) ~= "string" or d == "" then return nil end
		parts[#parts + 1] = d
	end
	for s = b.sequence_begin, b.sequence_end - 1 do store[s] = nil end

	local ok, body = pcall(decode_body, msg.type, concat(parts))
	if not ok then return nil, tostring(body) end

	local full = {}
	for k, v in pairs(msg) do full[k] = v end
	full.is_fragment, full.body = false, body
	return full
end

return sg
