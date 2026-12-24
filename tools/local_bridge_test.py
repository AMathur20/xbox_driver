#!/usr/bin/env python3
"""Unit & end-to-end integration tests for tools/local_bridge.py against tools/fake_xbox/.

Verifies real localhost UDP SmartGlass (discovery, P-256 ECDH + SHA-512 + AES-128-CBC + HMAC-SHA256,
4 channels without SystemBroadcast, settle, gamepad + Series X View/Menu inversion + analog triggers,
fragmented ConsoleStatus, MediaState + Seek, SystemText full flow, PowerOff + 0xDD02 wake) AND the
HTTP + Socket.IO/SSE WebView bridge endpoints.

Run with:
    python3 -m unittest tools/local_bridge_test.py -v
"""

from __future__ import annotations

import base64
import http.client
import json
import os
import queue
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import uuid

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS_DIR = os.path.join(REPO_ROOT, "tools")
FAKE_XBOX_DIR = os.path.join(TOOLS_DIR, "fake_xbox")
for p in (TOOLS_DIR, FAKE_XBOX_DIR):
    if p not in sys.path:
        sys.path.insert(0, p)

import fake_xbox as fx  # noqa: E402
import local_bridge as lb  # noqa: E402


def encode_xbox_cmd(action: str, payload: dict = None, req: str = None, session: str = "test-ui") -> dict:
    env = {
        "action": action,
        "session": session,
        "preview": True,
        "payload": payload or {},
    }
    if req:
        env["req"] = req
    b64 = base64.b64encode(json.dumps(env).encode("utf-8")).decode("ascii")
    return {"command": "XBOX_CMD", "tParams": {"DATA": b64}, "async": True}


def decode_ui_frame(frame: dict) -> dict:
    """Decode an SSE datatoui frame into {KIND: decoded_dict}."""
    dc = frame.get("data", frame).get("devicecommand", {})
    assert dc.get("command") == "XBOX_UI", f"unexpected command: {dc}"
    out = {}
    for p in dc.get("params", {}).get("param", []):
        b64 = p["value"]["static"]
        out[p["name"]] = json.loads(base64.b64decode(b64).decode("utf-8"))
    return out


