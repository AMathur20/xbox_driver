#!/usr/bin/env python3
"""Comprehensive QA & integration verifier for Control4 Xbox Series X driver (xbox_driver).

Checks:
  1. xmllint + XML contract audit on src/xbox_driver/driver.xml
  2. Lua 5.1 syntax, balanced blocks, forbidden 5.2+/5.3 operators, locals/upvalues limits,
     zero C4 calls in xbox/*.lua (except http.lua), zero C4:JsonEncode, secret redaction,
     require() resolution, and cross-module API contract alignment
  3. JS syntax (`node --check`) + Node functional tests for qr.js and app.js
  4. Pillow pixel-dimension & format verification for all 14 icons (+ cleanup of stale starter assets)
  5. HTML well-formedness, zero external CDN asset loads, visibility-gated preview.html, ES5 boot watchdog
  6. Legal / documentation files presence (LICENSE, NOTICE, README.md, documentation.html)
  7. FakeXbox Python unittest suite
  8. ./build.sh execution and dist/xbox_driver.c4z archive integrity & manifest verification

Exit code 0 if all checks pass, 1 otherwise.
"""

import argparse
from html.parser import HTMLParser
import os
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DRIVER_DIR = os.path.join(ROOT, "src", "xbox_driver")
WWW_DIR = os.path.join(DRIVER_DIR, "www")
C4Z_PATH = os.path.join(ROOT, "dist", "xbox_driver.c4z")

REQUIRED_ICONS = [
    ("icons/device_sm.gif", "GIF", (16, 16)),
    ("icons/device_lg.gif", "GIF", (32, 32)),
    ("icons/70x70/xbox.png", "PNG", (70, 70)),
    ("icons/90x90/xbox.png", "PNG", (90, 90)),
    ("icons/300x300/xbox.png", "PNG", (300, 300)),
    ("icons/70x70/xbox_series_x.png", "PNG", (70, 70)),
    ("icons/90x90/xbox_series_x.png", "PNG", (90, 90)),
    ("icons/300x300/xbox_series_x.png", "PNG", (300, 300)),
    ("icons/70x70/xbox_series_s.png", "PNG", (70, 70)),
    ("icons/90x90/xbox_series_s.png", "PNG", (90, 90)),
    ("icons/300x300/xbox_series_s.png", "PNG", (300, 300)),
    ("icons/tabs/70x70/xbox_playing.png", "PNG", (70, 70)),
    ("icons/tabs/90x90/xbox_playing.png", "PNG", (90, 90)),
    ("icons/tabs/300x300/xbox_playing.png", "PNG", (300, 300)),
]

REQUIRED_MODULES = {
    "xbox/util.lua": [
        "iso_to_epoch", "date_of", "json_str", "json_encode", "EMPTY_ARRAY",
        "url_encode", "form", "uuid", "snippet", "to_bool", "trim", "b64_encode", "b64_decode",
    ],
    "xbox/room.lua": ["new"],
    "xbox/sg.lua": [
        "CHANNEL_CORE", "CHANNEL_ACK", "BUTTONS", "MEDIA", "SERVICES", "MSG_TYPES", "ANDROID_JOIN",
        "u64", "u64_num", "u64_ticks_to_sec", "same_channel", "power_on", "parse_discovery",
        "crypto_new", "crypto_from_secret", "connect_request", "encode", "decode", "reassemble",
    ],
    "xbox/media_state.lua": ["parse_console_status", "parse_media_state", "empty"],
    "xbox/text_input.lua": ["new", "on_config", "on_ack", "on_done", "send_text", "cancel", "reset", "is_active", "state"],
    "xbox/remote.lua": [
        "new", "open", "close", "received", "on_power", "set_keep_open",
        "press", "gamepad", "media", "send_text", "cancel_text", "power_off", "is_ready", "get_diagnostics",
    ],
    "xbox/presence.lua": ["power_on_packet", "discovery_info", "wake_local"],
    "xbox/monitor.lua": ["new", "start", "stop", "moved", "result", "tell"],
    "xbox/finder.lua": ["new", "where", "locate", "discover_all"],
    "xbox/follow.lua": ["new", "start", "stop", "confirm", "check", "find", "apply", "discover_now"],
    "xbox/http.lua": ["USER_AGENT", "MAX_BODY", "MAX_CONCURRENT", "request", "pending_count"],
    "xbox/auth.lua": [
        "DEFAULT_PUBLIC_CLIENT_ID", "new", "load", "set_client_override", "effective_client",
        "signed_in", "get_xuid", "get_gamertag", "header", "creds", "invalidate", "keepalive",
        "start_signin", "cancel_signin", "sign_out", "view",
    ],
    "xbox/power.lua": ["new", "request", "proxy_on", "proxy_off", "room", "room_count", "read"],
    "xbox/xccs.lua": [
        "STORAGE_POLL_SEC", "STORAGE_HYSTERESIS_GB", "new", "set_storage_threshold_gb",
        "list_devices", "ingest_devices", "poll_storage", "start_storage_polling", "stop_storage_polling",
        "get_storage", "get_devices", "list_installed_apps", "get_installed_apps",
        "launch_app", "terminate_app", "go_home", "reboot", "media_command", "clear",
    ],
    "xbox/xbl_catalog.lua": ["new", "load_cache", "save_cache", "is_game", "get_cached_art", "resolve_products", "resolve_title"],
    "xbox/xbl_social.lua": [
        "PRESENCE_POLL_SEC", "FRIENDS_POLL_SEC", "FRIENDS_OPEN_POLL_SEC", "MAX_OFFLINE_FRIENDS",
        "new", "start", "stop", "clear", "set_people_tab_open", "fetch_profile", "fetch_friends",
        "set_gamer_slot", "set_local_console_state", "poll_presence", "get_picker_options", "get_state",
    ],
    "xbox/xbl_achievements.lua": [
        "GAMING_POLL_SEC", "IDLE_POLL_SEC", "FIRE_GAP_SEC", "MAX_AGE_SEC",
        "new", "start", "stop", "clear", "set_gaming", "poll_now", "get_last",
    ],
    "common/num.lua": [],
}

REQUIRED_EVENTS = {
    1: "Console Woke",
    2: "Console Slept",
    3: "App Changed",
    4: "Game Started",
    5: "Game Ended",
    6: "Did Not Wake",
    7: "Sign-In Problem",
    8: "Controls Tab Pressed",
    9: "Xbox Selected",
    10: "Playback Started",
    11: "Playback Paused",
    12: "Playback Stopped",
    13: "Achievement Unlocked",
    14: "Storage Low",
    15: "Storage OK",
    16: "Gamer 1 Came Online",
    17: "Gamer 1 Went Offline",
    18: "Gamer 1 Started Gaming",
    19: "Gamer 1 Stopped Gaming",
    20: "Gamer 2 Came Online",
    21: "Gamer 2 Went Offline",
    22: "Gamer 2 Started Gaming",
    23: "Gamer 2 Stopped Gaming",
    24: "Gamer 3 Came Online",
    25: "Gamer 3 Went Offline",
    26: "Gamer 3 Started Gaming",
    27: "Gamer 3 Stopped Gaming",
    28: "Gamer 4 Came Online",
    29: "Gamer 4 Went Offline",
    30: "Gamer 4 Started Gaming",
    31: "Gamer 4 Stopped Gaming",
}

