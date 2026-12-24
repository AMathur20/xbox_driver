# fake_xbox — Clean-Room Xbox Series X SmartGlass Simulator

`fake_xbox.py` is a self-contained UDP SmartGlass simulator written using only the Python standard library and `cryptography` (no external OpenXbox runtime dependencies). It allows end-to-end testing of the SmartGlass wire protocol, `tools/local_bridge.py`, and driver test suites against a deterministic local console on loopback UDP.

## Quick Start

```bash
python3 tools/fake_xbox/fake_xbox.py \
    --port 5050 --control 5051 --bind 127.0.0.1 \
    [--loss P] [--seed S] [--linger S] [--fragment-every N] [--status-every S] \
    [--input-warmup S] [--broadcast-disconnect-delay S] [--liveid ID] [--name NAME]
```

Run the simulator unit tests:

```bash
python3 -m unittest discover -s tools/fake_xbox -p 'test_fake_xbox.py' -v
```

One log line per event is written to stdout. `--seed` fixes the console's ephemeral P-256 key, UUID, packet-loss rolls, and IV draws. `--bind` defaults to `127.0.0.1`.

## Protocol Behavior Modeled

- **Discovery & Wake:** Answers `0xDD00` (`DiscoveryRequest`) with `0xDD01` (`DiscoveryResponse`) carrying flags `0x6` (anonymous and authenticated allowed), device type XboxOne, console name (default `XBOX`), and a self-signed P-256 X.509 certificate whose CN is the Live ID (default `FD00112233445566`). Handles `0xDD02` (`PowerOn`) local wake packets.
- **Encrypted Handshake (`0xCC00` / `0xCC01`):** Performs NIST P-256 ECDH + SHA-512 KDF + AES-128-CBC + HMAC-SHA-256 decryption and returns `ConnectResponse` (`Success`, `NotPaired`, incrementing `participant_id`). Every `ConnectRequest` opens a new session.
- **Session & Framing (`0xD00D`):**
  - Acks `need_ack` messages on channel `0x1000000000000000` and handles `LocalJoin`, `StartChannelRequest`/`StartChannelResponse` (channel IDs starting at `148`), `Disconnect`, and `PowerOff` (`0x0039`).
  - Sends `ConsoleStatus` (`0x001E`, Dashboard focused by default) shortly after `ConnectResponse` and periodically every `--status-every` seconds (default `30s`), optionally fragmented into two `need_ack` fragments every `--fragment-every` messages.
  - Emits a 3 s heartbeat `Ack`, resends unacked messages every 1 s up to 5 times, and expires idle sessions after `--linger` seconds (default `10s`).
- **Channels & Input:**
  - Supports `SystemInput`, `SystemInputTVRemote`, `SystemMedia`, `SystemText`, and `SystemBroadcast`.
  - Records `Gamepad` (`0x0F0A`) presses as `applied` events on transition from `Clear` (`0`) to a button mask (with optional `--input-warmup` modeling).
  - Models the Series X `SystemBroadcast` lockout behavior: if a session opens `SystemBroadcast`, presses are held until teardown and subsequent `ConnectRequest` packets are queued until teardown (plus optional `--broadcast-disconnect-delay`).
  - Handles `MediaCommand` (`0x0F01`), `MediaState` (`0x0F03`), `MediaControllerRemoved` (`0x0F00`), and `SystemText` (`0x0F2B` / `0x0F2C` / `0x0F34` / `0x0F35`) flows.
- **Power & Packet Loss:** `sleep` closes active sessions and makes the console silent until `wake`. `--loss P` drops inbound and outbound datagrams with probability `P` using the seeded RNG.

## Control Port

When `--control PORT` is set, the simulator exposes a JSON-lines control interface on both TCP (one JSON reply line per request line) and UDP (one reply datagram per request datagram). Every reply includes `"ok"`.

| Request | Reply |
|---|---|
| `{"cmd":"sleep"}` / `{"cmd":"wake"}` | `{"ok":true,"asleep":true/false}` |
| `{"cmd":"events","since":N}` (`N` default `0`) | `{"ok":true,"events":[...],"next":M}` |
| `{"cmd":"sessions"}` | `{"ok":true,"asleep":b,"queued":n,"sessions":[...]}` |
| `{"cmd":"reset"}` | `{"ok":true}` — clears sessions/events/queue and wakes while preserving `loss`, `seed`, and `linger` |
| `{"cmd":"loss","p":0.3}` | `{"ok":true,"loss":0.3}` |
| `{"cmd":"console_status","active_titles":[...]}` | `{"ok":true,"sent":N}` — updates active titles (optional) and pushes `ConsoleStatus` |
| `{"cmd":"media_state",...}` | `{"ok":true,"sent":N}` — pushes a `MediaState` update to active `SystemMedia` sessions |
| `{"cmd":"media_removed"}` | `{"ok":true,"sent":N}` — pushes `MediaControllerRemoved` |
| `{"cmd":"text_prompt",...}` | `{"ok":true,"text_session_id":ID,"sent":N}` — pushes `SystemTextConfiguration` |
