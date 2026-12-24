-- Unit tests for xbox/xbl_catalog.lua (DisplayCatalog artwork LRU cache & game classifier).
package.path = "src/xbox_driver/?.lua;tests/?.lua;tests/helpers/?.lua;" .. package.path
local fake = require("helpers.fake_env")
local Auth = require("xbox.auth")
local Catalog = require("xbox.xbl_catalog")

describe("xbox.xbl_catalog", function()
	local function setup()
		local env = fake.new()
		local cloud = fake.cloud(env)
		env.answer = function(req)
			if req.url:find("displaycatalog.mp.microsoft.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = {
						Products = {
							{
								ProductId = "9PP5G1F0C2B6",
								LocalizedProperties = {
									{
										ProductTitle = "Halo Infinite",
										Images = {
											{ ImagePurpose = "Tile", Uri = "//store-images.s-microsoft.com/tile.png" },
											{ ImagePurpose = "BoxArt", Uri = "//store-images.s-microsoft.com/boxart.png" },
										},
									},
								},
							},
						},
					},
				}
			elseif req.url:find("titlehub.xboxlive.com", 1, true) then
				return {
					ok = true,
					code = 200,
					json = {
						titles = {
							{
								titleId = "2043073184",
								name = "Halo Infinite",
								type = "Game",
								displayImage = "https://store-images.s-microsoft.com/halo.png",
							},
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
		return env, Catalog.new(env)
	end

	it("classifies Home, Settings, Store, and media apps as non-games and games as games", function()
		local _, cat = setup()
		assert.is_false(cat:is_game({ title_id = 714681658, name = "Home" }))
		assert.is_false(cat:is_game({ aum = "Xbox.Dashboard_8wekyb3d8bbwe!App" }))
		assert.is_false(cat:is_game({ name = "Netflix" }))
		assert.is_false(cat:is_game({ name = "YouTube" }))
		assert.is_false(cat:is_game({ name = "Spotify" }))
		assert.is_false(cat:is_game({ name = "Settings" }))
		assert.is_true(cat:is_game({ name = "Halo Infinite", is_game = true }))
		assert.is_true(cat:is_game({ name = "Forza Horizon 5", content_type = "Game" }))
	end)

	it("resolves DisplayCatalog BoxArt, normalizes // to https:, and caches results", function()
		local env, cat = setup()
		local map
		cat:resolve_products({ "9PP5G1F0C2B6" }, function(m) map = m end)
		env.run(5)
		assert.are.equal("https://store-images.s-microsoft.com/boxart.png", map["9PP5G1F0C2B6"])
		assert.are.equal("https://store-images.s-microsoft.com/boxart.png", cat:get_cached_art("9PP5G1F0C2B6"))

		-- Second call hits cache without another HTTP request
		local before = env.count("displaycatalog")
		cat:resolve_products({ "9PP5G1F0C2B6" }, function(m) map = m end)
		env.run(2)
		assert.are.equal(before, env.count("displaycatalog"))
	end)

	it("resolves title metadata via TitleHub", function()
		local env, cat = setup()
		-- Prime auth xuid first
		env.auth:creds(function() end)
		env.run(5)
		local info
		cat:resolve_title(2043073184, function(res) info = res end)
		env.run(5)
		assert.is_table(info)
		assert.are.equal("Halo Infinite", info.name)
		assert.is_true(info.is_game)
	end)
end)
