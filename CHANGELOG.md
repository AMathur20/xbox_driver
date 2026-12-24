# Changelog

All notable changes to `xbox_driver` (`amathur20/xbox_driver`) are documented in this file.

## 2.0.0 (2026-12-23)

Initial public release of `xbox_driver` (`xbox_driver.c4z`), an IP-only, 3-proxy Control4 driver for Xbox Series X/S and Xbox One consoles with a modern HTML5 Navigator WebView UI, Xbox Live cloud integration, and a standalone local desktop bridge.

### Added

- **3-Proxy Control4 Driver Architecture (`src/xbox_driver/`):**
  - `Xbox` (`5001`, Media Service / Game Console proxy), `Xbox Controller` (`5002`, UIButton / WebView proxy), and `Virtual Switcher` (`5003`, AVSwitch proxy) packaged into `dist/xbox_driver.c4z` via `./build.sh`.
  - Multi-room automation (`Auto Room On`, `Auto Room Off`, `Opening Controls Turns On Room`), automatic LAN console discovery, and automatic DHCP IP recovery matched by Live ID.
- **Xbox SmartGlass Local Control (UDP 5050):**
  - Discovery (`0xDD00`/`0xDD01`), local wake (`0xDD02`), P-256 ECDH + SHA-512 KDF + AES-128-CBC + HMAC-SHA256 encrypted sessions, and bounded packet reassembly.
  - Dedicated channels (`SystemInput`, `SystemInputTVRemote`, `SystemMedia`, `SystemText`) supporting D-pad, face buttons, bumpers, analog triggers, touchpad swipe/tap, media transport + seek, on-screen keyboard input, live `ConsoleStatus` & `MediaState`, and local `PowerOff`.
- **Xbox Live Cloud Integration:**
  - Microsoft Entra ID v2 Device Code OAuth sign-in with QR code modal, zero-config default public Xbox client ID, optional custom Azure Client ID override, automatic token refresh, and XBL/XSTS authentication.
  - XCCS v4 remote management (`WakeUp`, `TurnOff`, `Reboot`, installed Games & Apps, storage drives, and direct title launch).
  - Profile (gamertag, gamerpic, gamerscore), PeopleHub friends & UserPresence status (online/in-game/last seen), recent Achievements, and DisplayCatalog box artwork caching.
- **HTML5 Navigator WebView UI & Composer Preview (`src/xbox_driver/www/remote/`):**
  - Responsive touch remote, quick media controls, Games & Apps library launcher, Storage overview, Profile/Friends/Achievements views, QR Sign-in modal, on-screen keyboard prompt, room volume dock, and Composer Pro `preview.html` support.
- **Standalone Local Bridge (`tools/local_bridge.py`):**
  - Local HTTP + Socket.IO/SSE bridge for running the real Control4 WebView UI from a desktop browser directly against a real Xbox on LAN and Xbox Live without a Control4 controller.
- **Verification & Simulation Tooling:**
  - Self-contained clean-room SmartGlass UDP simulator (`tools/fake_xbox/fake_xbox.py`) using Python stdlib + `cryptography`.
  - End-to-end verification and integration test suites (`tools/verify.py`, `tools/fake_xbox/test_fake_xbox.py`, `tools/local_bridge_test.py`) and Lua 5.1 local/upvalue checker (`tools/lua_limits.py`).

### Attribution

This project builds upon the open-source Control4 Xbox driver foundation by Cory Fair ([`corytron/c4-xbox-driver`](https://github.com/corytron/c4-xbox-driver), Apache License 2.0) and references the SmartGlass wire protocol documented by OpenXbox ([`xbox-smartglass-core-python`](https://github.com/OpenXbox/xbox-smartglass-core-python), MIT License). See [LICENSE](LICENSE) and [NOTICE](NOTICE) for full attribution details.
