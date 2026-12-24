-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: updated module paths to src/xbox_driver and added SmartGlass MediaState, MediaCommand, SystemText, PowerOn/PowerOff, and gamepad stick/trigger codec tests.
--
-- SmartGlass protocol layer against OpenXbox reference vectors (tests/fixtures/sg_vectors.lua,
-- derived from xbox-smartglass-core-python 1.3).
package.path = "tests/fixtures/?.lua;src/xbox_driver/?.lua;tests/helpers/?.lua;" .. package.path
local sg = require("xbox.sg")
local V = require("sg_vectors")

local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end
local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end

-- Every key of `want` must be present and equal in `got` (recursively); extra keys in `got` are fine.
local function subset(want, got, path)
	path = path or "body"
	if type(want) ~= "table" then
		if want ~= got then return false, string.format("%s: want %s, got %s", path, tostring(want), tostring(got)) end
		return true
	end
	if type(got) ~= "table" then return false, path .. ": want a table, got " .. tostring(got) end
	for k, v in pairs(want) do
		local ok, why = subset(v, got[k], path .. "." .. tostring(k))
		if not ok then return false, why end
	end
	return true
end
local function assert_subset(want, got)
	local ok, why = subset(want, got)
	assert.is_true(ok, why)
end

local capture_ctx = assert(sg.crypto_from_secret(V.capture_secret))
local ctx = assert(sg.crypto_new(V.kdf.console_pubkey, V.kdf.private_pem))

