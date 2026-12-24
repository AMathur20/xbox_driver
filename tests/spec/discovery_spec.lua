-- Finding the console on LAN and following IP address changes.
package.path = "src/xbox_driver/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("fake_env")
local Presence = require("xbox.presence")
local Finder = require("xbox.finder")
local Follow = require("xbox.follow")
local Monitor = require("xbox.monitor")

local ID, OTHER = "FD00112233445566", "FD00AABBCCDDEEFF"

local function u16(n) return string.char(math.floor(n / 256), n % 256) end
-- A Discovery Response as the console sends it, with a stand-in certificate carrying only the CN.
local function dd01(cn, name)
	local der = "\48\20\6\3\85\4\3\12" .. string.char(#cn) .. cn
	local body = "\0\0\0\2" .. "\0\1" .. u16(#name) .. name .. "\0" .. u16(4) .. "uuid\0" .. "\0\0\0\0" .. u16(#der) .. der
	return "\221\1" .. u16(#body) .. "\0\0" .. body
end
local function ssdp(ip)
	return "HTTP/1.1 200 OK\r\nLOCATION: http://" .. ip .. ":10247/upnp/dev/x/desc\r\nST: urn:dial-multiscreen-org:service:dial:1\r\n\r\n"
end

describe("identity", function()
	it("reads the Live ID and name", function()
		local id, name = Presence.identity(dd01(ID:lower(), "XBOX\1"))
		assert.equal(ID, id)
		assert.equal("XBOX", name)
	end)
	it("rejects anything else", function()
		assert.is_nil(Presence.identity(dd01("FFFFFFFFFFF", "XBOX")))
		assert.is_nil(Presence.identity("\221\1short"))
		assert.is_nil(Presence.identity(dd01(ID, "XBOX"):sub(1, 30)))
		assert.is_nil(Presence.identity(nil))
	end)
end)

describe("finder helpers", function()
	it("takes only LAN addresses from LOCATION", function()
		assert.equal("10.0.2.160", Finder.location_ip(ssdp("10.0.2.160")))
		assert.is_nil(Finder.location_ip(ssdp("8.8.8.8")))
		assert.is_nil(Finder.location_ip("NOTIFY * HTTP/1.1\r\nLOCATION: http://10.0.2.160/\r\n\r\n"))
		assert.is_true(Finder.usable("192.168.1.20"))
		assert.is_false(Finder.usable("192.168.1.255"))
		assert.is_false(Finder.usable("172.32.0.1"))
	end)
end)

-- A LAN: consoles by address, each { id, name, awake }; other DIAL servers by address.
local function lan(env, consoles, others)
	local f
	local conn = {}
	env.net = {
		create = function(b, address) conn[b] = address end,
		connect = function(b) env.after(0.05, function() f:status(b, "ONLINE") end) end,
		disconnect = function() end,
		send = function(b, _, data)
			local to = conn[b]
			local function reply(d) env.after(0.1, function() f:received(b, d) end) end
			if b == Finder.SSDP then
				for ip, c in pairs(consoles) do if c.awake then reply(ssdp(ip)) end end
				for _, ip in ipairs(others or {}) do reply(ssdp(ip)) end
			elseif to == Finder.BROADCAST then
				for _, c in pairs(consoles) do if c.awake then reply(dd01(c.id, c.name)) end end
			elseif consoles[to] and consoles[to].awake then
				reply(dd01(consoles[to].id, consoles[to].name))
			end
			assert.is_truthy(data)
		end,
	}
	f = Finder.new(env)
	return f
end

describe("finder", function()
	it("hears every awake console on the broadcast", function()
		local env = fake.new()
		local f = lan(env, { ["10.0.2.160"] = { id = ID, name = "XBOX", awake = true },
			["10.0.2.161"] = { id = OTHER, name = "Den", awake = true } })
		local got
		f:where(function(list) got = list end)
		env.run(3)
		assert.equal(2, #got)
	end)
	it("locates consoles among DIAL servers and remembers what is not one", function()
		local env = fake.new()
		local f = lan(env, { ["10.0.2.160"] = { id = ID, name = "XBOX", awake = true } }, { "10.0.2.50" })
		local got
		f:locate(function(list) got = list end)
		env.run(10)
		assert.equal(1, #got)
		assert.same({ ip = "10.0.2.160", live_id = ID, name = "XBOX" }, got[1])
		assert.equal(1, f.not_console["10.0.2.50"].strikes)
		assert.is_nil(f.not_console["10.0.2.50"].till)
		f:locate(function() end)
		env.run(10)
		assert.is_truthy(f.not_console["10.0.2.50"].till)
	end)
	it("survives one lost broadcast", function()
		local env = fake.new()
		local f = lan(env, { ["10.0.2.160"] = { id = ID, name = "XBOX", awake = true } })
		local send, n = env.net.send, 0
		env.net.send = function(...) n = n + 1 if n > 1 then return send(...) end end
		local got
		f:where(function(list) got = list end)
		env.run(3)
		assert.equal(1, #got)
	end)
	it("finds nothing when every console sleeps", function()
		local env = fake.new()
		local f = lan(env, { ["10.0.2.160"] = { id = ID, name = "XBOX", awake = false } })
		local a, b
		f:where(function(list) a = list end)
		f:locate(function(list) b = list end)
		env.run(10)
		assert.same({}, a)
		assert.same({}, b)
	end)
end)

-- follow.lua over a scripted finder.
local function follower(props, where, located)
	local env = fake.new()
	local seen = { ip = {}, id = {}, moved = 0 }
	env.live_id = function() return props.live_id end
	env.ip = function() return props.ip end
	env.set_live_id = function(id) props.live_id = id seen.id[#seen.id + 1] = id end
	env.set_ip = function(ip) props.ip = ip seen.ip[#seen.ip + 1] = ip end
	env.status = function(t) seen.status = t end
	env.moved = function() seen.moved = seen.moved + 1 end
	local finder = {
		where = function(_, cb) env.after(1, function() cb(where()) end) end,
		locate = function(_, cb) env.after(3, function() cb(located()) end) end,
	}
	return Follow.new(env, finder), env, seen
end
local function one(ip, id) return function() return { { ip = ip, live_id = id or ID, name = "XBOX" } } end end
local function none() return {} end

describe("follow", function()
	it("fills an empty Live ID and IP Address from the only console", function()
		local props = {}
		local fw, env, seen = follower(props, none, one("10.0.2.160"))
		fw:start()
		env.run(5)
		assert.equal(ID, props.live_id)
		assert.equal("10.0.2.160", props.ip)
		assert.matches("found XBOX", seen.status)
	end)
	it("lists several consoles and picks none", function()
		local props = {}
		local fw, env, seen = follower(props, none, function()
			return { { ip = "10.0.2.160", live_id = ID, name = "XBOX" }, { ip = "10.0.2.161", live_id = OTHER, name = "Den" } }
		end)
		fw:start()
		env.run(5)
		assert.is_nil(props.live_id)
		assert.matches("2 consoles", seen.status)
		assert.matches(OTHER, seen.status)
	end)
	it("searches again every minute while empty", function()
		local props = {}
		local n = 0
		local fw, env = follower(props, none, function() n = n + 1 return {} end)
		fw:start()
		env.run(Follow.IDLE_SEARCH * 3 + 5)
		assert.equal(4, n)
	end)
	it("fills only the IP Address of a typed Live ID", function()
		local props = { live_id = ID }
		local fw, env, seen = follower(props, none, function()
			return { { ip = "10.0.2.161", live_id = OTHER, name = "Den" }, { ip = "10.0.2.160", live_id = ID, name = "XBOX" } }
		end)
		fw:start()
		env.run(5)
		assert.equal("10.0.2.160", props.ip)
		assert.same({}, seen.id)
	end)
	it("never adopts another console's address", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local fw, env, seen = follower(props, function() return { { live_id = OTHER, name = "Den" } } end, one("10.0.2.161", OTHER))
		fw:find("test")
		env.run(5)
		assert.equal("10.0.2.160", props.ip)
		assert.matches("only other consoles", seen.status)
	end)
	it("a silence that is a move is not a sleep, and the new address is taken", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local fw, env, seen = follower(props, one(nil), one("10.0.2.170"))
		local elsewhere
		fw:confirm(function(e) elsewhere = e end)
		env.run(6)
		assert.is_true(elsewhere)
		assert.equal("10.0.2.170", props.ip)
		assert.equal(1, seen.moved)
	end)
	it("a silence everywhere is a sleep", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local fw, env = follower(props, none, none)
		local elsewhere
		fw:confirm(function(e) elsewhere = e end)
		env.run(6)
		assert.is_false(elsewhere)
	end)
	it("retries soon after a lookup that missed the console", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local n = 0
		local fw, env = follower(props, none, function() n = n + 1 return {} end)
		for _ = 1, 12 do fw:find("test") env.run(1) end
		assert.equal(2, n)
	end)
	it("an unknown reading with both set is no reason to search (#25)", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local n = 0
		local fw, env = follower(props, function() n = n + 1 return {} end, none)
		fw:check("unknown")
		env.run(5)
		assert.equal(0, n)
	end)
	it("checks for a move at most every MOVED_CHECK s", function()
		local props = { live_id = ID, ip = "10.0.2.160" }
		local n = 0
		local fw, env = follower(props, function() n = n + 1 return {} end, none)
		for _ = 1, 20 do fw:check() env.run(1) end
		assert.equal(2, n)
	end)
end)

describe("monitor with follow", function()
	local function rig(elsewhere)
		local env = fake.new()
		local reports = {}
		local pr = { check = function() end }
		local m = Monitor.new(env, pr, function(s, origin) reports[#reports + 1] = s or origin end)
		m.follow = { confirm = function(_, cb) env.after(1, function() cb(elsewhere) end) end,
			check = function() end, find = function() end }
		return m, env, reports
	end
	it("does not report a sleep when the console answers elsewhere", function()
		local m, env, reports = rig(true)
		m:result("awake")
		m:result("asleep") m:result("asleep")
		env.run(2)
		assert.same({ "awake" }, reports)
	end)
	it("reports a sleep confirmed everywhere", function()
		local m, env, reports = rig(false)
		m:result("awake")
		m:result("asleep") m:result("asleep")
		env.run(2)
		assert.same({ "awake", "asleep" }, reports)
	end)
	it("confirms a sleep read after a loss too", function()
		local m, env, reports = rig(true)
		m:result("unknown")
		m:result("asleep")
		env.run(2)
		assert.same({ "lost" }, reports)
	end)
	it("holds its state while a moved console reconnects", function()
		local m, _, reports = rig(false)
		m:result("awake")
		m:moved()
		for _ = 1, Monitor.MOVE_HOLD do m:result("unknown") end
		assert.same({ "awake" }, reports)
		m:result("awake")
		m:result("unknown")
		assert.same({ "awake", "lost" }, reports)
	end)
end)

describe("follow with other devices", function()
	it("does not claim a console another device holds", function()
		local props = {}
		local fw, env, seen = follower(props, none, one("10.0.2.160"))
		env.claimed = function() return { [ID] = true } end
		fw:find("test")
		env.run(5)
		assert.is_nil(props.live_id)
		assert.matches("other devices", seen.status)
	end)
	it("claims the free one of two", function()
		local props = {}
		local fw, env = follower(props, none, function()
			return { { ip = "10.0.2.160", live_id = ID, name = "XBOX" }, { ip = "10.0.2.161", live_id = OTHER, name = "Den" } }
		end)
		env.claimed = function() return { [ID] = true } end
		fw:find("test")
		env.run(5)
		assert.equal(OTHER, props.live_id)
		assert.equal("10.0.2.161", props.ip)
	end)
end)
