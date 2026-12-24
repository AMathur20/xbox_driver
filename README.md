# Control4 Xbox Driver (`xbox_driver`)

An **IP-only**, open-source, clean-room **Control4 OS 3.4.1+ / OS 4** driver for **Xbox Series X**, **Xbox Series S**, and **Xbox One** consoles — combining local **SmartGlass (UDP 5050)** control with **Xbox Live / XCCS HTTPS** cloud integration (including optional Cloud Wake / Sleep via Microsoft sign-in).

- **Creator:** `amathur20`
- **Model / Package:** `xbox_driver` (`dist/xbox_driver.c4z`)
- **Version:** `2.0.0`
- **Control Method:** IP-only (SmartGlass UDP 5050 + Xbox Live / XCCS HTTPS)
- **Minimum Control4 OS:** `3.4.1` (OS 3.4.1+ & OS 4)
- **License:** Apache License 2.0 (see [LICENSE](LICENSE) and [NOTICE](NOTICE))

> **Project & Testing Status:** Local SmartGlass (UDP 5050), Microsoft Entra ID v2 OAuth sign-in, Xbox Live XCCS (`Launch`, `TurnOff`, `WakeUp`), and the HTML5 WebView UI have been live-tested against a real Xbox Series X via `tools/local_bridge.py`. Live hardware validation on a physical Control4 Director, Composer Pro, Halo remote, and Control4 touchscreens is currently in progress.

---

## Features

### IP-Only Local Control & Automatic DHCP Recovery
- Native **Xbox SmartGlass (UDP 5050)** protocol with ephemeral NIST P-256 ECDH key exchange, AES-128-CBC encryption, and HMAC-SHA256 authentication.
- Automatic LAN console discovery (`Discover Consoles`) via UDP broadcast and SSDP DIAL.
- Automatic IP change recovery matched by console **Live ID**, preventing false room shutdowns when DHCP leases renew.
- Full button control (`A`, `B`, `X`, `Y`, D-pad, `View`, `Menu`, `Xbox`, `LB`, `RB`, `LT`, `RT`, `LS`, `RS`), media transport (`Play`, `Pause`, `Stop`, `Next`, `Previous`, `Fast Forward`, `Rewind`, `Channel Up/Down`, `Seek`), and on-screen keyboard input (`SystemText`).

