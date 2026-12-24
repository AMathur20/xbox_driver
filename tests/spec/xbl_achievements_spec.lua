-- Unit tests for xbox/xbl_achievements.lua (polling cadence, 2s unlock queue, age suppression).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Auth = require("xbox.auth")
local Achievements = require("xbox.xbl_achievements")

describe("xbox.xbl_achievements", function()
	local function setup()
		local env = fake.new()
		local cloud = fake.cloud(env)
		local util = require("xbox.util")
		local function iso(t)
			local s = util.date_of(t)
			local r = t % 86400
			return string.format("%sT%02d:%02d:%02dZ", s, math.floor(r / 3600), math.floor(r % 3600 / 60), r % 60)
		end

		local unlock_list = {}
		env.answer = function(req)
			if req.url:find("titlehub.xboxlive.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = {
						titles = {
							{ titleId = "2043073184", name = "Halo Infinite", achievement = { currentAchievements = 12 } },
						},
					},
				}
			elseif req.url:find("achievements.xboxlive.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = { achievements = unlock_list },
				}
			end
			return cloud(req)
		end
		env.data.rt, env.data.rt_at = "RT0", tostring(env.t)
		env.data.keepalive_due = tostring(env.t + Auth.KEEPALIVE)
		local auth = Auth.new(env)
		auth:load()
		env.auth = auth

		local fired = {}
		env.on_achievement = function(a)
			fired[#fired + 1] = { t = env.t, name = a.name, gamerscore = a.gamerscore }
		end
		local ach = Achievements.new(env)
		return env, ach, unlock_list, fired, iso
	end

	it("spaces simultaneous achievement unlocks 2s apart and ignores stale pre-signin unlocks", function()
		local env, ach, unlock_list, fired, iso = setup()
		env.auth:creds(function() end)
		env.run(5)

		local signed_in_at = env.t
		ach:start(signed_in_at)
		-- Old achievement before sign-in should be suppressed; two recent unlocks should fire 2s apart
		unlock_list[1] = {
			id = "old-1",
			name = "Ancient",
			description = "Earned long ago",
			progressState = "Achieved",
			progression = { timeUnlocked = iso(signed_in_at - 7200) },
			rewards = { { type = "Gamerscore", value = "10" } },
			rarity = { currentPercentage = 50.0 },
		}
		unlock_list[2] = {
			id = "new-1",
			name = "First Blood",
			description = "Win first match",
			progressState = "Achieved",
			progression = { timeUnlocked = iso(signed_in_at + 10) },
			rewards = { { type = "Gamerscore", value = "25" } },
			rarity = { currentPercentage = 12.4 },
		}
		unlock_list[3] = {
			id = "new-2",
			name = "Double Kill",
			description = "Win two matches",
			progressState = "Achieved",
			progression = { timeUnlocked = iso(signed_in_at + 11) },
			rewards = { { type = "Gamerscore", value = "50" } },
			rarity = { currentPercentage = 5.1 },
		}

		env.run(15)
		ach:poll_now()
		env.run(10)

		assert.are.equal(2, #fired)
		assert.is_true(fired[2].t - fired[1].t >= Achievements.FIRE_GAP_SEC - 0.01)
		assert.is_table(ach:get_last())
	end)

	it("reloads persisted last achievement from store on init", function()
		local env = fake.new()
		env.store.set(Achievements.STORE_KEY, '{"name":"Saved Unlock","game":"Halo Infinite","gamerscore":50,"rarity":"4.2%"}')
		local ach = Achievements.new(env)
		local last = ach:get_last()
		assert.is_table(last)
		assert.are.equal("Saved Unlock", last.name)
		assert.are.equal("Halo Infinite", last.game)
		assert.are.equal(50, last.gamerscore)
	end)
end)
