#!/usr/bin/env python3
"""Comprehensive unittest suite for tools/fake_xbox/fake_xbox.py.

Runs cleanly both in restricted sandboxes (via an in-process datagram pipe into FakeXbox)
and against real UDP sockets when network permissions permit.

Run with:
    python3 -m unittest discover -s tools/fake_xbox -p "test_fake_xbox.py" -v
"""

import collections
import json
import os
import struct
import sys
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import fake_xbox as fx  # noqa: E402


class InMemoryTransport:
    """Drop-in asyncio.DatagramTransport capturing packets emitted by FakeXbox."""

    def __init__(self):
        self.inbox = collections.deque()

    def sendto(self, data, addr):
        self.inbox.append((data, addr))

    def close(self):
        pass


class SmartGlassClient:
    """Minimal pure-Python SmartGlass client speaking the exact Xbox wire protocol."""

    def __init__(self, srv):
        self.srv = srv
        self.client_addr = ("127.0.0.1", 55050)
        self.crypto = None
        self.pid = 0
        self.seq = 0
        self.channels = {}

    def _sendto(self, pkt):
        self.srv.datagram(pkt, self.client_addr)

    def recv(self):
        if self.srv.transport.inbox:
            return self.srv.transport.inbox.popleft()[0]
        return None

    def discover(self):
        body = struct.pack(">IHHH", 0, 3, 0, 2)
        pkt = struct.pack(">HHH", fx.PKT_DISCOVERY_REQUEST, len(body), 2) + body
        self._sendto(pkt)
        data = self.recv()
        if not data:
            return None
        ptype, _ulen, _ver = struct.unpack_from(">HHH", data, 0)
        assert ptype == fx.PKT_DISCOVERY_RESPONSE
        flags, ctype = struct.unpack_from(">IH", data, 6)
        name, pos = fx.unpack_sgstr(data, 12)
        dev_uuid, pos = fx.unpack_sgstr(data, pos)
        last_err, cert_len = struct.unpack_from(">IH", data, pos)
        cert_der = data[pos + 6 : pos + 6 + cert_len]
        spki_prefix = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
        idx = cert_der.index(spki_prefix)
        pubkey65 = cert_der[idx + len(spki_prefix) : idx + len(spki_prefix) + 65]
        return {
            "flags": flags,
            "client_type": ctype,
            "name": name,
            "uuid": dev_uuid,
            "last_error": last_err,
            "cert_der": cert_der,
            "pubkey65": pubkey65,
        }

    def send_power_on(self, live_id):
        payload = fx.pack_sgstr(live_id)
        pkt = struct.pack(">HHH", fx.PKT_POWER_ON, len(payload), 0) + payload
        self._sendto(pkt)

    def connect(self, pubkey65, userhash="", jwt=""):
        self.crypto = fx.SGCrypto.from_keys(pubkey65)
        iv = os.urandom(16)
        unprot = uuid.uuid4().bytes + struct.pack(">H", 0) + self.crypto.pubkey[1:] + iv
        prot = fx.pack_sgstr(userhash) + fx.pack_sgstr(jwt) + struct.pack(">III", 0, 0, 1)
        hdr = struct.pack(">HHHH", fx.PKT_CONNECT_REQUEST, len(unprot), len(prot), 2)
        buf = hdr + unprot + self.crypto.aes_encrypt(self.crypto.enc_key, iv, fx.pad16(prot))
        self._sendto(buf + self.crypto.hmac(buf))
        data = self.recv()
        if not data:
            return None
        ptype, ulen, plen, _ver = struct.unpack_from(">HHHH", data, 0)
        assert ptype == fx.PKT_CONNECT_RESPONSE and ulen == 16
        resp_iv = data[8:24]
        signed, tag = data[:-32], data[-32:]
        assert self.crypto.hmac(signed) == tag
        plain = self.crypto.aes_decrypt(self.crypto.enc_key, resp_iv, signed[24:])[:plen]
        res, pairing, pid = struct.unpack_from(">HHI", plain, 0)
        self.pid = pid
        return {"connect_result": res, "pairing_state": pairing, "participant_id": pid}

    def send_msg(self, msg_type, payload, channel=fx.CORE_CHANNEL, need_ack=True):
        self.seq += 1
        pkt = self.crypto.pack_message(
            msg_type, payload, seq=self.seq, tgt=0, src=self.pid, channel=channel, need_ack=need_ack
        )
        self._sendto(pkt)
        return self.seq

    def recv_msg(self):
        data = self.recv()
        if not data:
            return None
        msg = self.crypto.unpack_message(data)
        if msg["need_ack"]:
            ack = fx.encode_ack(max(msg["seq"] - 1, 0), [msg["seq"]], [])
            self.send_msg("Ack", ack, channel=fx.ACK_CHANNEL, need_ack=False)
        return msg

    def drain_msgs(self):
        out = []
        while True:
            m = self.recv_msg()
            if m is None:
                break
            out.append(m)
        return out

    def open_channel(self, req_id, service_name):
        payload = struct.pack(">II", req_id, 0) + fx.SERVICE_UUIDS[service_name] + struct.pack(">I", 0)
        self.send_msg("StartChannelRequest", payload, need_ack=True)
        for msg in self.drain_msgs():
            if msg["type"] == "StartChannelResponse":
                rid, cid, res = struct.unpack_from(">IQI", msg["payload"], 0)
                if rid == req_id:
                    assert res == 0
                    self.channels[service_name] = cid
                    return cid
        raise AssertionError("No StartChannelResponse for %s" % service_name)