### Full HTML5 Virtual Controller & Composer Pro Interactive Preview
- Responsive dark-themed HTML5 WebView (`controller://driver/xbox_driver/remote/index.html`) for Control4 **T3/T4/T5 touchscreens** and **iOS / Android mobile apps** — zero external CDN dependencies.
- Three tabs:
  - **Controls:** Full gamepad layout (including `LS` and `RS`), swipe/tap touchpad mode, media transport strip, live Xbox keyboard entry bar, and an integrated **Room Volume** dock that automatically greys out with exact status messages:
    - `"The Xbox isn't selected in this room"` when the room is off or watching another source.
    - `"No Volume Control"` when the room has no volume endpoint.
  - **Games & Apps:** Searchable/filterable installed games and apps with artwork tiles (automatically refreshed when opening the Controller or selecting the Games tab), one-tap launching, and drive storage gauge.
  - **People:** Signed-in profile card (gamerpic, gamertag, gamerscore, latest achievement), online/offline friends list with offline `"Last seen X ago"` timestamps, and status badges for up to **4 monitored gamers** (reporting `"Not on the friends list"` if a configured gamer is not on the signed-in account's friends list).
- **Composer Pro Interactive Preview Tab:** Test controls, browse games/apps, sign in via QR code, and inspect live status directly inside Composer Pro without a physical touchscreen (visibility-gated so inspecting Composer never wakes rooms or the console).

### Native Halo Remote & Navigator Favorites (3-Proxy Architecture)
- Works seamlessly on **Control4 Halo / Halo Touch** remotes, SR-260 / Neeo remotes, touchscreens, and mobile apps.
- Browse installed **Games** and **Apps** natively under Watch, view **Now Playing** title/artwork/progress, and pin individual games or streaming apps as **Navigator Room Favorites**.
- Dynamic Navigator icons automatically adapt to **Xbox Series X**, **Xbox Series S**, generic **Xbox**, and active **Playing** states.

### IP-Only Power Control (LAN SmartGlass + Xbox Cloud)
- **Wake from Sleep:** Set the Xbox console to **Settings → General → Power options → Sleep**. The driver supports **Power On Method** (`Network and Cloud` default, `Network only`, or `Cloud only`), combining **LAN SmartGlass (`0xDD02` unicast + broadcast)** wake with **Xbox Live XCCS cloud wake** (when signed in).
- **Power Off, Toggle & Restart:** Supports cloud `TurnOff`/`Reboot`, local SmartGlass `PowerOff`, the **`Power Toggle`** programming command, overnight `SystemUpdate` protection, and independent **`Room Off Turns Off Xbox`** control.

### Xbox Live Cloud Integration & Automation
- **Dual-Mode OAuth 2.0 Device Code + QR Sign-In:** Zero-config default using Microsoft's public Xbox Entra ID v2 client ID (`1f907974-e22b-4810-a9de-d9647380c97e`), plus an optional **`OAuth Client ID Override`** property for custom Azure Entra ID App Registrations (or legacy 16-hex Live Connect client IDs).
- **Achievements:** Real-time unlock events and persisted variables (`LAST_ACHIEVEMENT*`), polled every 1 min while gaming / 15 min idle, suppressing stale unlocks and spacing simultaneous unlocks 2 seconds apart.
- **4-Gamer Presence Monitoring:** Track up to 4 Xbox accounts (`Gamer 1`–`Gamer 4`) with `Came Online`, `Went Offline`, `Started Gaming`, and `Stopped Gaming` events, local-console fast-path updates, offline `"Last seen X ago"` friend timestamps, and `"Not on the friends list"` status when a configured gamer is not on the signed-in account's friends list.
- **Storage Monitoring:** Monitors internal and expansion drives with configurable low-space thresholds (`Off`, `25 GB`–`300 GB`) and +5 GB hysteresis.
- **Multi-Room Automation:** `Auto Room On` (with overnight update suppression), `Auto Room Off` with configurable delay, `Auto Room(s) Select`, `Opening Controls Turns On Room`, and `Show Controller In Watch` (respecting MSP room visibility).
- **Programming Commands (10):** `Power On`, `Power Off`, `Power Toggle`, `Restart`, `Go Home`, `Press Button` (including `LS` and `RS`), `Media Command`, `Launch App`, `Send Text`, and `Reconnect`.

---

## Requirements

| Requirement | Details |
| :--- | :--- |
| **Control4 OS** | Control4 OS **3.4.1 or newer** (including Control4 OS 4; `lua-openssl` is built into Director) |
| **Control Method** | **IP-only** — SmartGlass UDP 5050 (LAN) + Xbox Live / XCCS HTTPS (optional Cloud Wake / Sleep via Microsoft sign-in) |
| **Supported Consoles** | Xbox Series X, Xbox Series S, Xbox One / One S / One X |
| **Network** | Controller and Xbox on the same LAN/VLAN for local SmartGlass UDP 5050 discovery, wake, and control (DHCP reservation recommended; automatic IP recovery supported) |
| **Microsoft Account** | *Optional* — local IP navigation works without sign-in; signing in unlocks Cloud Wake/Sleep/Reboot, Games & Apps launching, Artwork, Achievements, Friends, 4-Gamer monitoring, and Storage alerts |

---

## Architecture Overview

`xbox_driver` uses an **IP-only, 3-proxy Control4 architecture** so Halo remotes, touchscreens, mobile apps, and AV routing all share one clean wiring point:

```text
  [5001: Xbox (media_service, primary)] ──(autobind HDMI/Audio)──┐
                                                                 ├──▶ [5003: Virtual Switcher (avswitch, hidden)]
  [5002: Xbox Controller (uibutton)]    ──(autobind RF_MINI_APP)─┘          │
                                                                           ├──▶ Video Out (HDMI, 2000) ──▶ TV / AVR / Matrix
                                                                           └──▶ Audio Out (Optical/Stereo, 4000)
```

### Repository Layout
```text
.
├── build.sh                        # Validates XML/Lua limits and packages dist/xbox_driver.c4z
├── dist/xbox_driver.c4z            # Prebuilt Control4 driver package (rebuilt anytime via ./build.sh)
├── LICENSE                         # Apache License 2.0
├── NOTICE                          # Third-party attribution (Cory Fair, OpenXbox)
├── CHANGELOG.md                    # Release notes
├── src/xbox_driver/
│   ├── driver.xml                  # IP-only 3-proxy manifest, properties, actions, 10 commands, 31 events
│   ├── driver.lua                  # Director lifecycle, MSP browse/favorites, WebView bridge, dispatcher
│   ├── common/num.lua              # Shared numeric helpers
│   ├── xbox/
│   │   ├── util.lua                # Pure-Lua JSON encoder, ISO-8601, Base64, UUID, form/bool helpers
│   │   ├── sg.lua                  # SmartGlass UDP 5050 framing + P-256 ECDH / AES-128-CBC / HMAC-SHA256
│   │   ├── remote.lua              # SmartGlass session FSM, gamepad, media, text, local power off
│   │   ├── media_state.lua         # ConsoleStatus + MediaState normalizer
│   │   ├── text_input.lua          # SmartGlass SystemText keyboard state machine
│   │   ├── presence.lua            # UDP 5050 discovery probe, cert parser, 0xDD02 unicast + broadcast wake
│   │   ├── monitor.lua             # Continuous LAN presence & sleep confirmation monitor
│   │   ├── finder.lua              # Broadcast + SSDP DIAL + unicast discovery
│   │   ├── follow.lua              # Auto-discovery, Live ID claim dedup, DHCP IP recovery
│   │   ├── http.lua                # C4:url HTTPS wrapper with 4-slot concurrency queue
│   │   ├── auth.lua                # Dual-mode OAuth2 Device Code + XBL + XSTS + encrypted persistence
│   │   ├── power.lua               # IP Power On/Off/Toggle/Reboot (LAN + XCCS) + SystemUpdate gate
│   │   ├── xccs.lua                # XCCS devices, storage (+5 GB hysteresis), installedApps, launch/media
│   │   ├── xbl_catalog.lua         # DisplayCatalog v7.0 artwork LRU cache & game/app classifier
│   │   ├── xbl_social.lua          # Profile, PeopleHub friends (offline Last seen), 4-gamer presence polling
│   │   ├── xbl_achievements.lua    # TitleHub + Achievements polling, persistence, & 2s unlock queue
│   │   └── room.lua                # Multi-room Auto On/Off, volume forwarding & disabled states, Watch visibility
│   └── www/
│       ├── documentation.html      # Self-contained Composer Pro documentation
│       ├── icons/                  # Clean-room PNG/GIF icon pack (16, 32, 70, 90, 300px + playing tabs)
│       └── remote/                 # Self-contained HTML5 WebView SPA + Composer Pro Preview + SVG QR encoder
├── tools/
│   ├── verify.py                   # All-in-one build, XML, Lua 5.1, JS, icon, and .c4z verification suite
│   ├── local_bridge.py             # Standalone desktop WebView bridge for live LAN + Xbox Live testing
│   ├── local_bridge_test.py        # Unit tests for local_bridge.py
│   ├── generate_icons.py           # Clean-room icon pack generator (Pillow)
│   ├── lua_limits.py               # Lua 5.1 local/upvalue static analyzer
│   └── fake_xbox/                  # Local UDP SmartGlass console emulator & unit tests
└── tests/                          # Busted unit test specs & fake Control4 Director harness
```

---

## Xbox Console Setup

Before adding the driver to Control4, configure the following settings on your Xbox console:

1. **Enable Sleep Mode (Required for IP Wake from Standby):**
   - Go to **Settings → General → Power options** and choose **Sleep** (not *Shutdown (energy saving)*).
   - *Note:* Because this driver is **IP-only**, *Shutdown (energy saving)* powers off the console's network stack and disables both LAN SmartGlass (`0xDD02` unicast + broadcast) and Xbox Live XCCS cloud wake.
2. **Enable Remote Features:**
   - Go to **Settings → Devices & connections → Remote features** and check **Enable remote features**.
3. **Configure Xbox App Connections:**
   - Under **Settings → Devices & connections → Remote features → Xbox app preferences**:
     - Select **Allow connections from any device** for frictionless local SmartGlass control (even when not signed in), **or**
     - Select **Only from profiles signed in on this Xbox** and sign in via the driver's Microsoft Account flow so SmartGlass authenticates with your Xbox Live token.
4. **Network:**
   - Wired Ethernet is recommended for fastest wake and lowest latency. A router DHCP reservation is helpful, though the driver automatically detects and follows IP changes using the console's Live ID.

---

## Composer Pro Setup

1. **Install the Driver:**
   - The prebuilt [`dist/xbox_driver.c4z`](dist/xbox_driver.c4z) package is included directly in this repository (and can also be rebuilt anytime via `./build.sh`).
   - Copy `dist/xbox_driver.c4z` to your Composer Pro Drivers directory (typically `Documents\Control4\Drivers`) and add **Xbox (`xbox_driver`)** to the target room.
2. **Wire AV Connections (Virtual Switcher Only):**
   - In **Connections → AV**, expand **`Virtual Switcher`** (proxy `5003`) and connect:
     - **`Video Out` (`2000`, HDMI)** → your TV, AVR, or HDMI Matrix input.
     - **`Audio Out` (`4000`, Digital Optical / Stereo)** → optional separate audio path if not using HDMI audio.
   - Do **not** manually wire `Xbox` (`5001`) or `Xbox Controller` (`5002`) AV connections — they autobind internally to `Virtual Switcher`.
3. **Discover the Console:**
   - Ensure the Xbox is awake, open the **Actions** tab, and click **Discover Consoles** (or enter `Xbox IP Address` / `Live ID` manually in **Properties → Setup**).
   - Verify `Connection` transitions to `Connected` and `Console Name`, `Console Model`, and `Live ID` populate.
4. **Sign In to Microsoft Account (Recommended):**
   - Open the **Preview** tab (or a Navigator touchscreen/app) and click the Account button to scan the on-screen **QR code**, **or** click **Actions → Sign In** in Composer Pro and open the displayed `Sign-In URL` (`https://www.microsoft.com/link`) with the `Sign-In Code`.
   - If your account owns multiple consoles, choose the target console in **Properties → Microsoft Account → Cloud Console**.
5. **Refresh Navigators:**
   - Select **File → Refresh Navigators**. `Xbox` and `Xbox Controller` appear under Watch (controlled by `Show Controller In Watch`, matching rooms where `Xbox` is visible), while `Virtual Switcher` remains automatically hidden.

---

## Dual-Mode OAuth Sign-In

`xbox_driver` supports two OAuth 2.0 Device Code modes controlled by **`OAuth Client ID Override`** under **Properties → Microsoft Account**:

### Mode 1: Default Zero-Config Sign-In (Recommended)
- Leave **`OAuth Client ID Override`** blank.
- The driver uses Microsoft's public Xbox Entra ID v2 client ID (`1f907974-e22b-4810-a9de-d9647380c97e`) via Microsoft Entra ID v2 Device Code (`login.microsoftonline.com/consumers/oauth2/v2.0/devicecode` & `/token`, scope `XboxLive.signin offline_access`, `RpsTicket="d=..."`).
- Click **Sign In**, scan the QR code or visit `https://www.microsoft.com/link`, enter the code, and approve. Tokens are stored in Control4's encrypted `PersistData` and automatically refreshed on a weekly keep-alive schedule.

### Mode 2: Custom Client ID Override (Optional)
If you prefer to use your own Microsoft Entra ID application:
1. Open the [Azure Portal](https://portal.azure.com/) → **Microsoft Entra ID → App registrations → New registration**.
2. Name the app (e.g., `Control4 Xbox Driver`) and select **Personal Microsoft accounts only** (`consumers`). Leave Redirect URI blank.
3. Under **Authentication → Advanced settings**, set **Allow public client flows** to **Yes** and save.
4. Copy the **Application (client) ID** (UUID format `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`) and paste it into **`OAuth Client ID Override`** in Composer Pro.
5. Sign in via **Actions → Sign In** (or supply a legacy 16-hex Live Connect client ID if explicitly desired).

> **Security Note:** OAuth tokens, refresh tokens, device codes, `XBL3.0` headers, and SmartGlass session keys are never written to logs, Composer properties, or UI payloads.

---

## Local Bridge & Desktop Testing (No Control4 Director Required)

You can serve the exact Control4 HTML5 WebView UI and Composer Pro Preview locally on **macOS, Linux, or Windows** and test live against an Xbox Series X on your LAN using `tools/local_bridge.py` (requires Python 3.9+ and `cryptography`):

```bash
# Install the only third-party Python dependency
pip install cryptography

# Auto-discover your Xbox on the LAN and open the WebView UI at http://127.0.0.1:8765/
python3 tools/local_bridge.py

# Or target a specific console IP / custom port (without auto-opening a browser)
python3 tools/local_bridge.py --ip 192.168.1.50 --port 8765 --no-browser
```

- **Controller UI:** `http://127.0.0.1:8765/`
- **Composer Preview Frame:** `http://127.0.0.1:8765/preview.html?apihost=127.0.0.1:8765&driverid=local&apitoken=local`
- **Offline Mock UI Preview (no Xbox needed):** `http://127.0.0.1:8765/?mock=1` (or serve `src/xbox_driver/www/remote/` with `python3 -m http.server 8000` and open `http://127.0.0.1:8000/?mock=1`).
- Tokens and local bridge cache are saved with `0600` permissions in `~/.xbox_c4_bridge.json` by default (`--state-file` overrides the path).

---

## Building the `.c4z` Package

Requires macOS or Linux with `zip`, `xmllint`, and `python3`.

```bash
# Build and validate dist/xbox_driver.c4z
./build.sh
```

`build.sh` validates `src/xbox_driver/driver.xml` with `xmllint`, checks Lua 5.1 local/upvalue limits with `tools/lua_limits.py`, verifies required assets, and packages `dist/xbox_driver.c4z`.

To regenerate the clean-room icon pack (requires Python 3.9+ with Pillow):

```bash
python3 tools/generate_icons.py
```

---

## Running Tests & Verification

```bash
# Run the all-in-one build, XML, JS syntax, Lua 5.1 static lint, icon dimension, and .c4z archive verification suite
python3 tools/verify.py

# Run Lua 5.1 local/upvalue limit checks directly
python3 tools/lua_limits.py --root .

# Run standalone Local Bridge unit tests (requires `cryptography`)
python3 -m unittest tools/local_bridge_test.py -v

# Run FakeXbox SmartGlass emulator unit tests
python3 -m unittest discover -s tools/fake_xbox -p 'test_fake_xbox.py' -v

# Run full Busted unit test suite (when Lua 5.1 / LuaJIT + busted are installed)
busted

# Lint Lua sources (when luacheck is installed)
luacheck src/xbox_driver tests

# Verify WebView JavaScript syntax with Node.js
node --check src/xbox_driver/www/remote/assets/app.js
node --check src/xbox_driver/www/remote/assets/qr.js
```

For full Composer Pro properties, actions, 10 programming commands, 31 events, 36 variables, and troubleshooting guides, see [src/xbox_driver/www/documentation.html](src/xbox_driver/www/documentation.html) (also embedded in Composer Pro's **Documentation** tab) and [CHANGELOG.md](CHANGELOG.md).

---

## License & Credits

Licensed under the **Apache License, Version 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

- **Author:** `amathur20` (`xbox_driver` clean-room IP-only 3-proxy driver, WebView controller UI, Composer Pro preview, Xbox Live cloud suite, icons, and documentation)
- **Upstream Starter Foundation:** Cory Fair ([`corytron/c4-xbox-driver`](https://github.com/corytron/c4-xbox-driver), Apache-2.0) for the open-source Control4 SmartGlass, presence/discovery, and DriverWorks foundation
- **Protocol Reference:** OpenXbox ([`xbox-smartglass-core-python`](https://github.com/OpenXbox/xbox-smartglass-core-python), MIT) for public Xbox SmartGlass protocol documentation

*Xbox, Xbox Series X, Xbox Series S, Xbox One, Xbox Live, and Microsoft are trademarks of Microsoft Corporation. Control4, Composer Pro, Halo, and DriverWorks are trademarks of Snap One, LLC. This open-source project is not affiliated with or endorsed by Microsoft or Snap One.*
