-- Unit tests for xbox/text_input.lua (SmartGlass SystemText keyboard state machine).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local TextInput = require("xbox.text_input")

describe("xbox.text_input", function()
	local function setup()
		local env = fake.new()
		local sent = { input = {}, ack = {}, done = {}, states = {} }
		env.send_text_input = function(body) sent.input[#sent.input + 1] = body end
		env.send_text_ack = function(body) sent.ack[#sent.ack + 1] = body end
		env.send_text_done = function(body) sent.done[#sent.done + 1] = body end
		env.on_change = function(st) sent.states[#sent.states + 1] = st end
		return TextInput.new(env), sent
	end

	it("activates on SystemTextConfiguration, sends text + submit on ack, and deactivates on done", function()
		local ti, sent = setup()
		assert.is_false(ti:is_active())

		ti:on_config({
			text_session_id = "\0\0\0\0\0\0\0\100",
			text_buffer_version = 0,
			text_options = 0,
			input_scope = 1,
			max_text_length = 128,
			locale = "en-US",
			prompt = "Search Store",
		})
		assert.is_true(ti:is_active())
		assert.are.equal("Search Store", ti:state().prompt)
		assert.are.equal(128, ti:state().max_length)

		local ok = ti:send_text("Halo", true)
		assert.is_true(ok)
		assert.are.equal(1, #sent.input)
		assert.are.equal(0, sent.input[1].base_version)
		assert.are.equal(1, sent.input[1].submitted_version)
		assert.are.equal("Halo", sent.input[1].text_chunk)

		-- Console acks version 1 -> triggers SystemTextDone(result = 1 Accept)
		ti:on_ack({ text_session_id = "\0\0\0\0\0\0\0\100", text_version_ack = 1 })
		assert.are.equal(1, #sent.done)
		assert.are.equal(1, sent.done[1].result)

		ti:on_done({ text_session_id = "\0\0\0\0\0\0\0\100", text_version = 1, flags = 0, result = 1 })
		assert.is_false(ti:is_active())
	end)

	it("sends SystemTextDone(result = 0 Cancel) on cancel() and clears state on reset()", function()
		local ti, sent = setup()
		ti:on_config({
			text_session_id = "\0\0\0\0\0\0\0\101",
			text_buffer_version = 2,
			max_text_length = 64,
			prompt = "Password",
		})
		ti:cancel()
		assert.are.equal(1, #sent.done)
		assert.are.equal(0, sent.done[1].result)
		assert.is_false(ti:is_active())

		ti:on_config({ text_session_id = "\0\0\0\0\0\0\0\102", text_buffer_version = 0, max_text_length = 64 })
		ti:reset()
		assert.is_false(ti:is_active())
	end)

	it("rejects send_text when no keyboard session is active", function()
		local ti = setup()
		local ok, err = ti:send_text("abc", true)
		assert.is_false(ok)
		assert.is_string(err)
	end)
end)