class SSEReader:
    """Background HTTP reader for GET /api/v1/events SSE frames."""

    def __init__(self, host: str, port: int, client_id: str = "test-client"):
        self.host = host
        self.port = port
        self.client_id = client_id
        self.events: "queue.Queue[dict]" = queue.Queue()
        self.ready = threading.Event()
        self._stop = threading.Event()
        self._conn = None
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        if not self.ready.wait(timeout=5.0):
            raise RuntimeError("SSE stream did not become ready")

    def _run(self) -> None:
        conn = http.client.HTTPConnection(self.host, self.port, timeout=10)
        self._conn = conn
        conn.request("GET", f"/api/v1/events?client={self.client_id}")
        resp = conn.getresponse()
        assert resp.status == 200
        ev_name = None
        data_lines = []
        while not self._stop.is_set():
            try:
                raw_line = resp.fp.readline()
            except Exception:
                break
            if not raw_line:
                break
            line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
            if line == "":
                if ev_name == "ready":
                    self.ready.set()
                elif ev_name == "datatoui" and data_lines:
                    try:
                        frame = json.loads("\n".join(data_lines))
                        self.events.put(decode_ui_frame(frame))
                    except Exception:
                        pass
                ev_name = None
                data_lines = []
            elif line.startswith("event:"):
                ev_name = line[6:].strip()
            elif line.startswith("data:"):
                data_lines.append(line[5:].strip())
        try:
            conn.close()
        except Exception:
            pass

    def wait_for(self, predicate, timeout: float = 5.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            rem = max(0.05, deadline - time.monotonic())
            try:
                item = self.events.get(timeout=rem)
            except queue.Empty:
                continue
            if predicate(item):
                return item
        return None

    def close(self) -> None:
        self._stop.set()
        if self._conn and self._conn.sock:
            try:
                self._conn.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self._conn.close()
            except Exception:
                pass
        self._thread.join(timeout=2.0)


class TestProtocolAndHelpers(unittest.TestCase):
    def test_series_x_button_inversion_and_four_channels(self):
        self.assertEqual(lb.SERVICE_ORDER, ("SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote"))
        self.assertNotIn("SystemBroadcast", lb.SERVICES)
        self.assertNotIn("SystemBroadcast", lb.SERVICE_ORDER)
        # Hardware-verified Series X wire inversion: View -> 4 (Menu), Menu -> 8 (View)
        self.assertEqual(lb.BUTTONS[lb.LOGICAL_BUTTONS["View"]], 4)
        self.assertEqual(lb.BUTTONS[lb.LOGICAL_BUTTONS["Menu"]], 8)
        self.assertEqual(lb.BUTTONS[lb.LOGICAL_BUTTONS["A"]], 16)
        self.assertEqual(lb.BUTTONS[lb.LOGICAL_BUTTONS["Xbox"]], 2)

    def test_authenticated_connect_request_fragmentation(self):
        srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _: None)
        crypto = lb.SGCrypto.from_console_pubkey(srv.pubkey65)
        big_xsts = "eyJhbGciOiJSUzI1NiJ9." + ("A" * 1600) + ".sig"
        pkts = crypto.build_connect_requests(uuid.uuid4().bytes, request_num=0, userhash="1234567890", xsts=big_xsts)
        self.assertGreaterEqual(len(pkts), 2)
        reconstructed_jwt = []
        seen_uh = ""
        for idx, pkt in enumerate(pkts):
            _pt, ulen, plen, ver = lb.struct.unpack_from(">HHHH", pkt, 0)
            self.assertEqual(_pt, lb.PKT_CONNECT_REQUEST)
            self.assertEqual(ver, 2)
            unprot = pkt[8 : 8 + ulen]
            iv = unprot[82:98]
            signed, tag = pkt[:-32], pkt[-32:]
            # Verify console side derives identical shared key & MAC
            srv_crypto = fx.SGCrypto.from_keys(b"\x04" + unprot[18:82], privkey=srv.key)
            self.assertEqual(srv_crypto.hmac(signed), tag)
            plain = srv_crypto.aes_decrypt(srv_crypto.enc_key, iv, signed[8 + ulen :])[:plen]
            uh, pos = lb.unpack_sgstr(plain, 0)
            part, pos = lb.unpack_sgstr(plain, pos)
            req_num, g_start, g_end = lb.struct.unpack_from(">III", plain, pos)
            self.assertEqual(req_num, idx)
            self.assertEqual(g_start, 0)
            self.assertEqual(g_end, len(pkts))
            if idx == 0:
                seen_uh = uh
            reconstructed_jwt.append(part)
        self.assertEqual(seen_uh, "1234567890")
        self.assertEqual("".join(reconstructed_jwt), big_xsts)

    def test_dual_mode_oauth_client_selection(self):
        store = lb.StateStore(None)
        xbl_default = lb.XboxLiveClient(store)
        self.assertEqual(xbl_default.effective_client(), (lb.DEFAULT_PUBLIC_CLIENT_ID, "entra"))
        self.assertEqual(lb.DEFAULT_PUBLIC_CLIENT_ID, "1f907974-e22b-4810-a9de-d9647380c97e")

        xbl_entra = lb.XboxLiveClient(store, client_id_override="11111111-2222-3333-4444-555555555555")
        self.assertEqual(xbl_entra.effective_client(), ("11111111-2222-3333-4444-555555555555", "entra"))

        xbl_legacy = lb.XboxLiveClient(store, client_id_override="000000004C12AE6F")
        self.assertEqual(xbl_legacy.effective_client(), ("000000004C12AE6F", "live"))

    def test_stale_saved_rt_cleared_on_client_or_mode_migration(self):
        with tempfile.TemporaryDirectory() as td:
            sf = os.path.join(td, "state.json")
            # 1. Legacy live token from old 0000000048093EE3 client is automatically wiped on Entra default startup
            store = lb.StateStore(sf)
            store.set(
                "auth",
                {
                    "rt": "old-live-rt",
                    "rt_at": time.time(),
                    "client_mode": "live",
                    "client_id": "0000000048093EE3",
                },
            )
            logs = []
            xbl = lb.XboxLiveClient(lb.StateStore(sf), log_fn=lambda lvl, msg: logs.append((lvl, msg)))
            self.assertIsNone(xbl.rt)
            self.assertEqual(xbl.status, "none")
            self.assertIsNone(lb.StateStore(sf).get("auth"))
            self.assertTrue(any("cleared stale saved sign-in" in m for _, m in logs))

            # 2. Valid matching Entra client_id + mode is preserved
            store2 = lb.StateStore(sf)
            store2.set(
                "auth",
                {
                    "rt": "good-entra-rt",
                    "rt_at": time.time(),
                    "client_mode": "entra",
                    "client_id": lb.DEFAULT_PUBLIC_CLIENT_ID,
                },
            )
            xbl2 = lb.XboxLiveClient(lb.StateStore(sf))
            self.assertEqual(xbl2.rt, "good-entra-rt")
            self.assertEqual(xbl2.status, "ok")

            # 3. Switching to a different Entra override UUID clears the old client's rt
            xbl3 = lb.XboxLiveClient(lb.StateStore(sf), client_id_override="11111111-2222-3333-4444-555555555555")
            self.assertIsNone(xbl3.rt)
            self.assertEqual(xbl3.status, "none")

    def test_token_redaction_and_state_file_permissions(self):
        sample = 'Authorization: XBL3.0 x=987654321;eyJfakeToken refresh_token="secret_rt_value" access_token=secret_at'
        redacted = lb.redact(sample)
        self.assertNotIn("eyJfakeToken", redacted)
        self.assertNotIn("secret_rt_value", redacted)
        self.assertNotIn("secret_at", redacted)

        with tempfile.TemporaryDirectory() as td:
            sf = os.path.join(td, "bridge_state.json")
            store = lb.StateStore(sf)
            store.set("auth", {"rt": "super-secret-refresh-token"})
            mode = stat.S_IMODE(os.stat(sf).st_mode)
            self.assertEqual(mode, 0o600)

    def test_socket_io_shim_js_syntax(self):
        # Verify JS shim parses cleanly with Node if installed
        try:
            proc = subprocess.run(
                ["node", "-e", "new Function(require('fs').readFileSync(0,'utf8'))"],
                input=lb.SOCKET_IO_SHIM_JS.encode("utf-8"),
                capture_output=True,
                timeout=5,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", errors="replace"))
        except FileNotFoundError:
            self.skipTest("node not installed")

    def test_rps_ticket_format_and_user_auth_fallback(self):
        # No double-prefixing
        self.assertEqual(lb._format_rps_ticket("t=ABC123", ""), "ABC123")
        self.assertEqual(lb._format_rps_ticket("d=ABC123", "d="), "d=ABC123")
        self.assertEqual(lb._format_rps_ticket("ABC123", "t="), "t=ABC123")
        self.assertEqual(lb._format_rps_ticket("ABC123", ""), "ABC123")

        # Live mode fallback: bare/v1 -> 403, d=/v1 -> 200; caches d=/v1 for next call
        calls = []
        orig_http = lb._http_json_ex

        def fake_http(method, url, headers=None, body=None, timeout=15.0):
            parsed_body = json.loads(body.decode("utf-8"))
            ticket = parsed_body["Properties"]["RpsTicket"]
            contract = (headers or {}).get("x-xbl-contract-version")
            calls.append((ticket, contract))
            if ticket == "RAWTOK":
                return 403, {}, "Forbidden", {"x-err": "2148916299"}
            if ticket == "d=RAWTOK":
                return (
                    200,
                    {
                        "Token": "USER_JWT",
                        "NotAfter": "2030-01-01T00:00:00.0000000Z",
                        "DisplayClaims": {"xui": [{"uhs": "12345"}]},
                    },
                    "{}",
                    {},
                )
            return 403, {}, "", {}

        lb._http_json_ex = fake_http
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.status = "ok"
            xbl.rt = "rt1"
            xbl.access = {"token": "t=RAWTOK", "exp": time.time() + 3600, "mode": "live"}
            self.assertTrue(xbl._auth_user())
            self.assertEqual(calls, [("RAWTOK", "1"), ("d=RAWTOK", "1")])
            self.assertEqual(xbl.user["uhs"], "12345")
            self.assertEqual(xbl.rps_pref["live"][0], "d=/v1")

            # Second call tries cached winner (d=/v1) first!
            calls.clear()
            self.assertTrue(xbl._auth_user())
            self.assertEqual(calls, [("d=RAWTOK", "1")])

            # sign_out clears rps_pref
            xbl.sign_out()
            self.assertEqual(xbl.rps_pref, {})
        finally:
            lb._http_json_ex = orig_http

    def test_user_auth_xerr_short_circuit_and_exhaustion_diagnostics(self):
        orig_http = lb._http_json_ex
        calls = []

        # 1. Known account XErr in X-Err response header stops immediately on first attempt
        def fake_known_xerr(method, url, headers=None, body=None, timeout=15.0):
            calls.append(url)
            return 401, {}, "", {"X-Err": "2148916233"}

        lb._http_json_ex = fake_known_xerr
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.status = "ok"
            xbl.rt = "rt1"
            xbl.access = {"token": "TOK", "exp": time.time() + 3600, "mode": "live"}
            self.assertFalse(xbl._auth_user())
            self.assertEqual(len(calls), 1)
            self.assertEqual(xbl.status, "needed")
            self.assertIn("no Xbox profile", xbl.reason)
        finally:
            lb._http_json_ex = orig_http

        # 2. All 4 live formats fail with 403/00000005 -> logs all tried formats, drops persisted rt, redacts secrets
        calls.clear()
        logs = []
        secret_tok = "SUPERSECRETTOKEN0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"

        def fake_all_403(method, url, headers=None, body=None, timeout=15.0):
            calls.append((headers or {}).get("x-xbl-contract-version"))
            return 403, {"Message": f"Bad ticket {secret_tok}"}, "", {"x-err": "00000005"}

        lb._http_json_ex = fake_all_403
        try:
            with tempfile.TemporaryDirectory() as td:
                sf = os.path.join(td, "state.json")
                xbl = lb.XboxLiveClient(lb.StateStore(sf), log_fn=lambda lvl, msg: logs.append((lvl, msg)))
                xbl.status = "ok"
                xbl.rt = "rt-doomed"
                xbl._persist_auth()
                xbl.access = {"token": "TOK", "exp": time.time() + 3600, "mode": "live"}
                self.assertFalse(xbl._auth_user())
                self.assertEqual(calls, ["1", "1", "1", "0"])
                self.assertEqual(xbl.status, "needed")
                self.assertIsNone(xbl.rt)
                self.assertIsNone(lb.StateStore(sf).get("auth"))
                self.assertIn("HTTP 403", xbl.reason)
                self.assertIn("XErr 00000005", xbl.reason)
                self.assertIn("Entra ID OAuth Client ID Override", xbl.reason)
                self.assertNotIn(secret_tok, xbl.reason)
                warn_lines = [m for lvl, m in logs if lvl == "warn"]
                self.assertTrue(
                    any("bare/v1:HTTP403/00000005" in m and "t=/v0:HTTP403/00000005" in m for m in warn_lines),
                    f"Expected all candidate codes logged, got {warn_lines}",
                )
        finally:
            lb._http_json_ex = orig_http

        # 3. _auth_xsts reads X-Err header fallback when JSON XErr is absent
        def fake_xsts_hdr(method, url, headers=None, body=None, timeout=15.0):
            return 401, {}, "", {"x-err": "2148916238"}

        lb._http_json_ex = fake_xsts_hdr
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.status = "ok"
            xbl.rt = "rt1"
            xbl.user = {"token": "USER_TOK", "uhs": "123", "na": time.time() + 3600}
            self.assertFalse(xbl._auth_xsts())
            self.assertEqual(xbl.status, "needed")
            self.assertIn("child account", xbl.reason)
        finally:
            lb._http_json_ex = orig_http

    def test_http_server_suppresses_disconnect_tracebacks(self):
        # Verify BridgeHTTPServer.handle_error silently ignores BrokenPipeError/ConnectionResetError
        dummy = object.__new__(lb.BridgeHTTPServer)
        for exc_cls in (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            try:
                raise exc_cls("client closed socket")
            except exc_cls:
                # Should return cleanly without printing or raising
                dummy.handle_error(None, ("127.0.0.1", 12345))

    def test_discovery_flags_bit_order(self):
        # Bit 1 (0x02) = AllowAuthenticatedUsers, Bit 2 (0x04) = AllowAnonymousUsers
        srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _: None)
        for flags, exp_auth, exp_anon in (
            (0x02, True, False),
            (0x04, False, True),
            (0x06, True, True),
            (0x00, False, False),
        ):
            body = (
                lb.struct.pack(">IH", flags, 1)
                + lb.pack_sgstr("Xbox")
                + lb.pack_sgstr(str(srv.uuid))
                + lb.struct.pack(">IH", 0, len(srv.cert_der))
                + srv.cert_der
            )
            pkt = lb.struct.pack(">HHH", lb.PKT_DISCOVERY_RESPONSE, len(body), 2) + body
            info = lb.parse_discovery_response(pkt)
            self.assertIsNotNone(info)
            self.assertEqual(info["accepts_authenticated"], exp_auth)
            self.assertEqual(info["accepts_anonymous"], exp_anon)

    def test_ack_low_watermark_rejected_list_and_untracked_heartbeat(self):
        srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _: None)
        sg = lb.SmartGlassSession(ip=None, log_fn=lambda *_: None)
        try:
            sent = []
            sg._send_raw = lambda data, addr=None: sent.append(data)
            with sg._lock:
                sg.ctx = lb.SGCrypto.from_console_pubkey(srv.pubkey65)
                sg.participant = 7
                sg.state = "joining"
                sg.tx_seq = 12
                sg.join_seq = 5
                sg.pending = {
                    5: {"data": b"x", "tries": 1, "type": "LocalJoin", "next_at": 0},
                    10: {"data": b"x", "tries": 1, "type": "MediaCommand", "next_at": 0},
                    11: {"data": b"x", "tries": 1, "type": "MediaCommand", "next_at": 0},
                    12: {"data": b"x", "tries": 1, "type": "MediaCommand", "next_at": 0},
                }
                # Untracked heartbeat Ack must NOT enter self.pending
                hb_seq = sg._send_msg(
                    "Ack", lb.encode_ack(0, [], []), channel=lb.CHANNEL_CORE, need_ack=True, track=False
                )
                self.assertNotIn(hb_seq, sg.pending)

                # Incoming Ack with low_watermark=10 clears seq 5 & 10 (triggering 4 StartChannelRequests!),
                # rejected_list=[12] clears seq 12, leaving seq 11 pending.
                sg._dispatch_body_locked("Ack", lb.encode_ack(10, [], [12]))
                self.assertNotIn(5, sg.pending)
                self.assertNotIn(10, sg.pending)
                self.assertNotIn(12, sg.pending)
                self.assertIn(11, sg.pending)
                self.assertEqual(set(sg.channel_reqs.values()), set(lb.SERVICE_ORDER))
        finally:
            sg.stop()

    def test_empty_payload_console_message_acks_and_advances_rx_contig(self):
        srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _: None)
        removed_calls = []
        sg = lb.SmartGlassSession(ip=None, on_media_removed=lambda: removed_calls.append(True), log_fn=lambda *_: None)
        try:
            sent = []
            sg._send_raw = lambda data, addr=None: sent.append(data)
            with sg._lock:
                sg.ctx = lb.SGCrypto.from_console_pubkey(srv.pubkey65)
                sg.participant = 9
                sg.state = "ready"
                sg.rx_contig = 4
                sg.media_title = 12345
                sg.last_rx = 100.0
                # 26-byte header-only MediaControllerRemoved (plen=0, authenticated=False, need_ack=True)
                pkt = sg.ctx.encode_message(
                    "MediaControllerRemoved",
                    b"",
                    seq=5,
                    src=0,
                    tgt=9,
                    channel=lb.CHANNEL_CORE,
                    need_ack=True,
                )
                self.assertEqual(len(pkt), 26)
                sg._on_datagram_locked(pkt, ("127.0.0.1", 5050))
                # Security hardening: last_rx NOT refreshed
                self.assertEqual(sg.last_rx, 100.0)
                # Window advances, Ack sent, and MediaControllerRemoved dispatched
                self.assertEqual(sg.rx_contig, 5)
                self.assertEqual(len(sent), 1)
                self.assertEqual(len(removed_calls), 1)
        finally:
            sg.stop()

    def test_prefer_anonymous_connect_and_auto_auth_fallback(self):
        srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _: None)
        auth_calls = []
        auth_done = threading.Event()

        def fake_creds():
            auth_calls.append(True)
            auth_done.set()
            return ("uhs123", "xsts_token_abc")

        sg = lb.SmartGlassSession(ip="127.0.0.1", auth_creds_fn=fake_creds, log_fn=lambda *_: None)
        try:
            sent = []
            sg._send_raw = lambda data, addr=None: sent.append(data)
            with sg._lock:
                sg.discovery_info = {
                    "pubkey": srv.pubkey65,
                    "live_id": srv.liveid,
                    "accepts_anonymous": True,
                    "accepts_authenticated": True,
                }
                sg._start_attempt()
                # Fast 1-packet anonymous connect without calling auth_creds_fn
                self.assertFalse(sg.used_auth)
                self.assertEqual(len(auth_calls), 0)
                self.assertEqual(len(sent), 1)

                # Simulate ConnectResponse result=3 (AnonymousConnectionDisabled)
                iv = b"\x11" * 16
                prot = lb.struct.pack(">HHI", 3, 0, 0)
                hdr = lb.struct.pack(">HHHH", lb.PKT_CONNECT_RESPONSE, 16, len(prot), 2)
                buf = hdr + iv + sg.ctx.aes_encrypt(sg.ctx.enc_key, iv, lb.pad16(prot))
                resp = buf + sg.ctx.hmac(buf)
                sg._on_datagram_locked(resp, ("127.0.0.1", 5050))
                self.assertTrue(sg._force_auth)

            # Worker thread fetches creds non-blockingly and transmits authenticated ConnectRequest
            self.assertTrue(auth_done.wait(timeout=2.0))
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline and not sg.used_auth:
                time.sleep(0.02)
            self.assertTrue(sg.used_auth)
            self.assertGreaterEqual(len(sent), 2)
        finally:
            sg.stop()

    def test_xccs_list_devices_parses_string_false_remote_enabled(self):
        orig_http = lb._http_json_ex

        def fake_http(method, url, headers=None, body=None, timeout=15.0):
            return (
                200,
                {
                    "result": [
                        {
                            "id": "FD00112233445566",
                            "name": "Xbox A",
                            "consoleType": "XboxSeriesX",
                            "powerState": "On",
                            "remoteManagementEnabled": "False",
                        },
                        {
                            "id": "FD00112233445577",
                            "name": "Xbox B",
                            "consoleType": "XboxSeriesS",
                            "powerState": "ConnectedStandby",
                            "remoteManagementEnabled": "True",
                        },
                    ]
                },
                "{}",
                {},
            )

        lb._http_json_ex = fake_http
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.get_creds = lambda: {"header": "XBL3.0 x=1;tok", "uhs": "1", "xsts": "tok", "xuid": "2", "gamertag": "G"}
            ok, devs = xbl.list_devices()
            self.assertTrue(ok)
            self.assertFalse(devs[0]["remoteEnabled"])
            self.assertTrue(devs[1]["remoteEnabled"])
        finally:
            lb._http_json_ex = orig_http

    def test_power_off_prefers_xccs_and_never_sets_optimistic_asleep(self):
        bridge = lb.LocalBridge(ip="127.0.0.1", xbox_port=5050, live_id="FD00112233445566")
        try:
            bridge.device["powerState"] = "On"
            bridge.device["connection"] = "Connected"
            bridge.POWER_WATCH_DELAYS = (0.05, 0.1)

            xccs_calls = []
            sg_off_calls = []
            bridge.xbl.signed_in = lambda: True
            bridge.xbl.turn_off = lambda lid: (xccs_calls.append(lid), (True, "OK"))[1]
            bridge.sg.power_off = lambda lid=None: (sg_off_calls.append(lid), True)[1]

            # Console stays awake answering 0xDD00
            orig_probe = lb.probe_xbox_unicast
            lb.probe_xbox_unicast = lambda ip, port=5050, timeout=1.2, tries=2: {
                "ip": ip,
                "port": port,
                "live_id": "FD00112233445566",
                "name": "Xbox",
                "accepts_anonymous": True,
            }
            try:
                bridge._handle_power_async("req-sleep", "off")
                # XCCS Power/TurnOff MUST be called first; local sg.power_off NOT called
                self.assertEqual(xccs_calls, ["FD00112233445566"])
                self.assertEqual(sg_off_calls, [])
                # NEVER optimistically marked Asleep
                self.assertEqual(bridge.device["powerState"], "On")

                # After watch window elapses with console still awake, stays On with clear warning
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline and "did not go to sleep" not in bridge.device["lastError"]:
                    time.sleep(0.02)
                self.assertEqual(bridge.device["powerState"], "On")
                self.assertIn("did not go to sleep", bridge.device["lastError"])
            finally:
                lb.probe_xbox_unicast = orig_probe
        finally:
            bridge.shutdown()

    def test_wake_broadcast_fallback_on_ehostdown(self):
        logs = []
        sent_targets = []
        orig_enum = lb._enumerate_lan_ipv4_interfaces
        lb._enumerate_lan_ipv4_interfaces = lambda: [("192.0.2.5", "192.0.2.255")]
        sg = lb.SmartGlassSession(ip="192.0.2.42", port=5050, live_id="FD00112233445566", log_fn=lambda l, m: logs.append((l, m)))
        try:
            class FakeSock:
                def sendto(self, data, addr):
                    if addr[0] == "192.0.2.42":
                        raise OSError(getattr(lb.errno, "EHOSTDOWN", 64), "Host is down")
                    sent_targets.append(addr)
                    return len(data)

                def close(self):
                    pass

            with sg._lock:
                old_sock = sg._sock
                sg._sock = FakeSock()
                try:
                    sg._wake_bcast_targets = [("255.255.255.255", 5050), ("192.0.2.255", 5050)]
                    sg._wake_unicast_err_logged = False
                    pkt = lb.build_power_on_packet("FD00112233445566")
                    for _ in range(5):
                        sg._send_wake_pulse_locked(pkt)
                finally:
                    sg._sock = old_sock

            # All 5 pulses went to both 255.255.255.255:5050 and subnet broadcast 192.0.2.255:5050
            self.assertEqual(sent_targets.count(("255.255.255.255", 5050)), 5)
            self.assertEqual(sent_targets.count(("192.0.2.255", 5050)), 5)
            # Noisy EHOSTDOWN logged ONCE at info, ZERO warn spam
            warn_logs = [m for l, m in logs if l == "warn"]
            info_logs = [m for l, m in logs if l == "info" and "continuing via LAN broadcast" in m]
            self.assertEqual(warn_logs, [])
            self.assertEqual(len(info_logs), 1)
        finally:
            lb._enumerate_lan_ipv4_interfaces = orig_enum
            sg.stop()

    def test_xccs_wakeup_error_calling_wns_retry_and_power_options_hint(self):
        logs = []
        results = []
        orig_http = lb._http_json_ex
        cmd_calls = []

        def fake_http(method, url, headers=None, body=None, timeout=15.0):
            if "/commands" in url:
                cmd_calls.append(json.loads(body.decode("utf-8")))
                return (
                    200,
                    {"status": {"errorCode": "ErrorCallingWNS", "errorMessage": "WNS channel unreachable"}},
                    "{}",
                    {},
                )
            if "/lists/devices" in url:
                return (
                    200,
                    {
                        "result": [
                            {
                                "id": "FD00112233445566",
                                "name": "Xbox",
                                "consoleType": "XboxSeriesX",
                                "powerState": "Off",
                                "remoteManagementEnabled": "True",
                            }
                        ]
                    },
                    "{}",
                    {},
                )
            return 404, {}, "", {}

        lb._http_json_ex = fake_http
        bridge = lb.LocalBridge(ip="127.0.0.1", xbox_port=59999, live_id="FD00112233445566")
        try:
            bridge.device["powerState"] = "Asleep"
            bridge.xbl.XCCS_RETRY_GAPS = (0.01, 0.01)
            bridge.xbl._log_fn = lambda l, m: logs.append((l, m))
            bridge.xbl.signed_in = lambda: True
            bridge.xbl.get_creds = lambda: {
                "header": "XBL3.0 x=1;tok",
                "uhs": "1",
                "xsts": "tok",
                "xuid": "2",
                "gamertag": "G",
            }
            bridge.push_result = lambda req, ok, msg="": results.append((req, ok, msg))
            bridge.sg.wake = lambda lid=None: True
            bridge._start_power_watch = lambda target: None

            bridge._handle_power_async("req-wake", "on")
            # 3 total attempts (1 initial + 2 retries on ErrorCallingWNS)
            self.assertEqual(len(cmd_calls), 3)
            self.assertEqual(cmd_calls[0]["type"], "Power")
            self.assertEqual(cmd_calls[0]["command"], "WakeUp")
            self.assertEqual(cmd_calls[0]["linkedXboxId"], "FD00112233445566")
            # Raw XCCS errorCode + errorMessage logged
            self.assertTrue(any("errorCode=ErrorCallingWNS" in m and "WNS channel unreachable" in m for _, m in logs))
            # UI RESULT surfaces cloud powerState=Off + Power options > Sleep hint
            self.assertEqual(len(results), 1)
            self.assertFalse(results[0][1])
            self.assertIn("powerState=Off", results[0][2])
            self.assertIn("Power options > Sleep", results[0][2])
            self.assertIn("Power options > Sleep", bridge.device["lastError"])

            # If local wake already brought console to On while WNS failed, report ok=True
            results.clear()
            bridge.device["powerState"] = "On"
            bridge._handle_power_async("req-wake-lan", "on")
            self.assertEqual(results, [("req-wake-lan", True, "Console woke up on LAN")])
        finally:
            lb._http_json_ex = orig_http
            bridge.shutdown()

    def test_format_last_seen_and_offline_friends(self):
        now = 1_750_000_000.0
        self.assertEqual(lb.format_last_seen(now - 20, now), "Last seen just now")
        self.assertEqual(lb.format_last_seen(now - 300, now), "Last seen 5m ago")
        self.assertEqual(lb.format_last_seen(now - 7200, now), "Last seen 2h ago")
        self.assertEqual(lb.format_last_seen(now - 3 * 86400, now), "Last seen 3d ago")
        self.assertEqual(lb.format_last_seen("", now), "")
        self.assertEqual(lb.format_last_seen(0, now), "")

        orig_http = lb._http_json_ex
        two_hours_ago = lb.datetime.datetime.fromtimestamp(
            time.time() - 7200, tz=lb.datetime.timezone.utc
        ).strftime("%Y-%m-%dT%H:%M:%SZ")

        def fake_http(method, url, headers=None, body=None, timeout=15.0):
            if "peoplehub" in url:
                return (
                    200,
                    {
                        "people": [
                            {
                                "xuid": "1001",
                                "gamertag": "OnlinePal",
                                "presenceState": "Online",
                                "presenceText": "Halo Infinite",
                                "presenceDevices": ["Scarlett"],
                            },
                            {
                                "xuid": "1002",
                                "gamertag": "OfflinePal",
                                "presenceState": "Offline",
                                "presenceText": "Offline",
                                "lastSeenDateTimeUtc": two_hours_ago,
                            },
                        ]
                    },
                    "{}",
                    {},
                )
            return 200, [], "[]", {}

        lb._http_json_ex = fake_http
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.get_creds = lambda: {
                "header": "XBL3.0 x=1;tok",
                "uhs": "1",
                "xsts": "tok",
                "xuid": "999",
                "gamertag": "Me",
            }
            self.assertTrue(xbl.fetch_friends())
            self.assertEqual(len(xbl.friends["online"]), 1)
            self.assertEqual(xbl.friends["online"][0]["lastSeenText"], "")
            self.assertEqual(len(xbl.friends["offline"]), 1)
            off = xbl.friends["offline"][0]
            self.assertEqual(off["lastSeen"], two_hours_ago)
            self.assertEqual(off["lastSeenText"], "Last seen 2h ago")
            self.assertEqual(off["statusText"], "Last seen 2h ago")
        finally:
            lb._http_json_ex = orig_http

    def test_achievements_baseline_presignin_and_age_filtering(self):
        orig_http = lb._http_json_ex
        now = 1_750_000_000.0
        iso = lambda ts: lb.datetime.datetime.fromtimestamp(ts, tz=lb.datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        state = {"count": 10}

        def fake_http(method, url, headers=None, body=None, timeout=15.0):
            if "titlehub" in url:
                return (
                    200,
                    {"titles": [{"titleId": "2043073184", "name": "Halo Infinite", "achievement": {"currentAchievements": state["count"]}}]},
                    "{}",
                    {},
                )
            if "achievements.xboxlive.com" in url:
                return (
                    200,
                    {
                        "achievements": [
                            {
                                "id": "old-age",
                                "name": "Too Old",
                                "progressState": "Achieved",
                                "progression": {"timeUnlocked": iso(now - 7200)},
                                "rewards": [{"type": "Gamerscore", "value": "10"}],
                            },
                            {
                                "id": "pre-signin",
                                "name": "Before SignIn",
                                "progressState": "Achieved",
                                "progression": {"timeUnlocked": iso(now - 600)},
                                "rewards": [{"type": "Gamerscore", "value": "15"}],
                            },
                            {
                                "id": "fresh-1",
                                "name": "Fresh Unlock",
                                "progressState": "Achieved",
                                "progression": {"timeUnlocked": iso(now - 30)},
                                "rewards": [{"type": "Gamerscore", "value": "25"}],
                                "rarity": {"currentPercentage": 8.5},
                            },
                        ]
                    },
                    "{}",
                    {},
                )
            return 404, {}, "", {}

        lb._http_json_ex = fake_http
        try:
            xbl = lb.XboxLiveClient(lb.StateStore(None))
            xbl.signed_in_at = now - 300  # signed in 5 minutes ago
            xbl.get_creds = lambda: {
                "header": "XBL3.0 x=1;tok",
                "uhs": "1",
                "xsts": "tok",
                "xuid": "999",
                "gamertag": "Me",
            }
            # 1st poll: baseline only (no fresh unlocks returned, but last_achievement populated for UI)
            self.assertEqual(xbl.poll_achievements(now_epoch=now), [])
            self.assertTrue(xbl._ach_baselined)
            self.assertIsNotNone(xbl.last_achievement)

            # 2nd poll with count bump: filters out >1h old & pre-sign-in, returns only Fresh Unlock
            state["count"] = 11
            fresh = xbl.poll_achievements(now_epoch=now)
            self.assertEqual(len(fresh), 1)
            self.assertEqual(fresh[0]["name"], "Fresh Unlock")
            self.assertEqual(fresh[0]["gamerscore"], 25)
            self.assertEqual(fresh[0]["rarity"], "8.5%")
            self.assertEqual(xbl.last_achievement["name"], "Fresh Unlock")

            # 3rd poll with another bump does not re-emit already-seen Fresh Unlock
            state["count"] = 12
            self.assertEqual(xbl.poll_achievements(now_epoch=now), [])
        finally:
            lb._http_json_ex = orig_http

    def test_periodic_cloud_poll_intervals_and_volume_snapshot_parity(self):
        bridge = lb.LocalBridge(ip="127.0.0.1", xbox_port=59999, live_id="FD00112233445566")
        try:
            # Verify volume snapshot parity fields
            snap = bridge.build_snapshot()
            for key in ("room", "volume"):
                v = snap[key]
                self.assertEqual(v["roomId"], 1)
                self.assertEqual(v["volume"], 45)
                self.assertEqual(v["level"], 45)
                self.assertTrue(v["enabled"])
                self.assertTrue(v["xboxSelected"])
                self.assertTrue(v["hasVolumeControl"])
                self.assertEqual(v["disabledReason"], "")

            # Unsigned -> no cloud polls run
            bridge.xbl.signed_in = lambda: False
            self.assertEqual(bridge._run_cloud_poll_step(now=1000.0), [])

            # Signed in -> verify exact cadences (30s gamers, 60s People friends / gaming ach, 15m storage/idle ach, 30m idle friends)
            bridge.xbl.signed_in = lambda: True
            bridge.xbl.poll_storage = lambda lid: (True, bridge.xbl.storage)
            bridge.xbl.fetch_friends = lambda: True
            bridge.xbl._poll_monitored_gamers = lambda: None
            bridge.xbl.poll_achievements = lambda: []

            t0 = 1000.0
            bridge._last_storage_poll = t0
            bridge._last_friends_poll = t0
            bridge._last_gamers_poll = t0
            bridge._last_ach_poll = t0

            # +30s: gamers only
            self.assertEqual(bridge._run_cloud_poll_step(now=t0 + 30.0), ["gamers"])

            # +60s with People tab open & gaming: friends (60s) + achievements (60s)
            bridge._people_tab_open = True
            bridge.now_playing["isGame"] = True
            self.assertEqual(bridge._run_cloud_poll_step(now=t0 + 60.0), ["friends", "achievements"])

            # +120s with People tab closed & idle: gamers only
            bridge._people_tab_open = False
            bridge.now_playing["isGame"] = False
            self.assertEqual(bridge._run_cloud_poll_step(now=t0 + 120.0), ["gamers"])

            # +960s (15m since t0+60): storage + gamers + idle achievements
            ran_960 = bridge._run_cloud_poll_step(now=t0 + 960.0)
            self.assertEqual(ran_960, ["storage", "gamers", "achievements"])

            # +1860s (30m since t0+60): storage + idle friends + idle achievements
            ran_1860 = bridge._run_cloud_poll_step(now=t0 + 1860.0)
            self.assertEqual(ran_1860, ["storage", "friends", "achievements"])
        finally:
            bridge.shutdown()


class TestLocalBridgeEndToEnd(unittest.TestCase):
    """Full end-to-end integration test over real localhost UDP + HTTP/SSE against FakeXbox."""

    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.state_file = os.path.join(self.tmpdir.name, "state.json")
        self.fake = fx.FakeXbox(
            port=0,
            bind="127.0.0.1",
            control=0,
            liveid="FD00112233445566",
            name="Living Room Xbox",
            input_warmup=0.05,
            log=lambda _line: None,
        ).start()
        self.httpd, self.bridge = lb.create_bridge_server(
            host="127.0.0.1",
            port=0,
            ip="127.0.0.1",
            xbox_port=self.fake.port,
            state_file=self.state_file,
            auto_discover=False,
            settle_sec=0.15,
        )
        self.bridge.POWER_WATCH_DELAYS = (0.05, 0.15, 0.3)
        self.bridge.PRESENCE_POLL_SEC = 0.25
        self.http_port = self.httpd.server_port
        self.http_thread = threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        self.http_thread.start()

    def tearDown(self):
        self.httpd.shutdown()
        self.bridge.shutdown()
        self.httpd.server_close()
        self.http_thread.join(timeout=3.0)
        self.fake.stop()
        self.tmpdir.cleanup()

    def _ctl(self, cmd: str, **kw) -> dict:
        with socket.create_connection(("127.0.0.1", self.fake.control_port), timeout=5) as s:
            s.sendall((json.dumps(dict(cmd=cmd, **kw)) + "\n").encode("utf-8"))
            line = b""
            while not line.endswith(b"\n"):
                chunk = s.recv(4096)
                if not chunk:
                    break
                line += chunk
        return json.loads(line.decode("utf-8"))

    def _http_get(self, path: str):
        conn = http.client.HTTPConnection("127.0.0.1", self.http_port, timeout=5)
        try:
            conn.request("GET", path)
            resp = conn.getresponse()
            body = resp.read()
            headers = dict(resp.getheaders())
            return resp.status, headers, body
        finally:
            conn.close()

    def _post_cmd(self, body_obj: dict) -> tuple:
        raw = json.dumps(body_obj).encode("utf-8")
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.http_port}/api/v1/items/local/commands",
            data=raw,
            headers={"Content-Type": "application/json", "Authorization": "Bearer local"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))

    def _wait_ready(self, timeout: float = 5.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.bridge.sg.is_ready():
                return
            time.sleep(0.05)
        self.fail(f"SmartGlass session did not become ready (state={self.bridge.sg.state})")

    def _wait_event(self, predicate, timeout: float = 5.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            evs = self._ctl("events")["events"]
            matches = [e for e in evs if predicate(e)]
            if matches:
                return matches
            time.sleep(0.05)
        return []

    def test_http_static_redirects_and_socket_io_endpoints(self):
        # Root redirects to index.html?preview=1&apihost=...&driverid=local&apitoken=local
        status, headers, _ = self._http_get("/")
        self.assertEqual(status, 302)
        loc = headers.get("Location", "")
        self.assertIn("/index.html?preview=1&apihost=127.0.0.1:", loc)
        self.assertIn("driverid=local&apitoken=local", loc)

        # Static WebView files
        status, _, body = self._http_get("/index.html")
        self.assertEqual(status, 200)
        self.assertIn(b"Xbox Controller", body)

        status, _, body = self._http_get("/preview.html")
        self.assertEqual(status, 200)
        self.assertIn(b"Composer Pro Preview", body)

        status, _, body = self._http_get("/assets/app.js")
        self.assertEqual(status, 200)
        self.assertIn(b"normalizeDataToUiEnvelope", body)

        # Socket.IO shim
        status, headers, body = self._http_get("/socket.io/socket.io.js?JWT=local")
        self.assertEqual(status, 200)
        self.assertIn("javascript", headers.get("Content-Type", ""))
        self.assertIn(b"EventSource", body)
        self.assertIn(b"io.connect", body)

        # DataToUI subscription endpoint
        status, _, body = self._http_get(
            "/api/v1/items/local/datatoui?messagefilterq=%7B%7D&SubscriptionClient=eng123"
        )
        self.assertEqual(status, 200)
        sub = json.loads(body.decode("utf-8"))
        self.assertEqual(sub["subscriptionId"], "sub-eng123")

        # Icons directory serving (check first png if present)
        _, icons_dir = lb.find_www_dirs()
        if os.path.isdir(icons_dir):
            pngs = [f for f in os.listdir(icons_dir) if f.endswith(".png")]
            if pngs:
                status, headers, _ = self._http_get(f"/icons/{pngs[0]}")
                self.assertEqual(status, 200)
                self.assertIn("image/png", headers.get("Content-Type", ""))

        # Path traversal blocked
        status, _, _ = self._http_get("/../../driver.lua")
        self.assertIn(status, (403, 404))

        # /preview redirects to preview.html
        status, headers, _ = self._http_get("/preview")
        self.assertEqual(status, 302)
        self.assertIn("/preview.html?apihost=127.0.0.1:", headers.get("Location", ""))

        # Health endpoint
        status, _, body = self._http_get("/api/v1/health")
        self.assertEqual(status, 200)
        health = json.loads(body.decode("utf-8"))
        self.assertTrue(health["ok"])
        self.assertEqual(health["device"]["liveId"], "FD00112233445566")

        # XBOX_BOOT diagnostic command accepted
        boot_b64 = base64.b64encode(json.dumps({"event": "boot_test"}).encode("utf-8")).decode("ascii")
        code, res = self._post_cmd({"command": "XBOX_BOOT", "tParams": {"DATA": boot_b64}})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])

    def test_full_smartglass_and_sse_bridge_flow(self):
        self._wait_ready()

        # Verify FakeXbox has exactly the 4 official channels and NO SystemBroadcast
        sess = self._ctl("sessions")["sessions"]
        self.assertEqual(len(sess), 1)
        self.assertEqual(
            set(sess[0]["channels"].keys()),
            {"SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote"},
        )
        self.assertFalse(sess[0]["broadcast"])

        sse = SSEReader("127.0.0.1", self.http_port, client_id="e2e-client")
        try:
            # 1. OPEN -> receives SNAPSHOT over SSE
            code, res = self._post_cmd(encode_xbox_cmd("OPEN", {"tab": "remote"}, req="req-open"))
            self.assertEqual(code, 200)
            self.assertTrue(res["ok"])

            snap_ev = sse.wait_for(lambda m: "SNAPSHOT" in m)
            self.assertIsNotNone(snap_ev, "Expected SNAPSHOT frame over SSE")
            snap = snap_ev["SNAPSHOT"]
            self.assertEqual(snap["device"]["name"], "Living Room Xbox")
            self.assertEqual(snap["device"]["liveId"], "FD00112233445566")
            self.assertEqual(snap["device"]["connection"], "Connected")
            self.assertTrue(snap["device"]["acceptsAnonymous"])
            self.assertEqual(snap["room"]["roomId"], 1)

            # 2. BUTTON presses (A, View->Menu(4), Menu->View(8), LT analog trigger)
            for btn in ("A", "View", "Menu", "LT"):
                code, _ = self._post_cmd(encode_xbox_cmd("BUTTON", {"button": btn}))
                self.assertEqual(code, 200)

            applied = self._wait_event(lambda e: e["type"] == "applied" and e["buttons"] == "View")
            self.assertTrue(applied, "Expected logical Menu -> wire View(8) applied")
            triggers = self._wait_event(lambda e: e["type"] == "trigger" and e["lt"] == 1.0)
            self.assertTrue(triggers, "Expected LT analog trigger event on FakeXbox")
            all_evs = self._ctl("events")["events"]
            applied_btns = [e["buttons"] for e in all_evs if e["type"] == "applied"]
            self.assertIn("PadA", applied_btns)
            self.assertIn("Menu", applied_btns)  # logical View -> wire Menu (4)
            self.assertIn("View", applied_btns)  # logical Menu -> wire View (8)

            # 3. Fragmented ConsoleStatus push -> reassembled & pushed to SSE nowPlaying
            self.fake.fragment_every = 1
            cs_res = self._ctl(
                "console_status",
                active_titles=[
                    {
                        "title_id": 2043073184,
                        "has_focus": True,
                        "title_location": 0,
                        "aum": "Microsoft.HaloInfinite!App",
                    }
                ],
            )
            self.assertTrue(cs_res["ok"])
            cs_patch = sse.wait_for(
                lambda m: "PATCH" in m
                and "nowPlaying" in m["PATCH"]
                and m["PATCH"]["nowPlaying"].get("titleId") == 2043073184
            )
            self.assertIsNotNone(cs_patch, "Expected fragmented ConsoleStatus PATCH over SSE")
            self.assertTrue(cs_patch["PATCH"]["nowPlaying"]["isGame"])

            # 4. MediaState push -> SSE nowPlaying + MediaCommand Seek (100ns ticks)
            ms_res = self._ctl(
                "media_state",
                title_id=371594669,
                aum="4DF9E0F8.Netflix!App",
                media_type=2,
                playback_status=3,
                rate=1.0,
                position=600_000_000,
                media_end=36_000_000_000,
                metadata=[
                    {"name": "title", "value": "Stranger Things"},
                    {"name": "subtitle", "value": "Chapter One"},
                ],
            )
            self.assertTrue(ms_res["ok"])
            ms_patch = sse.wait_for(
                lambda m: "PATCH" in m
                and "nowPlaying" in m["PATCH"]
                and m["PATCH"]["nowPlaying"].get("title") == "Stranger Things"
            )
            self.assertIsNotNone(ms_patch, "Expected MediaState PATCH over SSE")
            self.assertEqual(ms_patch["PATCH"]["nowPlaying"]["playbackStatus"], "playing")
            self.assertAlmostEqual(ms_patch["PATCH"]["nowPlaying"]["positionSec"], 60.0, places=1)
            self.assertAlmostEqual(ms_patch["PATCH"]["nowPlaying"]["durationSec"], 3600.0, places=1)

            code, _ = self._post_cmd(encode_xbox_cmd("MEDIA", {"command": "Seek", "seek_s": 120.5}, req="req-seek"))
            self.assertEqual(code, 200)
            media_evs = self._wait_event(lambda e: e["type"] == "media" and e["command"] == "Seek")
            self.assertTrue(media_evs, "Expected MediaCommand Seek on FakeXbox")
            self.assertEqual(media_evs[0]["seek_position"], 1_205_000_000)
            self.assertTrue(media_evs[0]["on_media_channel"])

            # MediaControllerRemoved -> playbackStatus stopped
            self.assertTrue(self._ctl("media_removed")["ok"])
            rem_patch = sse.wait_for(
                lambda m: "PATCH" in m
                and "nowPlaying" in m["PATCH"]
                and m["PATCH"]["nowPlaying"].get("playbackStatus") == "stopped"
            )
            self.assertIsNotNone(rem_patch, "Expected MediaControllerRemoved PATCH over SSE")

            # 5. SystemText full keyboard flow
            tp_res = self._ctl("text_prompt", prompt="Search Xbox Store", max_length=128)
            self.assertTrue(tp_res["ok"])
            kbd_open = sse.wait_for(
                lambda m: "PATCH" in m
                and "keyboard" in m["PATCH"]
                and m["PATCH"]["keyboard"].get("active") is True
            )
            self.assertIsNotNone(kbd_open, "Expected keyboard active PATCH over SSE")
            self.assertEqual(kbd_open["PATCH"]["keyboard"]["prompt"], "Search Xbox Store")
            self.assertEqual(kbd_open["PATCH"]["keyboard"]["maxLength"], 128)

            code, _ = self._post_cmd(
                encode_xbox_cmd("TEXT", {"text": "Halo Infinite", "submit": True}, req="req-text")
            )
            self.assertEqual(code, 200)
            ti_evs = self._wait_event(lambda e: e["type"] == "text_input" and e["text"] == "Halo Infinite")
            self.assertTrue(ti_evs, "Expected SystemTextInput on FakeXbox")
            self.assertTrue(ti_evs[0]["on_text_channel"])
            td_evs = self._wait_event(lambda e: e["type"] == "text_done" and e["result"] == 1)
            self.assertTrue(td_evs, "Expected SystemTextDone Accept on FakeXbox")
            kbd_closed = sse.wait_for(
                lambda m: "PATCH" in m
                and "keyboard" in m["PATCH"]
                and m["PATCH"]["keyboard"].get("active") is False
            )
            self.assertIsNotNone(kbd_closed, "Expected keyboard inactive PATCH after submit")

            # 6. Simulated local room volume control
            self._post_cmd(encode_xbox_cmd("VOLUME", {"command": "set", "level": 62}))
            vol_patch = sse.wait_for(
                lambda m: "PATCH" in m and "room" in m["PATCH"] and m["PATCH"]["room"].get("volume") == 62
            )
            self.assertIsNotNone(vol_patch)
            self._post_cmd(encode_xbox_cmd("VOLUME", {"command": "mute"}))
            mute_patch = sse.wait_for(
                lambda m: "PATCH" in m and "room" in m["PATCH"] and m["PATCH"]["room"].get("muted") is True
            )
            self.assertIsNotNone(mute_patch)

            # 7. PowerOff (0x0039 local fallback when unsigned) -> FakeXbox asleep, confirmed via 0xDD00
            self._post_cmd(encode_xbox_cmd("POWER", {"command": "off"}, req="req-off"))
            po_evs = self._wait_event(lambda e: e["type"] == "power_off")
            self.assertTrue(po_evs, "Expected PowerOff received by FakeXbox")
            self.assertEqual(po_evs[0]["live_id"], "FD00112233445566")
            self.assertTrue(self._ctl("sessions")["asleep"])
            asleep_patch = sse.wait_for(
                lambda m: "PATCH" in m
                and "device" in m["PATCH"]
                and m["PATCH"]["device"].get("powerState") == "Asleep",
                timeout=5.0,
            )
            self.assertIsNotNone(asleep_patch, "Expected LAN-confirmed Asleep PATCH over SSE")

            # PowerOn (0xDD02) -> FakeXbox awake, confirmed via 0xDD00 & SmartGlass reconnects
            self._post_cmd(encode_xbox_cmd("POWER", {"command": "on"}, req="req-on"))
            wake_evs = self._wait_event(lambda e: e["type"] == "power_on")
            self.assertTrue(wake_evs, "Expected 0xDD02 PowerOn wake received by FakeXbox")
            self.assertTrue(wake_evs[0]["woke"])
            self.assertFalse(self._ctl("sessions")["asleep"])
            awake_patch = sse.wait_for(
                lambda m: "PATCH" in m
                and "device" in m["PATCH"]
                and m["PATCH"]["device"].get("powerState") == "On",
                timeout=5.0,
            )
            self.assertIsNotNone(awake_patch, "Expected LAN-confirmed On PATCH over SSE after wake")
            self._wait_ready()

            # 8. Continuous LAN 0xDD00 presence monitor detects external wake after sleep
            self.assertTrue(self._ctl("sleep")["asleep"])
            self.bridge._mark_asleep()
            self.assertEqual(self.bridge.device["powerState"], "Asleep")
            self.assertFalse(self._ctl("wake")["asleep"])
            mon_awake = sse.wait_for(
                lambda m: "PATCH" in m
                and "device" in m["PATCH"]
                and m["PATCH"]["device"].get("powerState") == "On",
                timeout=5.0,
            )
            self.assertIsNotNone(mon_awake, "Expected presence monitor to detect external console wake")
            self._wait_ready()

            # 9. RECONNECT and DISCOVER commands over HTTP -> RESULT over SSE
            self._post_cmd(encode_xbox_cmd("RECONNECT", {}, req="req-reconn"))
            reconn_res = sse.wait_for(
                lambda m: "RESULT" in m and m["RESULT"].get("req") == "req-reconn"
            )
            self.assertIsNotNone(reconn_res)
            self.assertTrue(reconn_res["RESULT"]["ok"])
            self._wait_ready()

            self._post_cmd(encode_xbox_cmd("DISCOVER", {}, req="req-disc"))
            disc_res = sse.wait_for(
                lambda m: "RESULT" in m and m["RESULT"].get("req") == "req-disc",
                timeout=5.0,
            )
            self.assertIsNotNone(disc_res)
            self.assertTrue(disc_res["RESULT"]["ok"])
            self.assertIn("Living Room Xbox", disc_res["RESULT"]["message"])
        finally:
            sse.close()


if __name__ == "__main__":
    unittest.main()