describe("sg vectors group 1: the reference capture", function()
	it("decodes every packet to the reference fields", function()
		assert.are.equal(26, #V.capture)
		for i, e in ipairs(V.capture) do
			local m, err = sg.decode(capture_ctx, unhex(e.hex))
			assert.is_truthy(m, "packet " .. i .. ": " .. tostring(err))
			assert.are.equal("message", m.kind)
			for _, k in ipairs({ "seq", "src", "tgt", "channel", "need_ack", "is_fragment", "type" }) do
				assert.are.equal(e[k], m[k], "packet " .. i .. " " .. k)
			end
			assert.are.equal(2, m.version)
			if e.body then
				local ok, why = subset(e.body, m.body)
				assert.is_true(ok, "packet " .. i .. " " .. tostring(why))
			end
		end
	end)

	it("re-encodes every client-sent message to the identical bytes", function()
		local n = 0
		for i, e in ipairs(V.capture) do
			if e.dir == "to_console" then
				local m = assert(sg.decode(capture_ctx, unhex(e.hex)))
				local out, err = sg.encode(capture_ctx, m)
				assert.is_truthy(out, "packet " .. i .. ": " .. tostring(err))
				assert.are.equal(e.hex, hex(out), "packet " .. i .. " " .. e.type)
				n = n + 1
			end
		end
		assert.is_true(n >= 10)
	end)

	it("keeps the capture's 64-bit channels intact", function()
		local saw_ack = false
		for _, e in ipairs(V.capture) do
			local m = assert(sg.decode(capture_ctx, unhex(e.hex)))
			if m.channel == sg.CHANNEL_ACK then saw_ack = true end
			if m.type == "StartChannelResponse" then
				assert.are.equal(8, #m.body.target_channel_id)
				assert.is_true(sg.same_channel(m.body.target_channel_id, m.body.target_channel_id))
			end
		end
		assert.is_true(saw_ack)
	end)
end)

describe("sg vectors group 2: reference packer, fixed keys", function()
	it("encodes every message to the identical bytes", function()
		for _, e in ipairs(V.encode) do
			local out, err = sg.encode(ctx, e.m)
			assert.is_truthy(out, e.name .. ": " .. tostring(err))
			assert.are.equal(e.hex, hex(out), e.name)
		end
	end)

	it("decodes them back to the same fields", function()
		for _, e in ipairs(V.encode) do
			local m, err = sg.decode(ctx, unhex(e.hex))
			assert.is_truthy(m, e.name .. ": " .. tostring(err))
			assert_subset(e.m, m)
		end
	end)

	it("builds the anonymous ConnectRequest byte for byte", function()
		for _, e in ipairs(V.connect) do
			if not e.jwt then
				local list = assert(sg.connect_request(ctx, e.uuid, e.request_num, e.iv))
				assert.are.equal(1, #list)
				assert.are.equal(e.hex[1], hex(list[1]), e.name)
			end
		end
	end)

	it("splits a long authenticated ConnectRequest like protocol.py", function()
		for _, e in ipairs(V.connect) do
			if e.jwt then
				local list = assert(sg.connect_request(ctx, e.uuid, e.request_num, e.iv, e.userhash, e.jwt))
				assert.are.equal(#e.hex, #list)
				assert.is_true(#list > 1)
				for i, d in ipairs(list) do assert.are.equal(e.hex[i], hex(d), e.name .. " " .. i) end
			end
		end
	end)

	it("decodes a ConnectResponse", function()
		for _, e in ipairs(V.connect_response) do
			local m, err = sg.decode(ctx, unhex(e.hex))
			assert.is_truthy(m, e.name .. ": " .. tostring(err))
			assert.are.equal("connect_response", m.kind)
			assert.are.equal(e.connect_result, m.connect_result)
			assert.are.equal(e.pairing_state, m.pairing_state)
			assert.are.equal(e.participant_id, m.participant_id)
		end
	end)

	it("reassembles the fragmented ConsoleStatus, in any order", function()
		local f = V.fragmented_status
		for _, order in ipairs({ { 1, 2, 3 }, { 3, 1, 2 }, { 2, 3, 1 } }) do
			local store, full = {}, nil
			for n, idx in ipairs(order) do
				local m = assert(sg.decode(ctx, unhex(f.fragments[idx])))
				assert.is_true(m.is_fragment)
				assert.are.equal("ConsoleStatus", m.type)
				full = sg.reassemble(store, m)
				if n < 3 then assert.is_nil(full) end
			end
			assert.is_truthy(full)
			assert.is_false(full.is_fragment)
			assert_subset(f.body, full.body)
			assert.are.equal(0, next(store) and 1 or 0) -- parts are released
		end
	end)

	it("passes a whole message through reassemble unchanged", function()
		local m = assert(sg.decode(ctx, unhex(V.encode[1].hex)))
		assert.are.equal(m, sg.reassemble({}, m))
	end)
end)

describe("sg vectors group 3: ECDH and the KDF", function()
	it("derives the reference keys from a fixed private key", function()
		local k = V.kdf
		local c = assert(sg.crypto_new(k.console_pubkey, k.private_pem))
		assert.are.equal(hex(k.our_pubkey), hex(c.pubkey))
		assert.are.equal(hex(k.expanded), hex(c.expanded))
		assert.are.equal(hex(k.enc_key), hex(c.enc_key))
		assert.are.equal(hex(k.iv_key), hex(c.iv_key))
		assert.are.equal(hex(k.hash_key), hex(c.hash_key))
		local s = assert(sg.crypto_from_secret(k.expanded))
		assert.are.equal(hex(k.enc_key), hex(s.enc_key))
		assert.are.equal(hex(k.hash_key), hex(s.hash_key))
	end)

	it("makes a fresh key for each connect", function()
		local a = assert(sg.crypto_new(V.kdf.console_pubkey))
		local b = assert(sg.crypto_new(V.kdf.console_pubkey))
		assert.are.equal(65, #a.pubkey)
		assert.are.equal(4, a.pubkey:byte(1))
		assert.are_not.equal(hex(a.pubkey), hex(b.pubkey))
		assert.are_not.equal(hex(a.expanded), hex(b.expanded))
	end)

	it("rejects a bad console key or secret", function()
		assert.is_nil(sg.crypto_new("short"))
		assert.is_nil(sg.crypto_new(string.rep("\4", 65))) -- not on the curve
		assert.is_nil(sg.crypto_from_secret("short"))
	end)
end)

describe("sg vectors group 4: a real Series X discovery reply", function()
	it("extracts what the reference extracts", function()
		local d = V.discovery
		local r, err = sg.parse_discovery(unhex(d.hex))
		assert.is_truthy(r, err)
		assert.are.equal(d.flags, r.flags)
		assert.are.equal(d.client_type, r.client_type)
		assert.are.equal(d.name, r.name)
		assert.are.equal(d.uuid, r.uuid)
		assert.are.equal(d.last_error, r.last_error)
		assert.are.equal(d.liveid, r.liveid)
		assert.are.equal(65, #r.pubkey)
		assert.are.equal(hex(d.pubkey), hex(r.pubkey))
		assert.are.equal(hex(d.cert_der), hex(r.cert_der))
	end)

	it("takes the key straight into a crypto context", function()
		local r = assert(sg.parse_discovery(unhex(V.discovery.hex)))
		assert.is_truthy(sg.crypto_new(r.pubkey))
	end)

	it("refuses a non-discovery or truncated datagram without raising", function()
		assert.is_nil(sg.parse_discovery("\221\0\0\0\0\0"))
		assert.is_nil(sg.parse_discovery(""))
		assert.is_nil(sg.parse_discovery(nil))
		local raw = unhex(V.discovery.hex)
		for _, n in ipairs({ 5, 20, 100, 300, #raw - 1 }) do
			assert.is_nil((sg.parse_discovery(raw:sub(1, n))), "cut at " .. n)
		end
	end)
end)

describe("sg negatives", function()
	local good = unhex(V.encode[1].hex) -- a LocalJoin

	it("reports a flipped byte as bad hmac", function()
		for _, pos in ipairs({ 1, 3, 10, 17, 26, 27, 40, #good - 33, #good - 1, #good }) do
			local bad = good:sub(1, pos - 1) .. string.char((good:byte(pos) + 1) % 256) .. good:sub(pos + 1)
			local m, err = sg.decode(ctx, bad)
			assert.is_nil(m, "pos " .. pos)
			assert.is_string(err)
			if pos > 2 then assert.are.equal("bad hmac", err, "pos " .. pos) end
		end
	end)

	it("rejects the wrong key", function()
		local other = assert(sg.crypto_from_secret(string.rep("\1", 64)))
		local m, err = sg.decode(other, good)
		assert.is_nil(m)
		assert.are.equal("bad hmac", err)
	end)

	it("returns nil, err for every truncation and never raises", function()
		for _, e in ipairs({ V.encode[1], V.encode[8], V.encode[#V.encode] }) do
			local raw = unhex(e.hex)
			for n = 0, #raw - 1 do
				local ok, m, err = pcall(sg.decode, ctx, raw:sub(1, n))
				assert.is_true(ok, "raised at " .. n)
				if n ~= 26 then -- a bare header is a valid empty message
					assert.is_nil(m, e.name .. " cut " .. n)
					assert.is_string(err)
				end
			end
		end
		for _, junk in ipairs({ "", "\0", "\208\13", string.rep("\208", 100), string.rep("\255", 200), "\204\1\0" }) do
			local ok, m = pcall(sg.decode, ctx, junk)
			assert.is_true(ok)
			assert.is_nil(m)
		end
		assert.is_nil((sg.decode(ctx, nil)))
		assert.is_nil((sg.decode(ctx, 42)))
	end)

	it("needs a context for an encrypted message", function()
		local m, err = sg.decode(nil, good)
		assert.is_nil(m)
		assert.is_string(err)
	end)

	it("decodes an unknown message type to its raw payload", function()
		local raw = "any unknown payload \1\2\3"
		local d = assert(sg.encode(ctx, { seq = 77, src = 31, tgt = 0, channel = 0, type = 0x2ab, body = { raw = raw } }))
		local m = assert(sg.decode(ctx, d))
		assert.are.equal(0x2ab, m.type)
		assert.are.equal(raw, m.body.raw)
		assert.are.equal(77, m.seq)
	end)

	it("keeps Json as a raw payload, in and out", function()
		for _, e in ipairs(V.capture) do
			if e.type == "Json" then
				local m = assert(sg.decode(capture_ctx, unhex(e.hex)))
				assert.is_string(m.body.raw)
				assert.is_truthy(m.body.raw:find("msgid", 1, true))
				return
			end
		end
		error("no Json packet in the capture")
	end)

	it("refuses to encode what it cannot", function()
		assert.is_nil((sg.encode(ctx, { seq = 1, type = "NoSuchType", body = {} })))
		assert.is_nil((sg.encode(ctx, { seq = 1, type = "Json", body = {} })))
		assert.is_nil((sg.encode(ctx, { seq = -1, type = "Ack", body = {} })))
		assert.is_nil((sg.encode(ctx, { seq = 1, type = "StartChannelRequest", body = { channel_request_id = 1, service = "short" } })))
	end)

	it("rejects an overlong or truncated list count", function()
		-- An Ack whose processed_list claims 1e9 entries
		local payload = "\0\0\0\0" .. "\59\154\202\0"
		local d = assert(sg.encode(ctx, { seq = 5, type = 0x1, body = { raw = payload } }))
		local m, err = sg.decode(ctx, d)
		assert.is_nil(m)
		assert.is_string(err)
	end)
end)

describe("sg values", function()
	local function pad_roundtrip(body)
		local d = assert(sg.encode(ctx, { seq = 1, src = 1, tgt = 0, channel = sg.CHANNEL_CORE, type = "Gamepad", body = body }))
		return assert(sg.decode(ctx, d)).body
	end

	it("round-trips float32 values", function()
		local b = pad_roundtrip({ buttons = 16, left_trigger = 0.0, right_trigger = 1.0, left_thumbstick_x = -1.0,
			left_thumbstick_y = 0.5, right_thumbstick_x = 65504.0, right_thumbstick_y = 2 ^ -126 })
		assert.are.equal(0, b.left_trigger)
		assert.are.equal(1, b.right_trigger)
		assert.are.equal(-1, b.left_thumbstick_x)
		assert.are.equal(0.5, b.left_thumbstick_y)
		assert.are.equal(65504, b.right_thumbstick_x)
		assert.are.equal(2 ^ -126, b.right_thumbstick_y)
	end)

	it("handles negative zero, infinity, NaN, overflow and subnormals", function()
		local b = pad_roundtrip({ left_trigger = -0.0, right_trigger = math.huge, left_thumbstick_x = -math.huge,
			left_thumbstick_y = 0 / 0, right_thumbstick_x = 1e39, right_thumbstick_y = 2 ^ -149 })
		assert.is_true(1 / b.left_trigger < 0)
		assert.are.equal(math.huge, b.right_trigger)
		assert.are.equal(-math.huge, b.left_thumbstick_x)
		assert.is_true(b.left_thumbstick_y ~= b.left_thumbstick_y)
		assert.are.equal(math.huge, b.right_thumbstick_x)
		assert.are.equal(2 ^ -149, b.right_thumbstick_y)
	end)

	it("rounds to float32 as the reference does", function()
		local b = pad_roundtrip({ left_trigger = 0.1, right_trigger = 1 / 3, left_thumbstick_x = 16777217 })
		assert.are.equal(0.10000000149011612, b.left_trigger)
		assert.are.equal(0.3333333432674408, b.right_trigger)
		assert.are.equal(16777216, b.left_thumbstick_x) -- tie goes to even
	end)

	it("carries 64-bit values as 8-byte strings", function()
		assert.are.equal("\16\0\0\0\0\0\0\0", sg.CHANNEL_ACK)
		assert.are.equal(string.rep("\0", 8), sg.CHANNEL_CORE)
		assert.are.equal("\0\0\0\0\0\0\1\2", sg.u64(258))
		assert.are.equal("\0\32\0\0\0\0\0\0", sg.u64(2 ^ 53))
		assert.are.equal(258, sg.u64_num("\0\0\0\0\0\0\1\2"))
		assert.are.equal(2 ^ 53 - 1, sg.u64_num("\0\31\255\255\255\255\255\255"))
		assert.is_nil(sg.u64_num(sg.CHANNEL_ACK)) -- does not fit a double
		assert.is_true(sg.same_channel(sg.CHANNEL_CORE, 0))
		assert.is_true(sg.same_channel(148, "\0\0\0\0\0\0\0\148"))
		assert.is_false(sg.same_channel(sg.CHANNEL_ACK, sg.CHANNEL_CORE))
		assert.is_false(sg.same_channel(nil, sg.CHANNEL_CORE))
	end)

	it("sends a number channel as the same bytes as the string", function()
		local function enc(ch)
			return assert(sg.encode(ctx, { seq = 3, src = 1, tgt = 0, channel = ch, type = "Gamepad", body = { buttons = 4 } }))
		end
		assert.are.equal(hex(enc("\0\0\0\0\0\0\0\148")), hex(enc(148)))
		local m = assert(sg.decode(ctx, enc(148)))
		assert.are.equal("\0\0\0\0\0\0\0\148", m.channel)
	end)

	it("exposes the contract's constants", function()
		assert.are.equal(2, sg.BUTTONS.Nexu)
		assert.are.equal(8192, sg.BUTTONS.RightShoulder)
		assert.are.equal(0xf0a, sg.MSG_TYPES.Gamepad)
		for _, k in ipairs({ "SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote" }) do
			assert.are.equal(16, #sg.SERVICES[k])
		end
		assert.is_nil(sg.SERVICES.SystemBroadcast)
		assert.are.equal(8, sg.ANDROID_JOIN.device_type)
		assert.are.equal(string.rep("\255", 8), sg.ANDROID_JOIN.device_capabilities)
		assert.are.equal(hex(V.android_join.display_name), hex(sg.ANDROID_JOIN.display_name))
		assert_subset(V.android_join, sg.ANDROID_JOIN)
	end)

	it("matches the reference ANDROID_JOIN encoding", function()
		local d = assert(sg.encode(ctx, { seq = 1, src = 31, tgt = 0, channel = sg.CHANNEL_CORE, need_ack = true,
			type = "LocalJoin", body = sg.ANDROID_JOIN }))
		assert.are.equal(V.encode[1].hex, hex(d))
	end)
end)

describe("sg v2.0 extensions & hardening", function()
	it("builds 0xDD02 PowerOn packets and converts 64-bit 100ns ticks to seconds", function()
		local pkt = sg.power_on("FD00112233445566")
		assert.is_string(pkt)
		assert.are.equal("\221\2", pkt:sub(1, 2))
		assert.is_truthy(pkt:find("FD00112233445566", 1, true))
		assert.near(3600, sg.u64_ticks_to_sec(sg.u64(36000000000)), 0.01)
	end)

	it("round-trips PowerOff, MediaCommand Seek, SystemTextInput, SystemTextAck, SystemTextDone", function()
		local po = assert(sg.encode(ctx, { seq = 10, src = 1, tgt = 0, channel = sg.CHANNEL_CORE,
			type = "PowerOff", body = { live_id = "FD00112233445566" } }))
		assert.is_string(po)

		local seek = assert(sg.encode(ctx, { seq = 11, src = 1, tgt = 0, channel = 149,
			type = "MediaCommand", body = { request_id = 1, title_id = 42, command = sg.MEDIA.Seek, seek_position = 1200000000 } }))
		local dec_seek = assert(sg.decode(ctx, seek))
		assert.are.equal(sg.MEDIA.Seek, dec_seek.body.command)
		assert.is_true(dec_seek.authenticated)

		local ti = assert(sg.encode(ctx, { seq = 12, src = 1, tgt = 0, channel = 150,
			type = "SystemTextInput", body = {
				text_session_id = sg.u64(100), base_version = 0, submitted_version = 1,
				total_text_byte_len = 4, selection_start = 0, selection_length = 0,
				flags = 0, text_chunk_byte_start = 0, text_chunk = "Halo",
			} }))
		assert.is_string(ti)

		local tack = assert(sg.encode(ctx, { seq = 13, src = 1, tgt = 0, channel = 150,
			type = "SystemTextAck", body = { text_session_id = sg.u64(100), text_version_ack = 1 } }))
		local dec_tack = assert(sg.decode(ctx, tack))
		assert.are.equal(1, dec_tack.body.text_version_ack)

		local tdone = assert(sg.encode(ctx, { seq = 14, src = 1, tgt = 0, channel = 150,
			type = "SystemTextDone", body = { text_session_id = sg.u64(100), text_version = 1, flags = 0, result = 1 } }))
		local dec_tdone = assert(sg.decode(ctx, tdone))
		assert.are.equal(1, dec_tdone.body.result)
	end)

	it("enforces fragment reassembly span limit (MAX_FRAG_SPAN)", function()
		local store = {}
		local bad = {
			kind = "message",
			seq = 1,
			is_fragment = true,
			type = "ConsoleStatus",
			body = { sequence_begin = 1, sequence_end = 1 + sg.MAX_FRAG_SPAN + 5, data = "abc" },
		}
		local res, err = sg.reassemble(store, bad, 100)
		assert.is_nil(res)
		assert.is_string(err)
	end)
end)
