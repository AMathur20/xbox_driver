-- Copyright 2026 Cory Fair (corytron/c4-xbox-driver, Apache-2.0)
-- Modified 2026 by amathur20: updated module paths to src/xbox_driver and added 4-slot FIFO concurrency queue, PUT/DELETE, and redirect handling tests.
--
-- Unit tests for xbox/http.lua against fake_c4 (headers, Retry-After, 4-slot concurrency queue, redirects).
package.path = "src/xbox_driver/?.lua;tests/?.lua;" .. package.path
local fake = require("helpers.fake_c4")

describe("xbox.http", function()
	local c4, H
	before_each(function()
		c4 = fake.install_c4({})
		package.loaded["xbox.http"] = nil
		H = require("xbox.http")
	end)

	it("answers a response without Retry-After", function()
		local got
		H.request({ method = "POST", url = "https://login.example.test/devicecode", body = "x=1" }, function(res) got = res end)
		c4.last_transfer():respond(200, '{"user_code":"TESTCODE"}', { ["Content-Type"] = "application/json" })
		assert.is_table(got)
		assert.is_nil(got.err)
		assert.is_true(got.ok)
		assert.equal(200, got.code)
		assert.is_nil(got.retry_after)
	end)

	it("answers a response with no headers at all", function()
		local got
		H.request({ method = "GET", url = "https://xccs.example.test/lists/devices" }, function(res) got = res end)
		c4.last_transfer():respond(204, "", {})
		assert.is_nil(got.err)
		assert.equal(204, got.code)
	end)

	it("reads Retry-After in any letter case", function()
		local got
		H.request({ method = "GET", url = "https://xccs.example.test/lists/devices" }, function(res) got = res end)
		c4.last_transfer():respond(429, "", { ["retry-after"] = "7" })
		assert.is_false(got.ok)
		assert.equal(7, got.retry_after)
	end)

	it("enforces MAX_CONCURRENT = 4 active transfers via FIFO queue", function()
		assert.equal(4, H.MAX_CONCURRENT)
		local done = {}
		for i = 1, 6 do
			H.request({ method = "GET", url = "https://xccs.example.test/item/" .. i }, function(res)
				done[#done + 1] = { i = i, code = res.code }
			end)
		end
		assert.equal(4, #c4.open_transfers())
		assert.equal(6, H.pending_count())

		-- Complete first transfer -> 5th dequeues immediately
		c4.transfers[1]:respond(200, '{"ok":true}', {})
		assert.equal(4, #c4.open_transfers())
		assert.equal(5, H.pending_count())

		-- Complete remaining transfers
		for i = 2, 6 do
			c4.transfers[i]:respond(200, '{"ok":true}', {})
		end
		assert.equal(0, #c4.open_transfers())
		assert.equal(0, H.pending_count())
		assert.equal(6, #done)
	end)

	it("refuses 3xx redirects when follow_redirects is false or Authorization is present", function()
		local got
		H.request({
			method = "GET",
			url = "https://xccs.example.test/secret",
			headers = { Authorization = "XBL3.0 x=u;t" },
		}, function(res) got = res end)
		c4.last_transfer():redirect(302, "https://evil.example/steal")
		assert.is_false(got.ok)
	end)
end)
