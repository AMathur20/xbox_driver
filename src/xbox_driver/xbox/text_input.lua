-- SmartGlass SystemText keyboard state machine.
-- Handles SystemTextConfiguration (0x0F2B), SystemTextInput (0x0F2C),
-- SystemTextAck (0x0F34), and SystemTextDone (0x0F35). Pure Lua 5.1, zero C4 calls.
--
-- env: { send_text_input(body), send_text_ack(body), send_text_done(body),
--        on_change(state), log(level, fmt, ...), after?(sec, fn) -> cancel() }

local TextInput = {}
TextInput.__index = TextInput

TextInput.SUBMIT_ACK_FALLBACK = 0.5 -- s before sending SystemTextDone if console skips TextAck

function TextInput.new(env)
	return setmetatable({
		env = env or {},
		active = false,
		session_id = nil,
		version = 0,
		text_options = 0,
		input_scope = 0,
		max_length = 0,
		locale = "",
		prompt = "",
		buffer = "",
		pending_submit = nil,
		submit_timer = nil,
	}, TextInput)
end

local function log(self, level, fmt, ...)
	if self.env.log then self.env.log(level, "text_input: " .. fmt, ...) end
end

local function cancel_submit_timer(self)
	if self.submit_timer then
		self.submit_timer()
		self.submit_timer = nil
	end
end

local function notify(self)
	if self.env.on_change then self.env.on_change(self:state()) end
end

-- Remove the last UTF-8 codepoint from a string (Lua 5.1 safe, no utf8 library).
local function pop_utf8_char(s)
	local len = #s
	if len == 0 then return "" end
	local i = len
	while i > 1 do
		local b = string.byte(s, i)
		-- UTF-8 continuation bytes are 10xxxxxx (0x80..0xBF)
		if b < 0x80 or b >= 0xC0 then break end
		i = i - 1
	end
	return string.sub(s, 1, i - 1)
end

local function finish_submit(self)
	if not self.active or not self.session_id then return end
	local version = self.version
	local sid = self.session_id
	self.pending_submit = nil
	cancel_submit_timer(self)
	if self.env.send_text_done then
		self.env.send_text_done({
			text_session_id = sid,
			text_version = version,
			flags = 0,
			result = 1, -- Accept
		})
	end
	self.active = false
	self.session_id = nil
	self.buffer = ""
	notify(self)
end

function TextInput:is_active()
	return self.active == true
end

function TextInput:state()
	return {
		active = self.active == true,
		prompt = self.active and self.prompt or "",
		max_length = self.active and self.max_length or 0,
		input_scope = self.active and self.input_scope or 0,
		locale = self.active and self.locale or "",
	}
end

function TextInput:on_config(body)
	if type(body) ~= "table" then return end
	cancel_submit_timer(self)
	self.active = true
	self.session_id = body.text_session_id
	self.version = tonumber(body.text_buffer_version) or 0
	self.text_options = tonumber(body.text_options) or 0
	self.input_scope = tonumber(body.input_scope) or 0
	self.max_length = tonumber(body.max_text_length) or 0
	self.locale = type(body.locale) == "string" and body.locale or ""
	self.prompt = type(body.prompt) == "string" and body.prompt or ""
	self.buffer = ""
	self.pending_submit = nil
	log(self, "debug", "session opened (version=%d max=%d prompt=%s)", self.version, self.max_length, self.prompt)
	notify(self)
end

-- Handle console-originated text buffer updates (e.g., user typing on controller).
function TextInput:on_input(body)
	if not self.active or type(body) ~= "table" then return end
	if body.text_session_id and self.session_id and body.text_session_id ~= self.session_id then return end
	local ver = tonumber(body.submitted_version)
	if ver and ver >= self.version then
		self.version = ver
	end
	if type(body.text_chunk) == "string" then
		self.buffer = body.text_chunk
	end
	if self.env.send_text_ack and self.session_id then
		self.env.send_text_ack({
			text_session_id = self.session_id,
			text_version_ack = self.version,
		})
	end
end

function TextInput:on_ack(body)
	if not self.active or type(body) ~= "table" then return end
	if body.text_session_id and self.session_id and body.text_session_id ~= self.session_id then return end
	local ack_ver = tonumber(body.text_version_ack)
	if ack_ver and ack_ver > self.version then
		self.version = ack_ver
	end
	if self.pending_submit and ack_ver and ack_ver >= self.pending_submit.version then
		finish_submit(self)
	end
end

function TextInput:on_done(body)
	if type(body) == "table" and body.text_session_id and self.session_id
		and body.text_session_id ~= self.session_id then
		return
	end
	cancel_submit_timer(self)
	local was_active = self.active
	self.active = false
	self.session_id = nil
	self.buffer = ""
	self.pending_submit = nil
	if was_active then
		log(self, "debug", "session closed by console")
		notify(self)
	end
end

function TextInput:send_text(text, submit)
	if not self.active or not self.session_id then
		return false, "no active text session"
	end
	local s = text ~= nil and tostring(text) or ""
	if self.max_length > 0 and #s > self.max_length then
		s = string.sub(s, 1, self.max_length)
	end
	local base_ver = self.version
	local sub_ver = base_ver + 1
	self.buffer = s
	if self.env.send_text_input then
		self.env.send_text_input({
			text_session_id = self.session_id,
			base_version = base_ver,
			submitted_version = sub_ver,
			total_text_byte_len = #s,
			selection_start = -1,
			selection_length = -1,
			flags = 0,
			text_chunk_byte_start = 0,
			text_chunk = s,
		})
	end
	if submit then
		self.pending_submit = { version = sub_ver }
		cancel_submit_timer(self)
		if self.env.after then
			local target_sid = self.session_id
			self.submit_timer = self.env.after(TextInput.SUBMIT_ACK_FALLBACK, function()
				self.submit_timer = nil
				if self.active and self.session_id == target_sid
					and self.pending_submit and self.pending_submit.version == sub_ver then
					self.version = sub_ver
					finish_submit(self)
				end
			end)
		end
	end
	return true
end

function TextInput:backspace()
	if not self.active or not self.session_id then
		return false, "no active text session"
	end
	return self:send_text(pop_utf8_char(self.buffer), false)
end

function TextInput:clear()
	if not self.active or not self.session_id then
		return false, "no active text session"
	end
	return self:send_text("", false)
end

function TextInput:submit()
	if not self.active or not self.session_id then
		return false, "no active text session"
	end
	finish_submit(self)
	return true
end

function TextInput:cancel()
	if not self.active or not self.session_id then return false end
	local sid = self.session_id
	local ver = self.version
	cancel_submit_timer(self)
	self.active = false
	self.session_id = nil
	self.buffer = ""
	self.pending_submit = nil
	if self.env.send_text_done then
		self.env.send_text_done({
			text_session_id = sid,
			text_version = ver,
			flags = 0,
			result = 0, -- Cancel
		})
	end
	notify(self)
	return true
end

function TextInput:reset()
	cancel_submit_timer(self)
	local was_active = self.active
	self.active = false
	self.session_id = nil
	self.version = 0
	self.text_options = 0
	self.input_scope = 0
	self.max_length = 0
	self.locale = ""
	self.prompt = ""
	self.buffer = ""
	self.pending_submit = nil
	if was_active then notify(self) end
end

return TextInput
