-- Unit tests for xbox/media_state.lua (ConsoleStatus and MediaState normalizer).
package.path = "src/xbox_driver/?.lua;tests/?.lua;" .. package.path
local MediaState = require("xbox.media_state")

describe("xbox.media_state", function()
	it("normalizes ConsoleStatus with OS version and focused title", function()
		local cs = MediaState.parse_console_status({
			major_version = 10,
			minor_version = 0,
			build_number = 26100,
			locale = "en-US",
			active_titles = {
				{ title_id = 714681658, aum = "Xbox.Dashboard!App", has_focus = false, title_location = 1 },
				{ title_id = 2043073184, aum = "Microsoft.HaloInfinite!App", has_focus = true, title_location = 0 },
			},
		})
		assert.are.equal("10.0.26100", cs.os_version)
		assert.are.equal("en-US", cs.locale)
		assert.is_table(cs.focus_title)
		assert.are.equal(2043073184, cs.focus_title.title_id)
		assert.are.equal(2, #cs.active_titles)
	end)

	it("normalizes MediaState with 100ns tick conversion and metadata extraction", function()
		-- 120 seconds = 120 * 1e7 ticks = 1,200,000,000
		local ms = MediaState.parse_media_state({
			title_id = 371594669,
			aum = "4DF9E0F8.Netflix!App",
			asset_id = "ep-1",
			media_type = 2, -- video
			sound_level = 2,
			enabled_commands = 0xFFFF,
			playback_status = 3, -- playing
			rate = 1.0,
			position = 1200000000,
			media_start = 0,
			media_end = 36000000000, -- 3600s
			min_seek = 0,
			max_seek = 36000000000,
			metadata = {
				{ name = "title", value = "Stranger Things" },
				{ name = "subtitle", value = "Chapter One" },
			},
		}, 1765220100)

		assert.are.equal(371594669, ms.title_id)
		assert.are.equal("video", ms.media_type)
		assert.are.equal("playing", ms.playback_status)
		assert.near(120, ms.position_s, 0.01)
		assert.near(3600, ms.duration_s, 0.01)
		assert.are.equal("Stranger Things", ms.title)
		assert.are.equal("Chapter One", ms.subtitle)
		assert.are.equal(1765220100, ms.updated_at)
	end)

	it("returns a clean idle snapshot from empty()", function()
		local e = MediaState.empty()
		assert.are.equal("none", e.media_type)
		assert.are.equal("stopped", e.playback_status)
		assert.are.equal(0, e.position_s)
		assert.are.equal(0, e.duration_s)
	end)
end)