REQUIRED_ACTIONS = [
    "Discover Consoles",
    "Sign In",
    "Sign Out",
    "Reconnect",
    "Refresh Games and Apps",
    "Display Games and Apps",
    "Display Status",
    "Display Diagnostics",
    "Display Extended Diagnostics",
    "Display Related Diagnostics",
]

REQUIRED_COMMANDS = [
    "Power On",
    "Power Off",
    "Power Toggle",
    "Restart",
    "Go Home",
    "Press Button",
    "Media Command",
    "Launch App",
    "Send Text",
    "Reconnect",
]

REQUIRED_PROPERTIES = [
    "Driver Version", "Debug Mode", "Debug Level",
    "Xbox IP Address", "Console Name", "Console Model", "OS Version", "Live ID",
    "Connection", "Power State", "Current App", "Last Error",
    "OAuth Client ID Override", "Account", "Sign-In Code", "Sign-In URL",
    "Cloud Console", "Storage", "Storage Warning Below", "Last Achievement",
    "Gamer 1", "Gamer 2", "Gamer 3", "Gamer 4",
    "Gamer 1 Status", "Gamer 2 Status", "Gamer 3 Status", "Gamer 4 Status",
    "Power On Method", "Room Off Turns Off Xbox",
    "Auto Room On", "Auto Room Off", "Auto Room(s) Select",
    "Opening Controls Turns On Room", "Show Controller In Watch",
]

CONTRACT_UI_ACTIONS = {
    "OPEN", "PING", "CLOSE", "SELECT_TAB", "BUTTON", "MEDIA",
    "TEXT", "TEXT_CANCEL", "POWER", "VOLUME", "LAUNCH", "REFRESH",
    "AUTH", "DISCOVER", "RECONNECT",
}

ALLOWED_BUILTIN_REQUIRES = {
    "openssl", "openssl.pkey", "openssl.cipher", "openssl.digest", "openssl.hmac",
    "dkjson", "cjson", "bit", "socket", "socket.http", "ltn12", "mime", "ssl", "string", "table", "math", "os", "io",
}


