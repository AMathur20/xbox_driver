-- Unit tests for xbox/util.lua (clean-room JSON encoder, ISO-8601, form, UUID, Base64, bool).
package.path = "src/xbox_driver/?.lua;tests/?.lua;" .. package.path
local util = require("xbox.util")

describe("xbox.util", function()
	it("parses ISO-8601 timestamps and formats UTC dates", function()
		assert.are.equal(0, util.iso_to_epoch("1970-01-01T00:00:00Z"))
		assert.are.equal(1765220598, util.iso_to_epoch("2025-12-08T19:03:18.1796683Z"))
		assert.are.equal("2026-03-08", util.date_of(util.iso_to_epoch("2026-03-08T23:59:59Z")))
		assert.is_nil(util.iso_to_epoch("not-a-date"))
		assert.is_nil(util.iso_to_epoch(nil))
	end)

	it("escapes JSON strings cleanly", function()
		assert.are.equal('"a\\"b\\\\c\\u000a"', util.json_str('a"b\\c\n'))
		assert.are.equal('"hello"', util.json_str("hello"))
	end)

	it("encodes arrays, objects, EMPTY_ARRAY, booleans, and numbers via json_encode", function()
		assert.are.equal("[]", util.json_encode(util.EMPTY_ARRAY))
		assert.are.equal("[1,2,3]", util.json_encode({ 1, 2, 3 }))
		assert.are.equal('["a","b"]', util.json_encode({ "a", "b" }))
		assert.are.equal("true", util.json_encode(true))
		assert.are.equal("false", util.json_encode(false))
		assert.are.equal("null", util.json_encode(nil))
		local obj = util.json_encode({ ok = true, count = 2 })
		assert.is_truthy(obj:find('"ok":true', 1, true))
		assert.is_truthy(obj:find('"count":2', 1, true))
	end)

	it("URL-encodes and formats x-www-form-urlencoded bodies", function()
		assert.are.equal("a%20b%2Fc", util.url_encode("a b/c"))
		assert.are.equal("k1=v1&k2=a%20b", util.form({ { "k1", "v1" }, { "k2", "a b" } }))
	end)

	it("generates RFC 4122 v4 UUIDs with injected random source", function()
		local n = 0
		local u = util.uuid(function(k)
			n = n + 1
			return string.rep(string.char((n * 17) % 256), k)
		end)
		assert.is_truthy(u:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"))
	end)

	it("normalizes XCCS booleans, trims whitespace, and truncates snippets", function()
		assert.is_true(util.to_bool(true))
		assert.is_true(util.to_bool("True"))
		assert.is_true(util.to_bool("true"))
		assert.is_false(util.to_bool(false))
		assert.is_false(util.to_bool("False"))
		assert.is_false(util.to_bool(nil))
		assert.are.equal("hello", util.trim("  \t hello \r\n "))
		assert.are.equal("abcd", util.snippet("abcd", 10))
		assert.is_true(#util.snippet(string.rep("x", 100), 20) <= 23)
	end)

	it("round-trips Base64 encode and decode", function()
		for _, sample in ipairs({ "", "a", "ab", "abc", "Hello, Xbox!", "\0\1\2\255" }) do
			local enc = util.b64_encode(sample)
			assert.are.equal(sample, util.b64_decode(enc))
		end
	end)
end)
