-- Unit tests for xbox/xbl_social.lua (profile, PeopleHub friends, 4-gamer presence & event ordering).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Auth = require("xbox.auth")
local Catalog = require("xbox.xbl_catalog")
local Social = require("xbox.xbl_social")

describe("xbox.xbl_social", function()
	local function setup()
		local env = fake.new()
		local cloud = fake.cloud(env)
		local state = {
			friend_online = false,
			friend_gaming = false,
			friend_game = nil,
		}
		env.answer = function(req)
			if req.url:find("profile.xboxlive.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = {
						profileUsers = {
							{
								id = "2533274799999999",
								settings = {
									{ id = "Gamertag", value = "PlayerOne" },
									{ id = "GameDisplayPicRaw", value = "https://images.example/pic.png" },
									{ id = "Gamerscore", value = "42500" },
								},
							},
						},
					},
				}
			elseif req.url:find("peoplehub.xboxlive.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = {
						people = {
							{
								xuid = "2533274788888888",
								gamertag = "FriendAlpha",
								displayPicRaw = "https://images.example/f1.png",
								presenceState = state.friend_online and "Online" or "Offline",
								presenceText = state.friend_gaming and ("Playing " .. (state.friend_game or "Halo")) or "Offline",
							},
						},
					},
				}
			elseif req.url:find("userpresence.xboxlive.com", 1, true) then
				local devices = {}
				if state.friend_online then
					local titles = {}
					if state.friend_gaming then
						titles[#titles + 1] = { id = "2043073184", name = state.friend_game or "Halo Infinite", placement = "Full" }
					end
					devices[#devices + 1] = { type = "Scarlett", titles = titles }
				end
				return {
					ok = true,
					code = 200,
					json = {
						{
							xuid = "2533274788888888",
							state = state.friend_online and "Online" or "Offline",
							devices = devices,
						},
					},
				}
			end
			return cloud(req)
		end
		env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
		env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
		local auth = Auth.new(env)
		auth:load()
		env.auth = auth
		env.catalog = Catalog.new(env)
		local events = {}
		env.on_profile_updated = function() end
		env.on_friends_updated = function() end
		env.on_gamer_updated = function() end
		env.on_gamer_event = function(slot, key) events[#events + 1] = slot .. ":" .. key end
		local social = Social.new(env)
		return env, social, state, events
	end

	it("suppresses events on baseline poll and enforces strict online/gaming transition ordering", function()
		local env, social, state, events = setup()
		env.auth:creds(function() end)
		env.run(5)

		social:fetch_profile()
		social:fetch_friends()
		env.run(5)

		social:set_gamer_slot(2, "FriendAlpha")
		-- Baseline poll (Offline) -> no events
		social:poll_presence()
		env.run(5)
		assert.same({}, events)

		-- Offline -> Online + Gaming: must fire came_online THEN started_gaming
		state.friend_online = true
		state.friend_gaming = true
		state.friend_game = "Halo Infinite"
		social:poll_presence()
		env.run(5)
		assert.same({ "2:came_online", "2:started_gaming" }, events)

		-- Online + Gaming -> Offline: must fire stopped_gaming THEN went_offline
		state.friend_online = false
		state.friend_gaming = false
		social:poll_presence()
		env.run(5)
		assert.same({ "2:came_online", "2:started_gaming", "2:stopped_gaming", "2:went_offline" }, events)
	end)

	it("populates picker options including (None), self, and friends", function()
		local env, social = setup()
		env.auth:creds(function() end)
		env.run(5)
		social:fetch_profile()
		social:fetch_friends()
		env.run(5)
		local opts = social:get_picker_options()
		assert.are.equal("(None)", opts[1])
		assert.is_truthy(table.concat(opts, ","):find("PlayerOne", 1, true))
		assert.is_truthy(table.concat(opts, ","):find("FriendAlpha", 1, true))
	end)

	it("marks removed non-self gamers as 'Not on the friends list' after friends sync", function()
		local env, social = setup()
		env.auth:creds(function() end)
		env.run(5)
		social:fetch_profile()
		social:fetch_friends()
		env.run(5)
		social:set_gamer_slot(3, "RemovedStranger")
		social:poll_presence()
		env.run(5)
		local st = social:get_state()
		assert.are.equal("Not on the friends list", st.gamers[3].status_text)
	end)
end)