class Verifier:
    def __init__(self):
        self.failures = []
        self.warnings = []
        self.passed = []

    def ok(self, name, detail=""):
        self.passed.append((name, detail))
        suffix = f" ({detail})" if detail else ""
        print(f"  [PASS] {name}{suffix}")

    def fail(self, name, detail):
        self.failures.append((name, detail))
        print(f"  [FAIL] {name}: {detail}")

    def warn(self, name, detail):
        self.warnings.append((name, detail))
        print(f"  [WARN] {name}: {detail}")

    # ---- 1. XML & driver.xml Contract ---------------------------------------------------------
    def check_driver_xml(self):
        print("\n=== 1. driver.xml Validation ===")
        xml_path = os.path.join(DRIVER_DIR, "driver.xml")
        if not os.path.isfile(xml_path):
            self.fail("driver.xml", "missing src/xbox_driver/driver.xml")
            return

        if shutil.which("xmllint"):
            res = subprocess.run(["xmllint", "--noout", xml_path], capture_output=True, text=True)
            if res.returncode != 0:
                self.fail("xmllint", res.stderr.strip() or "xmllint failed")
                return
            self.ok("xmllint --noout", "well-formed XML")
        else:
            self.warn("xmllint", "xmllint not on PATH; using ElementTree only")

        try:
            tree = ET.parse(xml_path)
            root = tree.getroot()
        except ET.ParseError as e:
            self.fail("XML parse", str(e))
            return

        # Proxies
        proxies = {}
        for p in root.findall("./proxies/proxy"):
            bid = p.attrib.get("proxybindingid", "5001")
            proxies[bid] = {
                "type": (p.text or "").strip(),
                "primary": p.attrib.get("primary", ""),
                "image_source": p.attrib.get("image_source", ""),
                "small_image": p.attrib.get("small_image", ""),
                "large_image": p.attrib.get("large_image", ""),
            }
        expected_proxies = {"5001": "media_service", "5002": "uibutton", "5003": "avswitch"}
        missing_p = [k for k, v in expected_proxies.items() if proxies.get(k, {}).get("type") != v]
        if missing_p:
            self.fail("proxies", f"expected 5001=media_service, 5002=uibutton, 5003=avswitch; got {proxies}")
        else:
            self.ok("proxies", "3 proxies (5001 media_service, 5002 uibutton, 5003 avswitch)")

        # Capabilities: web_view_url & mobile_web_view_enabled
        wv = root.find("./capabilities/web_view_url")
        want_wv = "controller://driver/xbox_driver/remote/index.html?tab=remote"
        if wv is None or (wv.text or "").strip() != want_wv or wv.attrib.get("proxybindingid") != "5002":
            self.fail("web_view_url", f"expected proxybindingid=5002 -> {want_wv!r}, got {ET.tostring(wv, encoding='unicode') if wv is not None else None}")
        else:
            self.ok("web_view_url", want_wv)

        mwv = root.find("./capabilities/mobile_web_view_enabled")
        if mwv is None or (mwv.text or "").strip().lower() != "true":
            self.fail("mobile_web_view_enabled", "must be True")
        else:
            self.ok("mobile_web_view_enabled", "True")

        # Preview tab
        tabs = [t.attrib.get("file", "") for t in root.findall(".//tabs/tab")]
        if "remote/preview.html" not in tabs:
            self.fail("preview tab", f"remote/preview.html not in <tabs>: {tabs}")
        else:
            self.ok("preview tab", "remote/preview.html")

        # Control method must be IP-only
        cm = (root.findtext("./controlmethod") or "").strip().lower()
        if cm != "ip":
            self.fail("controlmethod", f"expected 'ip', got {cm!r}")
        else:
            self.ok("controlmethod", "ip (IP-only driver)")

        # Connections (11 required IDs; no IR Sensor ID 2)
        conn_ids = {int(c.findtext("id")) for c in root.findall("./connections/connection") if c.findtext("id")}
        want_conns = {5001, 5002, 5003, 2002, 1002, 4002, 3002, 3105, 3300, 2000, 4000}
        missing_conns = sorted(want_conns - conn_ids)
        if missing_conns:
            self.fail("connections", f"missing connection IDs: {missing_conns}")
        elif 2 in conn_ids:
            self.fail("connections", "IP-only driver must NOT declare IR Sensor connection ID 2")
        else:
            self.ok("connections", f"{len(conn_ids)} IP/AV connections declared (no IR binding)")

        # Properties
        prop_names = {p.findtext("name") for p in root.findall("./config/properties/property")}
        missing_props = [p for p in REQUIRED_PROPERTIES if p not in prop_names]
        forbidden_props = [p for p in ("IR", "IR Fallback", "IR Status") if p in prop_names]
        if missing_props:
            self.fail("properties", f"missing properties: {missing_props}")
        elif forbidden_props:
            self.fail("properties", f"IP-only driver must NOT declare IR properties: {forbidden_props}")
        else:
            self.ok("properties", f"{len(prop_names)} properties declared (zero IR properties)")

        # Actions
        action_names = [a.findtext("name") for a in root.findall("./config/actions/action")]
        action_cmds = [a.findtext("command") for a in root.findall("./config/actions/action")]
        missing_acts = [a for a in REQUIRED_ACTIONS if a not in action_names and a not in action_cmds]
        if missing_acts:
            self.fail("actions", f"missing actions: {missing_acts}")
        else:
            self.ok("actions", f"{len(action_names)} actions declared")

        # Commands (10 including Power Toggle, no Send IR Code; Press Button includes LS & RS)
        cmd_names = [c.findtext("name") for c in root.findall("./config/commands/command")]
        missing_cmds = [c for c in REQUIRED_COMMANDS if c not in cmd_names]
        if missing_cmds:
            self.fail("commands", f"missing commands: {missing_cmds}")
        elif "Send IR Code" in cmd_names:
            self.fail("commands", "IP-only driver must NOT declare 'Send IR Code'")
        else:
            self.ok("commands", f"{len(cmd_names)} commands declared (includes Power Toggle, no Send IR Code)")

        press_items = []
        for cmd in root.findall("./config/commands/command"):
            if cmd.findtext("name") == "Press Button":
                press_items = [(it.text or "").strip() for it in cmd.findall(".//item")]
        missing_sticks = [b for b in ("LS", "RS") if b not in press_items]
        if missing_sticks:
            self.fail("Press Button items", f"missing stick clicks: {missing_sticks}")
        else:
            self.ok("Press Button items", f"{len(press_items)} buttons including LS & RS")

        # Events (all 31)
        events = {}
        for ev in root.findall("./events/event"):
            eid = ev.findtext("id")
            ename = ev.findtext("name")
            if eid and eid.strip().isdigit():
                events[int(eid.strip())] = (ename or "").strip()
        bad_events = []
        for eid, ename in REQUIRED_EVENTS.items():
            if events.get(eid) != ename:
                bad_events.append(f"#{eid} want {ename!r} got {events.get(eid)!r}")
        if bad_events:
            self.fail("events", "; ".join(bad_events[:8]))
        else:
            self.ok("events", "all 31 events match IDs and names")

        # Strict IP-only XML hygiene (zero IR_OUT / ircodes / irsection)
        xml_text = open(xml_path, "r", encoding="utf-8").read()
        ir_xml_hits = []
        if root.findall(".//ircodes") or root.findall(".//irsection"):
            ir_xml_hits.append("<ircodes>/<irsection>")
        if "IR_OUT" in xml_text:
            ir_xml_hits.append("IR_OUT")
        if "IR Fallback" in xml_text or "IR Status" in xml_text or "Send IR Code" in xml_text:
            ir_xml_hits.append("IR property/command text")
        if ir_xml_hits:
            self.fail("IP-only driver.xml", f"forbidden IR artifacts remain: {ir_xml_hits}")
        else:
            self.ok("IP-only driver.xml", "zero IR_OUT, <ircodes>, IR Fallback, IR Status, or Send IR Code")
        refs = set(re.findall(r"(?:icons/[A-Za-z0-9_./-]+\.(?:png|gif)|remote/[A-Za-z0-9_./-]+\.html|documentation\.html)", xml_text))
        missing_refs = sorted(r for r in refs if not os.path.isfile(os.path.join(WWW_DIR, r)))
        if missing_refs:
            self.fail("driver.xml asset refs", f"referenced files missing under www/: {missing_refs}")
        else:
            self.ok("driver.xml asset refs", f"{len(refs)} referenced www/ files exist")

    # ---- 2. Lua 5.1 Static Checker & Limits ---------------------------------------------------
    @staticmethod
    def _tokenize_lua(src):
        """Tokenize Lua 5.1 source into (kind, value, line), stripping comments & strings cleanly."""
        tokens = []
        i, n, line = 0, len(src), 1
        while i < n:
            ch = src[i]
            if ch in " \t\r":
                i += 1
                continue
            if ch == "\n":
                line += 1
                i += 1
                continue
            # Comments: --[[...]] or --...
            if ch == "-" and i + 1 < n and src[i + 1] == "-":
                i += 2
                if i < n and src[i] == "[":
                    m = re.match(r"\[(=*)\[", src[i:])
                    if m:
                        eq = m.group(1)
                        close = "]" + eq + "]"
                        end = src.find(close, i + len(m.group(0)))
                        if end == -1:
                            return tokens, f"unterminated long comment at line {line}"
                        line += src[i : end + len(close)].count("\n")
                        i = end + len(close)
                        continue
                nl = src.find("\n", i)
                i = n if nl == -1 else nl
                continue
            # Long string [[...]] or [=[...]=]
            if ch == "[":
                m = re.match(r"\[(=*)\[", src[i:])
                if m:
                    eq = m.group(1)
                    close = "]" + eq + "]"
                    end = src.find(close, i + len(m.group(0)))
                    if end == -1:
                        return tokens, f"unterminated long string at line {line}"
                    val = src[i : end + len(close)]
                    line += val.count("\n")
                    tokens.append(("STRING", val, line))
                    i = end + len(close)
                    continue
            # Quoted string
            if ch in ('"', "'"):
                q = ch
                j = i + 1
                start_line = line
                while j < n:
                    if src[j] == "\\":
                        if j + 1 < n and src[j + 1] == "\n":
                            line += 1
                        j += 2
                        continue
                    if src[j] == "\n":
                        return tokens, f"unterminated string at line {start_line}"
                    if src[j] == q:
                        tokens.append(("STRING", src[i : j + 1], start_line))
                        i = j + 1
                        break
                    j += 1
                else:
                    return tokens, f"unterminated string at line {start_line}"
                continue
            # Number
            if ch.isdigit() or (ch == "." and i + 1 < n and src[i + 1].isdigit()):
                m = re.match(r"0[xX][0-9a-fA-F]+|\d+(?:\.\d*)?(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?", src[i:])
                tokens.append(("NUMBER", m.group(0), line))
                i += len(m.group(0))
                continue
            # Identifier / keyword
            if ch.isalpha() or ch == "_":
                m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", src[i:])
                tokens.append(("IDENT", m.group(0), line))
                i += len(m.group(0))
                continue
            # Multi-char operators (including Lua 5.2+/5.3 forbidden ones to catch them!)
            three = src[i : i + 3]
            two = src[i : i + 2]
            if three == "...":
                tokens.append(("OP", "...", line))
                i += 3
            elif two in ("..", "==", "~=", "<=", ">=", "<<", ">>", "//", "::"):
                tokens.append(("OP", two, line))
                i += 2
            else:
                tokens.append(("OP", ch, line))
                i += 1
        return tokens, None

    def _check_lua_file(self, path, rel):
        src = open(path, "r", encoding="utf-8").read()
        tokens, lex_err = self._tokenize_lua(src)
        if lex_err:
            return [f"{rel}: {lex_err}"], (0, 0)

        errs = []
        # 1) Forbidden Lua 5.2+/5.3 operators and keywords
        for idx, (kind, val, line) in enumerate(tokens):
            if kind == "OP" and val in ("&", "|", "~", "<<", ">>", "//", "::"):
                errs.append(f"{rel}:{line}: forbidden Lua 5.2+/5.3 operator {val!r}")
            elif kind == "IDENT" and val == "goto":
                # Check if used as statement (not table key after '.' or followed by '=')
                prev = tokens[idx - 1] if idx > 0 else (None, None, 0)
                nxt = tokens[idx + 1] if idx + 1 < len(tokens) else (None, None, 0)
                if prev[1] not in (".", ":") and nxt[1] != "=":
                    errs.append(f"{rel}:{line}: forbidden Lua 5.2+ 'goto' statement")
            elif kind == "IDENT" and val == "utf8":
                prev = tokens[idx - 1] if idx > 0 else (None, None, 0)
                nxt = tokens[idx + 1] if idx + 1 < len(tokens) else (None, None, 0)
                if prev[1] not in (".", ":") and nxt[1] == ".":
                    errs.append(f"{rel}:{line}: forbidden Lua 5.3 'utf8' library")
            elif kind == "IDENT" and val in ("pack", "unpack"):
                if idx >= 2 and tokens[idx - 1][1] == "." and tokens[idx - 2][1] == "string":
                    errs.append(f"{rel}:{line}: forbidden Lua 5.3 'string.{val}'")

        # 2) Balanced block & bracket structure + local declaration count per function
        bracket_stack = []
        block_stack = []  # (kind, line)
        func_stack = [{"line": 0, "locals": 0}]  # main chunk
        max_locals = 0
        max_locals_line = 0
        pairs = {")": "(", "]": "[", "}": "{"}

        i, n = 0, len(tokens)
        while i < n:
            kind, val, line = tokens[i]
            if kind == "OP":
                if val in "([{":
                    bracket_stack.append((val, line))
                elif val in ")]}":
                    if not bracket_stack or bracket_stack[-1][0] != pairs[val]:
                        errs.append(f"{rel}:{line}: unmatched closing {val!r}")
                    else:
                        bracket_stack.pop()
            elif kind == "IDENT":
                prev_op = tokens[i - 1][1] if i > 0 and tokens[i - 1][0] == "OP" else None
                # Ignore table field names like t.end, t.function, t.repeat, t.if, etc.
                is_field = prev_op in (".", ":")
                if not is_field:
                    if val == "function":
                        block_stack.append(("function", line))
                        func_stack.append({"line": line, "locals": 0})
                    elif val == "if":
                        block_stack.append(("if", line))
                    elif val == "for":
                        block_stack.append(("for", line))
                        # Count loop variables as locals in current function
                        func_stack[-1]["locals"] += 3
                    elif val == "while":
                        block_stack.append(("while", line))
                    elif val == "do":
                        # Only push 'do' if not the 'do' of a for/while header
                        if not block_stack or block_stack[-1][0] not in ("for", "while"):
                            block_stack.append(("do", line))
                        else:
                            # Mark for/while as having consumed its 'do'
                            bkind, bline = block_stack.pop()
                            block_stack.append((bkind + "_body", bline))
                    elif val == "repeat":
                        block_stack.append(("repeat", line))
                    elif val == "until":
                        if not block_stack or block_stack[-1][0] != "repeat":
                            errs.append(f"{rel}:{line}: unmatched 'until'")
                        else:
                            block_stack.pop()
                    elif val == "end":
                        if not block_stack:
                            errs.append(f"{rel}:{line}: unmatched 'end'")
                        else:
                            bkind, _bline = block_stack.pop()
                            if bkind == "repeat":
                                errs.append(f"{rel}:{line}: 'repeat' closed by 'end' instead of 'until'")
                            elif bkind == "function":
                                f = func_stack.pop()
                                if f["locals"] > max_locals:
                                    max_locals, max_locals_line = f["locals"], f["line"]
                    elif val == "local":
                        # Count locals declared: local a, b, c = ... or local function f(...)
                        if i + 1 < n and tokens[i + 1][1] == "function":
                            func_stack[-1]["locals"] += 1
                        else:
                            j = i + 1
                            cnt = 0
                            while j < n and tokens[j][0] == "IDENT":
                                cnt += 1
                                j += 1
                                if j < n and tokens[j][1] == ",":
                                    j += 1
                                else:
                                    break
                            func_stack[-1]["locals"] += max(cnt, 1)
            i += 1

        if bracket_stack:
            errs.append(f"{rel}:{bracket_stack[-1][1]}: unclosed {bracket_stack[-1][0]!r}")
        if block_stack:
            errs.append(f"{rel}:{block_stack[-1][1]}: unclosed {block_stack[-1][0]!r} block")
        main_locals = func_stack[0]["locals"]
        if main_locals > max_locals:
            max_locals, max_locals_line = main_locals, 0

        if max_locals > 160:
            errs.append(f"{rel}: function at line {max_locals_line} declares ~{max_locals} locals (limit 160)")

        # 3) Zero direct C4 calls inside src/xbox_driver/xbox/*.lua except http.lua
        if rel.startswith("src/xbox_driver/xbox/") and rel != "src/xbox_driver/xbox/http.lua":
            for idx, (kind, val, line) in enumerate(tokens):
                if kind == "IDENT" and val == "C4":
                    nxt = tokens[idx + 1][1] if idx + 1 < len(tokens) else ""
                    if nxt in (":", "."):
                        errs.append(f"{rel}:{line}: forbidden direct C4{nxt} call inside pure xbox module")

        # 4) Zero C4:JsonEncode inside src/xbox_driver/
        if rel.startswith("src/xbox_driver/"):
            for idx, (kind, val, line) in enumerate(tokens):
                if kind == "IDENT" and val == "JsonEncode" and idx >= 2 and tokens[idx - 2][1] == "C4":
                    errs.append(f"{rel}:{line}: forbidden C4:JsonEncode (must use util.json_encode)")

        # 5) Secret redaction check on logging / property updates
        if rel.startswith("src/xbox_driver/"):
            secret_re = re.compile(
                r"(?:log\s*\(|print\s*\(|UpdateProperty\s*\(|ErrorLog\s*\(|DebugLog\s*\()"
                r"[^\n]*(?:\baccess_token\b|\brefresh_token\b|\bdevice_code\b|\bRpsTicket\b|\benc_key\b|\bhash_key\b|\bprivate_pem\b)"
            )
            for lineno, text in enumerate(src.splitlines(), 1):
                stripped = text.lstrip()
                if stripped.startswith("--"):
                    continue
                if secret_re.search(text):
                    # Allow explicit redaction/error messages that only mention the field name in a string literal without logging its value
                    if re.search(r"['\"][^'\"]*(?:access_token|refresh_token|device_code|RpsTicket)[^'\"]*['\"]\s*\)", text):
                        continue
                    errs.append(f"{rel}:{lineno}: potential secret leak in log/property call: {stripped[:100]}")

        # 6) Static require(...) resolution
        if rel.startswith("src/xbox_driver/"):
            for idx, (kind, val, line) in enumerate(tokens):
                if kind == "IDENT" and val == "require":
                    # require("foo") or require "foo"
                    arg_idx = idx + 2 if (idx + 2 < len(tokens) and tokens[idx + 1][1] == "(") else idx + 1
                    if arg_idx < len(tokens) and tokens[arg_idx][0] == "STRING":
                        mod = tokens[arg_idx][1][1:-1]
                        if mod in ALLOWED_BUILTIN_REQUIRES or mod.startswith("openssl."):
                            continue
                        mod_path = os.path.join(DRIVER_DIR, *mod.split(".")) + ".lua"
                        if not os.path.isfile(mod_path):
                            errs.append(f"{rel}:{line}: unresolved require({mod!r}) -> missing {os.path.relpath(mod_path, ROOT)}")

        return errs, (max_locals, max_locals_line)

    def check_lua_all(self):
        print("\n=== 2. Lua 5.1 Static Check, Limits & API Contract ===")
        if shutil.which("luac5.1"):
            res = subprocess.run([sys.executable, os.path.join(ROOT, "tools", "lua_limits.py")], cwd=ROOT, capture_output=True, text=True)
            if res.returncode != 0:
                self.fail("tools/lua_limits.py", res.stdout.strip() + " " + res.stderr.strip())
            else:
                self.ok("tools/lua_limits.py", res.stdout.strip().splitlines()[-1])
        else:
            self.ok("tools/lua_limits.py", "luac5.1 absent; using Python Lua 5.1 static limits check")

        # Check required modules exist and export contracted symbols
        missing_mods = []
        missing_exports = []
        for mod_rel, exports in REQUIRED_MODULES.items():
            full = os.path.join(DRIVER_DIR, mod_rel)
            if not os.path.isfile(full):
                missing_mods.append(mod_rel)
                continue
            src = open(full, "r", encoding="utf-8").read()
            for sym in exports:
                if not re.search(rf"(?:\b{re.escape(sym)}\b)", src):
                    missing_exports.append(f"{mod_rel}:{sym}")
        if missing_mods:
            self.fail("required Lua modules", f"missing: {missing_mods}")
        else:
            self.ok("required Lua modules", f"all {len(REQUIRED_MODULES)} modules present")
        if missing_exports:
            self.fail("module API exports", f"missing contracted symbols: {missing_exports}")
        else:
            self.ok("module API exports", "all contracted symbols found")

        # Check stale starter common/{devloop,dispatch,log}.lua removed
        stale = [f for f in ("common/devloop.lua", "common/dispatch.lua", "common/log.lua") if os.path.exists(os.path.join(DRIVER_DIR, f))]
        if stale:
            self.fail("stale common/*.lua", f"unused starter files still present: {stale}")
        else:
            self.ok("stale common/*.lua", "cleaned up")

        # Lint all src/xbox_driver/**/*.lua and tests/**/*.lua
        lua_paths = []
        for base in (DRIVER_DIR, os.path.join(ROOT, "tests")):
            for folder, dirnames, filenames in os.walk(base):
                dirnames.sort()
                for fn in sorted(filenames):
                    if fn.endswith(".lua"):
                        lua_paths.append(os.path.join(folder, fn))

        all_errs = []
        peak_locals = (0, "", 0)
        stale_spec_refs = []
        for p in lua_paths:
            rel = os.path.relpath(p, ROOT).replace(os.sep, "/")
            errs, (mloc, mline) = self._check_lua_file(p, rel)
            all_errs.extend(errs)
            if rel.startswith("src/") and mloc > peak_locals[0]:
                peak_locals = (mloc, rel, mline)
            if rel.startswith("tests/spec/"):
                content = open(p, "r", encoding="utf-8").read()
                if "src/xbox_series_x" in content or "xbox_series_x.c4z" in content:
                    stale_spec_refs.append(rel)

        if all_errs:
            for e in all_errs[:25]:
                self.fail("Lua static check", e)
            if len(all_errs) > 25:
                self.fail("Lua static check", f"... and {len(all_errs) - 25} more errors")
        else:
            self.ok(
                "Lua 5.1 static check",
                f"{len(lua_paths)} Lua files clean; peak ~{peak_locals[0]} locals ({peak_locals[1]}:{peak_locals[2]})",
            )

        if stale_spec_refs:
            self.fail("spec paths", f"stale 'xbox_series_x' references in: {stale_spec_refs}")
        else:
            self.ok("spec paths", "all specs point to src/xbox_driver")

        # Cross-check driver.lua events, IP-only removal, and #66 stability/parity fixes
        ir_lua_path = os.path.join(DRIVER_DIR, "xbox", "ir.lua")
        if os.path.exists(ir_lua_path):
            self.fail("IP-only xbox/ir.lua", "src/xbox_driver/xbox/ir.lua must NOT exist")
        else:
            self.ok("IP-only xbox/ir.lua", "removed cleanly")

        driver_lua = os.path.join(DRIVER_DIR, "driver.lua")
        if os.path.isfile(driver_lua):
            dlua = open(driver_lua, "r", encoding="utf-8").read()
            fired = set(re.findall(r'(?:FireEvent|fire_event)\s*\(\s*"([^"]+)"\s*\)', dlua))
            valid_event_names = set(REQUIRED_EVENTS.values())
            bad_fired = sorted(fired - valid_event_names)
            if bad_fired:
                self.fail("driver.lua FireEvent names", f"undeclared event names: {bad_fired}")
            else:
                self.ok("driver.lua FireEvent names", f"{len(fired)} distinct event names verified against driver.xml")

            for label, needle in [
                ("driver.lua Power Toggle", '"Power Toggle"'),
                ("driver.lua send_broadcast", "send_broadcast"),
                ("driver.lua ui_prune_timer", "ui_prune_timer"),
                ("driver.lua Games auto-refresh", "maybe_refresh_library"),
                ("driver.lua MSP visibility hook", "is_device_visible_in_room"),
            ]:
                if needle not in dlua:
                    self.fail(label, f"missing {needle!r} in src/xbox_driver/driver.lua")
                else:
                    self.ok(label, "present")

            if 'require("xbox.ir")' in dlua or "SendIR" in dlua or "Send IR Code" in dlua:
                self.fail("IP-only driver.lua", "stray IR references remain in driver.lua")
            else:
                self.ok("IP-only driver.lua", "zero IR references")

        # Verify #66 module-level fixes in room.lua, xbl_social.lua, and xbl_achievements.lua
        room_lua = open(os.path.join(DRIVER_DIR, "xbox", "room.lua"), "r", encoding="utf-8").read()
        for tok in ("xboxSelected", "hasVolumeControl", "disabledReason", "The Xbox isn't selected in this room", "No Volume Control"):
            if tok not in room_lua:
                self.fail("room.lua volume states", f"missing {tok!r}")
                break
        else:
            self.ok("room.lua volume states", "xboxSelected, hasVolumeControl, disabledReason verified")

        social_lua = open(os.path.join(DRIVER_DIR, "xbox", "xbl_social.lua"), "r", encoding="utf-8").read()
        if "Not on the friends list" not in social_lua or "Last seen" not in social_lua:
            self.fail("xbl_social.lua status strings", "missing 'Not on the friends list' or 'Last seen' formatting")
        else:
            self.ok("xbl_social.lua status strings", "'Not on the friends list' & 'Last seen' present")

        ach_lua = open(os.path.join(DRIVER_DIR, "xbox", "xbl_achievements.lua"), "r", encoding="utf-8").read()
        if "store.get" not in ach_lua:
            self.fail("xbl_achievements.lua persistence", "does not reload persisted self.last from store")
        else:
            self.ok("xbl_achievements.lua persistence", "reloads persisted self.last from store")

    # ---- 3. JavaScript Syntax & Node Tests ----------------------------------------------------
    def check_js(self):
        print("\n=== 3. JavaScript Syntax & Node Unit Tests ===")
        if not shutil.which("node"):
            self.fail("node", "node binary not found")
            return
        assets_dir = os.path.join(WWW_DIR, "remote", "assets")
        if not os.path.isdir(assets_dir):
            self.fail("remote/assets", "missing src/xbox_driver/www/remote/assets")
            return
        js_files = sorted(f for f in os.listdir(assets_dir) if f.endswith(".js"))
        for fn in js_files:
            full = os.path.join(assets_dir, fn)
            res = subprocess.run(["node", "--check", full], capture_output=True, text=True)
            if res.returncode != 0:
                self.fail(f"node --check {fn}", res.stderr.strip())
            else:
                self.ok(f"node --check {fn}", "syntax OK")

        # Functional QR encoder test via Node
        qr_path = os.path.join(assets_dir, "qr.js")
        if os.path.isfile(qr_path):
            node_test = r"""
const fs = require('fs');
const vm = require('vm');
const code = fs.readFileSync(process.argv[1], 'utf8');
const sandbox = { window: {}, globalThis: {}, console };
sandbox.globalThis = sandbox;
sandbox.self = sandbox;
vm.runInNewContext(code, sandbox);
const api = sandbox.window.XboxQR || sandbox.XboxQR || sandbox.window.QRCode || sandbox.QRCode;
if (!api) { throw new Error('No QR export found (expected window.XboxQR or QRCode)'); }
const renderFn = typeof api === 'function' ? api : (api.toSvg || api.renderSvg || api.svg || api.encodeSvg);
if (typeof renderFn !== 'function') { throw new Error('QR export has no SVG render function: ' + Object.keys(api)); }
const svg1 = renderFn('https://www.microsoft.com/link?otc=ABCD1234');
if (typeof svg1 !== 'string' || !svg1.includes('<svg') || !svg1.includes('</svg>')) {
  throw new Error('Invalid SVG output for auth URL');
}
if (!svg1.includes('<rect') && !svg1.includes('<path')) {
  throw new Error('SVG contains no modules (rect/path)');
}
const svg2 = renderFn('https://www.microsoft.com/link?otc=ABCD1234');
if (svg1 !== svg2) { throw new Error('QR SVG output not deterministic'); }
const svg3 = renderFn('https://www.microsoft.com/link?otc=LONGERTESTCODE1234567890ABCDEF');
if (typeof svg3 !== 'string' || !svg3.includes('<svg')) { throw new Error('Long URL failed'); }
console.log('QR_OK len1=' + svg1.length + ' len3=' + svg3.length);
"""
            res = subprocess.run(["node", "-e", node_test, qr_path], capture_output=True, text=True)
            if res.returncode != 0:
                self.fail("qr.js Node unit test", res.stderr.strip() or res.stdout.strip())
            else:
                self.ok("qr.js Node unit test", res.stdout.strip())
        else:
            self.fail("qr.js", "missing src/xbox_driver/www/remote/assets/qr.js")

        # Audit app.js wire actions and preview mode contract
        app_path = os.path.join(assets_dir, "app.js")
        if os.path.isfile(app_path):
            app_src = open(app_path, "r", encoding="utf-8").read()
            if "XBOX_CMD" not in app_src or "XBOX_UI" not in app_src:
                self.fail("app.js bridge", "must reference XBOX_CMD and XBOX_UI")
            else:
                self.ok("app.js bridge", "XBOX_CMD / XBOX_UI protocol present")
            if "preview" not in app_src:
                self.fail("app.js preview mode", "missing preview flag handling")
            else:
                self.ok("app.js preview mode", "preview mode handling present")
            if "mock" not in app_src:
                self.fail("app.js mock mode", "missing ?mock=1 browser dev mode")
            else:
                self.ok("app.js mock mode", "?mock=1 mode present")
            # Ensure app.js uses send/sendTracked actions from the contract
            found_actions = set(re.findall(r'(?:transport\.send|sendTracked|sendAction)\s*\(\s*["\']([A-Z_]+)["\']', app_src))
            unknown = sorted(found_actions - CONTRACT_UI_ACTIONS)
            if unknown:
                self.fail("app.js action names", f"non-contract actions found: {unknown}")
            else:
                self.ok("app.js action names", f"{len(found_actions)} actions checked against contract")

            # Run functional Node unit tests on app.js codec, envelope normalizer, and mock server
            app_node_test = r"""
const app = require(process.argv[1]);
const assert = require('assert');
const sample = { action: 'TEXT', payload: { text: 'Halo Infinite — 日本語 🎮', submit: true } };
assert.deepStrictEqual(app.decodeBase64Json(app.encodeBase64Json(sample)), sample);
const snapB64 = app.encodeBase64Json({ version: '2.0.0' });
assert.deepStrictEqual(app.normalizeDataToUiEnvelope({ devicecommand: { command: 'XBOX_UI', params: { param: [{ name: 'SNAPSHOT', value: { static: snapB64 } }] } } }), { SNAPSHOT: snapB64 });
assert.deepStrictEqual(app.normalizeDataToUiEnvelope({ data: { devicecommand: { command: 'XBOX_UI', params: { param: { name: 'PATCH', value: snapB64 } } } } }), { PATCH: snapB64 });
assert.deepStrictEqual(app.normalizeDataToUiEnvelope({ command: 'XBOX_UI', params: { RESULT: snapB64 } }), { RESULT: snapB64 });
assert.strictEqual(app.normalizeDataToUiEnvelope({ devicecommand: { command: 'OTHER_CMD', params: { SNAPSHOT: snapB64 } } }), null);
assert.strictEqual(app.resolveApiOrigin('127.0.0.1:8765', { protocol: 'http:', host: '127.0.0.1:8765' }), 'http://127.0.0.1:8765');
assert.strictEqual(app.resolveApiOrigin('localhost:8765', { protocol: 'http:', host: '127.0.0.1:8765' }), 'http://localhost:8765');
assert.strictEqual(app.resolveApiOrigin('192.168.1.50:8765', { protocol: 'http:', host: '192.168.1.50:8765' }), 'http://192.168.1.50:8765');
assert.strictEqual(app.resolveApiOrigin('192.168.1.50', { protocol: 'https:', host: '192.168.1.50' }), 'https://192.168.1.50');
assert.strictEqual(app.resolveApiOrigin('192.168.1.50', { protocol: 'http:', host: '127.0.0.1:8765' }), 'https://192.168.1.50');
assert.strictEqual(app.resolveApiOrigin('https://director.local:443/'), 'https://director.local:443');
if (typeof app.resolveVolumeState === 'function') {
  const v1 = app.resolveVolumeState({ volume: { roomId: 7, roomName: 'Den', level: 40, muted: false, enabled: false, xboxSelected: false, hasVolumeControl: true, disabledReason: "The Xbox isn't selected in this room" } });
  assert.strictEqual(v1.enabled, false);
  assert.strictEqual(v1.disabledReason, "The Xbox isn't selected in this room");
  const v2 = app.resolveVolumeState({ volume: { roomId: 7, roomName: 'Den', level: 40, muted: false, enabled: false, xboxSelected: true, hasVolumeControl: false, disabledReason: '' } });
  assert.strictEqual(v2.enabled, false);
  assert.strictEqual(v2.disabledReason, 'No Volume Control');
  const v3 = app.resolveVolumeState({ volume: { roomId: 7, roomName: 'Den', level: 55, muted: false, enabled: true, xboxSelected: true, hasVolumeControl: true, disabledReason: '' } });
  assert.strictEqual(v3.enabled, true);
  assert.strictEqual(v3.level, 55);
}
if (typeof app.formatFriendStatus === 'function') {
  assert.strictEqual(app.formatFriendStatus({ state: 'Offline', lastSeenText: 'Last seen 2h ago', presenceText: 'Offline' }, false), 'Last seen 2h ago');
}
const delivered = [];
const srv = app.createMockServer(msg => delivered.push(app.normalizeDataToUiEnvelope(msg)));
[
  ['OPEN', { tab: 'remote' }], ['PING', {}], ['SELECT_TAB', { tab: 'games' }],
  ['BUTTON', { button: 'Xbox' }], ['MEDIA', { command: 'Play/Pause' }], ['MEDIA', { command: 'Seek', seek_s: 60 }],
  ['TEXT', { text: 'hello', submit: true }], ['TEXT_CANCEL', {}],
  ['POWER', { command: 'off' }], ['POWER', { command: 'on' }],
  ['VOLUME', { command: 'up' }], ['VOLUME', { command: 'set', level: 55 }], ['VOLUME', { command: 'mute' }],
  ['LAUNCH', { id: '9PP5G1F0C2B6', name: 'Halo Infinite' }], ['REFRESH', { scope: 'all' }],
  ['AUTH', { command: 'start' }], ['AUTH', { command: 'cancel' }], ['AUTH', { command: 'signout' }],
  ['DISCOVER', {}], ['RECONNECT', {}], ['CLOSE', {}],
].forEach(([a, p], idx) => srv.handle({ action: a, session: 's1', req: 'r' + idx, preview: true, payload: p }));
assert.ok(delivered.some(d => d && d.SNAPSHOT));
assert.ok(delivered.filter(d => d && d.PATCH).length >= 10);
assert.ok(delivered.filter(d => d && d.RESULT).length >= 8);
console.log('APP_OK actions=15 delivered=' + delivered.length);
"""
            res = subprocess.run(["node", "-e", app_node_test, app_path], capture_output=True, text=True)
            if res.returncode != 0:
                self.fail("app.js Node unit test", res.stderr.strip() or res.stdout.strip())
            else:
                self.ok("app.js Node unit test", res.stdout.strip())
        else:
            self.fail("app.js", "missing src/xbox_driver/www/remote/assets/app.js")

    # ---- 4. Icons & Pillow Dimension Check ----------------------------------------------------
    def check_icons(self):
        print("\n=== 4. Icon Pack Pixel-Dimension Verification ===")
        try:
            from PIL import Image
        except ImportError:
            # Try homebrew python3.11 if /usr/bin/python3 lacks Pillow
            self.fail("Pillow", "PIL not importable in current python3")
            return

        bad = []
        for rel, want_fmt, want_size in REQUIRED_ICONS:
            full = os.path.join(WWW_DIR, rel)
            if not os.path.isfile(full):
                bad.append(f"missing {rel}")
                continue
            try:
                with Image.open(full) as im:
                    if im.format != want_fmt or im.size != want_size:
                        bad.append(f"{rel}: want {want_fmt} {want_size}, got {im.format} {im.size}")
            except Exception as e:
                bad.append(f"{rel}: cannot open ({e})")
        if bad:
            for b in bad:
                self.fail("icon", b)
        else:
            self.ok("icons", f"all {len(REQUIRED_ICONS)} icons match exact format & pixel dimensions")

        # Check stale starter images removed
        if os.path.exists(os.path.join(WWW_DIR, "images")):
            self.fail("stale www/images", "starter src/xbox_driver/www/images/ still exists")
        else:
            self.ok("stale www/images", "removed")
        stale_icons = [
            fn for fn in os.listdir(os.path.join(WWW_DIR, "icons"))
            if fn.startswith("xbox_series_x_")
        ] if os.path.isdir(os.path.join(WWW_DIR, "icons")) else []
        if stale_icons:
            self.fail("stale starter icons", f"old icons still present: {stale_icons}")
        else:
            self.ok("stale starter icons", "removed")

    # ---- 5. HTML Well-Formedness & Zero-External-CDN Check ------------------------------------
    def check_html(self):
        print("\n=== 5. HTML Well-Formedness & Zero-CDN Audit ===")
        html_files = [
            os.path.join(WWW_DIR, "remote", "index.html"),
            os.path.join(WWW_DIR, "remote", "preview.html"),
            os.path.join(WWW_DIR, "documentation.html"),
        ]
        void_tags = {
            "area", "base", "br", "col", "embed", "hr", "img", "input",
            "link", "meta", "param", "source", "track", "wbr",
        }

        class AuditParser(HTMLParser):
            def __init__(self):
                super().__init__()
                self.stack = []
                self.errors = []
                self.ext_assets = []
                self.rel_assets = []

            def handle_starttag(self, tag, attrs):
                t = tag.lower()
                attr_map = dict(attrs)
                if t in ("script", "img", "iframe") and "src" in attr_map:
                    src = attr_map["src"] or ""
                    if re.match(r"^(?:https?:)?//", src, re.I):
                        self.ext_assets.append(f"<{t} src={src!r}>")
                    elif src and not src.startswith(("data:", "about:", "javascript:")):
                        self.rel_assets.append(src.split("?")[0])
                if t == "link" and "href" in attr_map:
                    href = attr_map["href"] or ""
                    if re.match(r"^(?:https?:)?//", href, re.I):
                        self.ext_assets.append(f"<link href={href!r}>")
                    elif href and not href.startswith("data:"):
                        self.rel_assets.append(href.split("?")[0])
                if t not in void_tags:
                    self.stack.append((t, self.getpos()[0]))

            def handle_endtag(self, tag):
                t = tag.lower()
                if t in void_tags:
                    return
                if not self.stack:
                    self.errors.append(f"line {self.getpos()[0]}: unexpected </{t}>")
                    return
                if self.stack[-1][0] != t:
                    self.errors.append(f"line {self.getpos()[0]}: mismatched </{t}> (expected </{self.stack[-1][0]}> opened at line {self.stack[-1][1]})")
                else:
                    self.stack.pop()

        for path in html_files:
            rel = os.path.relpath(path, ROOT)
            if not os.path.isfile(path):
                self.fail(rel, "file missing")
                continue
            text = open(path, "r", encoding="utf-8").read()
            p = AuditParser()
            p.feed(text)
            p.close()
            if p.stack:
                p.errors.append(f"unclosed tags: {p.stack}")
            if p.errors:
                self.fail(f"HTML {rel}", "; ".join(p.errors[:5]))
            else:
                self.ok(f"HTML {rel}", "well-formed")
            if p.ext_assets:
                self.fail(f"Zero-CDN {rel}", f"external asset loads found: {p.ext_assets}")
            else:
                self.ok(f"Zero-CDN {rel}", "zero external CDN assets")
            # Check relative assets resolve
            base_dir = os.path.dirname(path)
            missing_rel = [a for a in p.rel_assets if not a.startswith("/") and not os.path.isfile(os.path.join(base_dir, a))]
            if missing_rel:
                self.fail(f"Relative assets {rel}", f"missing: {missing_rel}")

        # Check CSS for external CDN @import/url()
        css_path = os.path.join(WWW_DIR, "remote", "assets", "app.css")
        if os.path.isfile(css_path):
            css_text = open(css_path, "r", encoding="utf-8").read()
            ext_css = re.findall(r"(?:@import|url)\s*\(\s*['\"]?(?:https?:)?//[^)'\"]+", css_text, re.I)
            if ext_css:
                self.fail("Zero-CDN app.css", f"external CSS URLs: {ext_css}")
            else:
                self.ok("Zero-CDN app.css", "zero external CDN URLs")
        else:
            self.fail("app.css", "missing src/xbox_driver/www/remote/assets/app.css")

        # Verify preview.html visibility-gated boot & index.html ES5 boot watchdog
        prev_path = os.path.join(WWW_DIR, "remote", "preview.html")
        if os.path.isfile(prev_path):
            prev_text = open(prev_path, "r", encoding="utf-8").read()
            if "visibilityState" not in prev_text or "visibilitychange" not in prev_text:
                self.fail("preview.html lazy boot", "must gate iframe boot on document.visibilityState / visibilitychange")
            else:
                self.ok("preview.html lazy boot", "visibility-gated iframe boot present")
            if re.search(r"index\.html\?[^\n\"']*apitoken", prev_text):
                self.fail("preview.html token safety", "must NEVER pass apitoken in iframe URL")
            else:
                self.ok("preview.html token safety", "apitoken not passed in iframe URL")

        idx_path = os.path.join(WWW_DIR, "remote", "index.html")
        if os.path.isfile(idx_path):
            idx_text = open(idx_path, "r", encoding="utf-8").read()
            if "XBOX_BOOT" not in idx_text:
                self.fail("index.html watchdog", "missing ES5 XBOX_BOOT boot watchdog")
            else:
                self.ok("index.html watchdog", "ES5 XBOX_BOOT watchdog present")

    # ---- 6. Docs & Legal Files ----------------------------------------------------------------
    def check_docs_legal(self):
        print("\n=== 6. Legal & Documentation Files ===")
        for fn in ("LICENSE", "NOTICE", "README.md"):
            full = os.path.join(ROOT, fn)
            if not os.path.isfile(full) or os.path.getsize(full) < 100:
                self.fail(fn, "missing or empty")
            else:
                self.ok(fn, f"{os.path.getsize(full)} bytes")
        notice_path = os.path.join(ROOT, "NOTICE")
        if os.path.isfile(notice_path):
            ntxt = open(notice_path, "r", encoding="utf-8").read()
            if "corytron" not in ntxt.lower() and "cory fair" not in ntxt.lower():
                self.fail("NOTICE attribution", "missing Cory Fair / corytron attribution")
            elif "openxbox" not in ntxt.lower():
                self.fail("NOTICE attribution", "missing OpenXbox attribution")
            else:
                self.ok("NOTICE attribution", "Cory Fair + OpenXbox attributed")

    # ---- 7. FakeXbox Unittest Suite -----------------------------------------------------------
    def check_fake_xbox(self):
        print("\n=== 7. FakeXbox Python Unittest Suite ===")
        res = subprocess.run(
            [sys.executable, "-m", "unittest", "discover", "-s", "tools/fake_xbox", "-p", "test_fake_xbox.py", "-v"],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            self.fail("FakeXbox unittest", res.stderr.strip() or res.stdout.strip())
        else:
            m = re.search(r"Ran (\d+) tests?", res.stderr)
            count = m.group(1) if m else "?"
            self.ok("FakeXbox unittest", f"{count} tests passed")

    # ---- 8. Build & .c4z Verification ---------------------------------------------------------
    def check_build_and_c4z(self):
        print("\n=== 8. ./build.sh & dist/xbox_driver.c4z Verification ===")
        build_sh = os.path.join(ROOT, "build.sh")
        if not os.path.isfile(build_sh):
            self.fail("build.sh", "missing root build.sh")
            return
        res = subprocess.run(["bash", build_sh], cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            self.fail("./build.sh", (res.stdout + "\n" + res.stderr).strip())
            return
        self.ok("./build.sh", "exit 0")

        if not os.path.isfile(C4Z_PATH):
            self.fail("dist/xbox_driver.c4z", "archive not produced")
            return

        with zipfile.ZipFile(C4Z_PATH, "r") as zf:
            bad_zip = zf.testzip()
            if bad_zip is not None:
                self.fail("c4z CRC check", f"corrupt member: {bad_zip}")
                return
            names = set(zf.namelist())

        must_have = {
            "driver.xml",
            "driver.lua",
            "www/documentation.html",
            "www/remote/index.html",
            "www/remote/preview.html",
            "www/remote/assets/app.css",
            "www/remote/assets/app.js",
            "www/remote/assets/qr.js",
        }
        for mod_rel in REQUIRED_MODULES:
            must_have.add(mod_rel)
        for icon_rel, _, _ in REQUIRED_ICONS:
            must_have.add("www/" + icon_rel)

        missing = sorted(must_have - names)
        if missing:
            self.fail("c4z contents", f"missing required files in archive: {missing}")
        else:
            size_kb = os.path.getsize(C4Z_PATH) / 1024.0
            self.ok("c4z contents", f"{len(names)} files, {size_kb:.1f} KB, all required files present")

        forbidden = [
            n for n in names
            if ".DS_Store" in n or n.endswith(".orig") or n.startswith(("tests/", "tools/"))
            or "devloop" in n or "xbox_series_x_" in n or n.startswith("www/images/")
            or n.endswith("ir.lua")
        ]
        if forbidden:
            self.fail("c4z hygiene", f"forbidden files inside .c4z: {forbidden}")
        else:
            self.ok("c4z hygiene", "zero stray/dev/junk/ir.lua files")

    def run_all(self, skip_build=False):
        self.check_driver_xml()
        self.check_lua_all()
        self.check_js()
        self.check_icons()
        self.check_html()
        self.check_docs_legal()
        self.check_fake_xbox()
        if not skip_build:
            self.check_build_and_c4z()

        print("\n============================================================")
        print(f"SUMMARY: {len(self.passed)} passed, {len(self.failures)} failed, {len(self.warnings)} warnings")
        if self.failures:
            print("\nFAILURES:")
            for name, detail in self.failures:
                print(f"  - {name}: {detail}")
            return 1
        print("ALL CHECKS PASSED.")
        return 0


def main():
    ap = argparse.ArgumentParser(description="Verify Control4 xbox_driver package and sources")
    ap.add_argument("--skip-build", action="store_true", help="Skip ./build.sh and .c4z verification")
    args = ap.parse_args()
    v = Verifier()
    sys.exit(v.run_all(skip_build=args.skip_build))


if __name__ == "__main__":
    main()