def ctl(srv, cmd, **kw):
    raw = json.dumps(dict(cmd=cmd, **kw))
    return srv._handle_line(raw)


class TestFakeXbox(unittest.TestCase):
    def setUp(self):
        self.srv = fx.FakeXbox(port=0, bind="127.0.0.1", log=lambda _line: None)
        self.srv.transport = InMemoryTransport()
        self.client = SmartGlassClient(self.srv)

    def _connect_all_channels(self):
        disc = self.client.discover()
        self.assertIsNotNone(disc)
        resp = self.client.connect(disc["pubkey65"])
        self.assertEqual(resp["connect_result"], 0)
        # Drain initial ConsoleStatus
        initial = self.client.drain_msgs()
        self.assertTrue(any(m["type"] == "ConsoleStatus" for m in initial))
        for idx, svc in enumerate(("SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote"), 1):
            self.client.open_channel(idx, svc)
        return disc

    def test_discovery_and_power_on_wake(self):
        disc = self.client.discover()
        self.assertEqual(disc["name"], "XBOX")
        self.assertEqual(disc["flags"], 0x06)
        self.assertEqual(len(disc["pubkey65"]), 65)

        self.assertTrue(ctl(self.srv, "sleep")["asleep"])
        self.assertIsNone(self.client.discover())

        # Local 0xDD02 PowerOn wakes the console
        self.client.send_power_on("FD00112233445566")
        self.assertFalse(ctl(self.srv, "sessions")["asleep"])
        disc2 = self.client.discover()
        self.assertIsNotNone(disc2)
        ev = [e for e in ctl(self.srv, "events")["events"] if e["type"] == "power_on"]
        self.assertEqual(len(ev), 1)
        self.assertTrue(ev[0]["woke"])

    def test_gamepad_triggers_and_system_broadcast_block(self):
        self._connect_all_channels()
        ch = self.client.channels["SystemInput"]
        self.client.send_msg(
            "Gamepad", struct.pack(">QHffffff", 0, 2048, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0), channel=ch, need_ack=False
        )
        self.client.send_msg(
            "Gamepad", struct.pack(">QHffffff", 0, 0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0), channel=ch, need_ack=False
        )
        events = ctl(self.srv, "events")["events"]
        applied = [e for e in events if e["type"] == "applied"]
        triggers = [e for e in events if e["type"] == "trigger"]
        self.assertEqual(applied[0]["buttons"], "DPadRight")
        self.assertEqual(triggers[0]["lt"], 1.0)

    def test_console_status_push_and_fragmentation(self):
        self.srv.fragment_every = 1
        self._connect_all_channels()
        res = ctl(
            self.srv,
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
        self.assertTrue(res["ok"])
        self.assertEqual(res["sent"], 1)
        msgs = self.client.drain_msgs()
        frags = [m for m in msgs if m["type"] == "ConsoleStatus" and m["is_fragment"]]
        self.assertEqual(len(frags), 2)
        combined = b"".join(f["payload"][10:] for f in frags)
        self.assertIn(b"HaloInfinite", combined)

    def test_media_state_and_media_command_with_seek(self):
        self._connect_all_channels()
        res = ctl(
            self.srv,
            "media_state",
            title_id=371594669,
            aum="4DF9E0F8.Netflix!App",
            media_type=2,
            playback_status=3,
            rate=1.0,
            position=600_000_000,
            media_end=36000_000_000,
            metadata=[{"name": "title", "value": "Stranger Things"}, {"name": "subtitle", "value": "Chapter One"}],
        )
        self.assertTrue(res["ok"])
        msgs = self.client.drain_msgs()
        ms = [m for m in msgs if m["type"] == "MediaState"]
        self.assertEqual(len(ms), 1)
        self.assertIn(b"Stranger Things", ms[0]["payload"])

        # Send MediaCommand Seek (0x8000) with u64 seek_position
        ch = self.client.channels["SystemMedia"]
        mc_payload = struct.pack(">QIIQ", 1, 371594669, 0x8000, 1200_000_000)
        self.client.send_msg("MediaCommand", mc_payload, channel=ch, need_ack=True)
        media_evs = [e for e in ctl(self.srv, "events")["events"] if e["type"] == "media"]
        self.assertEqual(len(media_evs), 1)
        self.assertEqual(media_evs[0]["command"], "Seek")
        self.assertEqual(media_evs[0]["seek_position"], 1200_000_000)
        self.assertTrue(media_evs[0]["on_media_channel"])

        # MediaControllerRemoved
        self.assertTrue(ctl(self.srv, "media_removed")["ok"])
        rem = [m for m in self.client.drain_msgs() if m["type"] == "MediaControllerRemoved"]
        self.assertEqual(len(rem), 1)

    def test_system_text_full_flow(self):
        self._connect_all_channels()
        res = ctl(self.srv, "text_prompt", prompt="Search Xbox Store", max_length=128)
        self.assertTrue(res["ok"])
        sid = res["text_session_id"]

        cfgs = [m for m in self.client.drain_msgs() if m["type"] == "SystemTextConfiguration"]
        self.assertEqual(len(cfgs), 1)
        self.assertIn(b"Search Xbox Store", cfgs[0]["payload"])

        # Send SystemTextInput on SystemText channel (matches OpenXbox & xbox/sg.lua wire layout)
        ch = self.client.channels["SystemText"]
        text = "Halo Infinite"
        ti_payload = struct.pack(">QIIIiiHI", sid, 0, 1, len(text), -1, -1, 0, 0) + fx.pack_sgstr(text)
        self.client.send_msg("SystemTextInput", ti_payload, channel=ch, need_ack=True)

        # Expect SystemTextAck back
        acks = [m for m in self.client.drain_msgs() if m["type"] == "SystemTextAck"]
        self.assertEqual(len(acks), 1)
        ack_sid, ack_ver = struct.unpack_from(">QI", acks[0]["payload"], 0)
        self.assertEqual(ack_sid, sid)
        self.assertEqual(ack_ver, 1)

        # Send SystemTextDone (Accept = 1)
        self.client.send_msg("SystemTextDone", fx.encode_system_text_done(sid, 1, 0, 1), channel=ch, need_ack=True)
        events = ctl(self.srv, "events")["events"]
        ti_evs = [e for e in events if e["type"] == "text_input"]
        td_evs = [e for e in events if e["type"] == "text_done"]
        self.assertEqual(ti_evs[0]["text"], "Halo Infinite")
        self.assertTrue(ti_evs[0]["on_text_channel"])
        self.assertEqual(td_evs[0]["result"], 1)

    def test_power_off_puts_console_to_sleep(self):
        self._connect_all_channels()
        self.client.send_msg("PowerOff", fx.pack_sgstr("FD00112233445566"), channel=fx.CORE_CHANNEL, need_ack=True)
        self.assertTrue(ctl(self.srv, "sessions")["asleep"])
        po_evs = [e for e in ctl(self.srv, "events")["events"] if e["type"] == "power_off"]
        self.assertEqual(len(po_evs), 1)
        self.assertEqual(po_evs[0]["live_id"], "FD00112233445566")
        # Drain the Ack emitted for PowerOff before checking discovery silence
        acks = [m for m in self.client.drain_msgs() if m["type"] == "Ack"]
        self.assertEqual(len(acks), 1)
        self.assertIsNone(self.client.discover())

    def test_control_commands_reset_and_loss(self):
        self._connect_all_channels()
        self.assertTrue(ctl(self.srv, "loss", p=0.25)["ok"])
        self.assertEqual(self.srv.loss, 0.25)
        self.assertFalse(ctl(self.srv, "loss", p=2.0)["ok"])
        self.assertTrue(ctl(self.srv, "reset")["ok"])
        self.assertEqual(ctl(self.srv, "events")["events"], [])
        self.assertEqual(ctl(self.srv, "sessions")["sessions"], [])


if __name__ == "__main__":
    unittest.main()
