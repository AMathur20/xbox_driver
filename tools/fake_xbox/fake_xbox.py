#!/usr/bin/env python3
# Based on corytron/c4-xbox-driver (https://github.com/corytron/c4-xbox-driver)
# Copyright 2026 Cory Fair — Licensed under the Apache License, Version 2.0.
# Modified 2026 by amathur20: replaced external xbox-smartglass-core dependency with clean-room
# SGCrypto/codecs and added PowerOn/PowerOff, Media*, SystemText*, and active-title simulation.
"""Self-contained Fake Xbox Series X UDP SmartGlass simulator (Python stdlib + cryptography).

Models the Xbox Series X SmartGlass wire protocol on UDP 5050 without external OpenXbox
dependencies, supporting:
  - DiscoveryRequest (0xDD00) -> DiscoveryResponse (0xDD01) with X.509 P-256 cert
  - PowerOn (0xDD02) local wake-on-LAN datagram
  - ConnectRequest (0xCC00) / ConnectResponse (0xCC01) with ECDH P-256 + SHA-512 KDF
  - Encrypted Messages (0xD00D) with AES-128-CBC + HMAC-SHA-256:
    * Ack, LocalJoin, StartChannelRequest/Response, Disconnect
    * ConsoleStatus (0x001E) with optional fragmentation and live active-title switching
    * PowerOff (0x0039) local console sleep
    * Gamepad (0x0F0A) with SystemInput/SystemBroadcast and warmup modeling
    * MediaCommand (0x0F01), MediaState (0x0F03), MediaControllerRemoved (0x0F00)
    * SystemTextConfiguration (0x0F2B), SystemTextInput (0x0F2C),
      SystemTextAck (0x0F34), SystemTextDone (0x0F35)
  - JSON-lines TCP + UDP control port for automated integration tests.
"""

import argparse
import asyncio
import datetime
import hashlib
import hmac as hmac_mod
import json
import os
import random
import struct
import sys
import threading
import time
import uuid

from cryptography import x509
from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from cryptography.x509.oid import NameOID

# ---- Protocol Constants ------------------------------------------------------------------------

PKT_CONNECT_REQUEST = 0xCC00
PKT_CONNECT_RESPONSE = 0xCC01
PKT_DISCOVERY_REQUEST = 0xDD00
PKT_DISCOVERY_RESPONSE = 0xDD01
PKT_POWER_ON = 0xDD02
PKT_MESSAGE = 0xD00D

ACK_CHANNEL = 0x1000000000000000
CORE_CHANNEL = 0
FIRST_CHANNEL = 148
HEARTBEAT = 3.0
RESEND_EVERY = 1.0
RESEND_MAX = 5
STATUS_EVERY = 30.0

SALT_PRE = bytes.fromhex("D637F1AAE2F0418C")
SALT_POST = bytes.fromhex("A8F81A574E228AB7")
ZERO16 = b"\x00" * 16

MSG_TYPES = {
    "Ack": 0x0001,
    "LocalJoin": 0x0003,
    "ConsoleStatus": 0x001E,
    "TitleLaunch": 0x0023,
    "StartChannelRequest": 0x0026,
    "StartChannelResponse": 0x0027,
    "Disconnect": 0x002A,
    "PowerOff": 0x0039,
    "MediaControllerRemoved": 0x0F00,
    "MediaCommand": 0x0F01,
    "MediaCommandResult": 0x0F02,
    "MediaState": 0x0F03,
    "Gamepad": 0x0F0A,
    "SystemTextConfiguration": 0x0F2B,
    "SystemTextInput": 0x0F2C,
    "SystemTextAck": 0x0F34,
    "SystemTextDone": 0x0F35,
}
MSG_NAMES = {v: k for k, v in MSG_TYPES.items()}

SERVICES = {
    bytes.fromhex("fa20b8ca66fb46e0adb60b978a59d35f"): "SystemInput",
    bytes.fromhex("d451e3b360bb4c71b3dbf994b1aca3a7"): "SystemInputTVRemote",
    bytes.fromhex("48a9ca24eb6d4e128c43d57469edd3cd"): "SystemMedia",
    bytes.fromhex("7af3e6a2488b40cba93179c04b7da3a0"): "SystemText",
    bytes.fromhex("b3a7c82a7a144b5ba42c24006a5f6f76"): "SystemBroadcast",
}
SERVICE_UUIDS = {v: k for k, v in SERVICES.items()}

BUTTON_NAMES = {
    0: "Clear",
    1: "Enroll",
    2: "Nexu",
    4: "Menu",
    8: "View",
    16: "PadA",
    32: "PadB",
    64: "PadX",
    128: "PadY",
    256: "DPadUp",
    512: "DPadDown",
    1024: "DPadLeft",
    2048: "DPadRight",
    4096: "LeftShoulder",
    8192: "RightShoulder",
    16384: "LeftThumbstick",
    32768: "RightThumbstick",
}

MEDIA_CMD_NAMES = {
    0x2: "Play",
    0x4: "Pause",
    0x8: "PlayPauseToggle",
    0x10: "Stop",
    0x20: "Record",
    0x40: "NextTrack",
    0x80: "PreviousTrack",
    0x100: "FastForward",
    0x200: "Rewind",
    0x400: "ChannelUp",
    0x800: "ChannelDown",
    0x1000: "Back",
    0x2000: "View",
    0x4000: "Menu",
    0x8000: "Seek",
}


def button_name(code):
    return BUTTON_NAMES.get(code, "0x%X" % code)


# ---- Wire Packing Helpers ----------------------------------------------------------------------

def pack_sgstr(text):
    raw = (text or "").encode("utf-8")
    return struct.pack(">H", len(raw)) + raw + b"\x00"


def unpack_sgstr(data, pos):
    if pos + 2 > len(data):
        raise ValueError("truncated sgstr length")
    n = struct.unpack_from(">H", data, pos)[0]
    pos += 2
    if pos + n + 1 > len(data):
        raise ValueError("truncated sgstr body")
    val = data[pos : pos + n].decode("utf-8", errors="replace")
    return val, pos + n + 1


def pad16(data):
    rem = (16 - (len(data) % 16)) % 16
    if rem == 0:
        return data
    return data + bytes([rem]) * rem


class SGCrypto:
    """SmartGlass ECDH P-256 + SHA-512 KDF + AES-128-CBC + HMAC-SHA-256."""

    def __init__(self, expanded_secret, pubkey_uncompressed=None):
        if len(expanded_secret) != 64:
            raise ValueError("expanded secret must be 64 bytes")
        self.expanded = expanded_secret
        self.enc_key = expanded_secret[0:16]
        self.iv_key = expanded_secret[16:32]
        self.hash_key = expanded_secret[32:64]
        self.pubkey = pubkey_uncompressed  # 65-byte 0x04 || X || Y

    @classmethod
    def from_keys(cls, peer_pubkey65, privkey=None):
        if len(peer_pubkey65) != 65 or peer_pubkey65[0] != 4:
            raise ValueError("peer_pubkey65 must be 65-byte uncompressed P-256 point")
        peer_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), peer_pubkey65)
        if privkey is None:
            privkey = ec.generate_private_key(ec.SECP256R1(), default_backend())
        shared = privkey.exchange(ec.ECDH(), peer_pub)
        expanded = hashlib.sha512(SALT_PRE + shared + SALT_POST).digest()
        own_pub = privkey.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
        return cls(expanded, own_pub)

    def aes_encrypt(self, key, iv, data):
        enc = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend()).encryptor()
        return enc.update(data) + enc.finalize()

    def aes_decrypt(self, key, iv, data):
        dec = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend()).decryptor()
        return dec.update(data) + dec.finalize()

    def hmac(self, data):
        return hmac_mod.new(self.hash_key, data, hashlib.sha256).digest()

    def message_iv(self, header16):
        return self.aes_encrypt(self.iv_key, ZERO16, header16)

    def pack_message(self, msg_type, payload, seq, tgt=0, src=0, channel=0, need_ack=False, is_fragment=False):
        tid = MSG_TYPES[msg_type] if isinstance(msg_type, str) else int(msg_type)
        flags = (2 << 14) | ((1 if need_ack else 0) << 13) | ((1 if is_fragment else 0) << 12) | (tid & 0x0FFF)
        header = struct.pack(">HHIIIHQ", PKT_MESSAGE, len(payload), seq, tgt, src, flags, channel)
        if not payload:
            return header
        iv = self.message_iv(header[:16])
        ct = self.aes_encrypt(self.enc_key, iv, pad16(payload))
        buf = header + ct
        return buf + self.hmac(buf)

    def unpack_message(self, data):
        if len(data) < 26:
            raise ValueError("truncated message header")
        ptype, plen, seq, tgt, src, flags, channel = struct.unpack_from(">HHIIIHQ", data, 0)
        if ptype != PKT_MESSAGE:
            raise ValueError("not a message packet")
        version = (flags >> 14) & 0x3
        need_ack = bool((flags >> 13) & 1)
        is_fragment = bool((flags >> 12) & 1)
        tid = flags & 0x0FFF
        payload = b""
        authenticated = False
        if len(data) > 26:
            if len(data) < 26 + 16 + 32:
                raise ValueError("truncated encrypted message")
            signed, tag = data[:-32], data[-32:]
            if not hmac_mod.compare_digest(self.hmac(signed), tag):
                raise ValueError("bad hmac")
            authenticated = True
            cipher = signed[26:]
            if len(cipher) % 16 != 0 or plen > len(cipher):
                raise ValueError("bad ciphertext length")
            iv = self.message_iv(data[:16])
            payload = self.aes_decrypt(self.enc_key, iv, cipher)[:plen]
        return {
            "seq": seq,
            "tgt": tgt,
            "src": src,
            "version": version,
            "need_ack": need_ack,
            "is_fragment": is_fragment,
            "type_id": tid,
            "type": MSG_NAMES.get(tid, tid),
            "channel": channel,
            "payload": payload,
            "authenticated": authenticated,
        }


# ---- Payload Encoders / Decoders ---------------------------------------------------------------

def encode_ack(low_watermark=0, processed=None, rejected=None):
    processed = processed or []
    rejected = rejected or []
    parts = [struct.pack(">II", low_watermark, len(processed))]
    for x in processed:
        parts.append(struct.pack(">I", x))
    parts.append(struct.pack(">I", len(rejected)))
    for x in rejected:
        parts.append(struct.pack(">I", x))
    return b"".join(parts)


def decode_ack(payload):
    pos = 0
    low, n_proc = struct.unpack_from(">II", payload, pos)
    pos += 8
    proc = list(struct.unpack_from(">%dI" % n_proc, payload, pos)) if n_proc else []
    pos += 4 * n_proc
    n_rej = struct.unpack_from(">I", payload, pos)[0]
    pos += 4
    rej = list(struct.unpack_from(">%dI" % n_rej, payload, pos)) if n_rej else []
    return {"low_watermark": low, "processed_list": proc, "rejected_list": rej}


def encode_start_channel_response(req_id, target_channel_id, result=0):
    return struct.pack(">IQI", req_id, target_channel_id, result)


def decode_start_channel_request(payload):
    req_id, title_id = struct.unpack_from(">II", payload, 0)
    service = payload[8:24]
    activity_id = struct.unpack_from(">I", payload, 24)[0]
    return {"channel_request_id": req_id, "title_id": title_id, "service": service, "activity_id": activity_id}


def decode_gamepad(payload):
    ts, buttons, lt, rt, lx, ly, rx, ry = struct.unpack_from(">QHffffff", payload, 0)
    return {
        "timestamp": ts,
        "buttons": buttons,
        "left_trigger": lt,
        "right_trigger": rt,
        "left_thumbstick_x": lx,
        "left_thumbstick_y": ly,
        "right_thumbstick_x": rx,
        "right_thumbstick_y": ry,
    }


def decode_media_command(payload):
    req_id, title_id, cmd = struct.unpack_from(">QII", payload, 0)
    seek_pos = None
    if cmd == 0x8000 and len(payload) >= 24:
        seek_pos = struct.unpack_from(">Q", payload, 16)[0]
    return {"request_id": req_id, "title_id": title_id, "command": cmd, "seek_position": seek_pos}


def encode_console_status(major=10, minor=0, build=26100, locale="en-US", active_titles=None):
    active_titles = active_titles if active_titles is not None else [
        {
            "title_id": 714681658,
            "has_focus": True,
            "title_location": 0,
            "product_id": ZERO16,
            "sandbox_id": ZERO16,
            "aum": "Xbox.Dashboard_8wekyb3d8bbwe!Xbox.Dashboard.Application",
        }
    ]
    parts = [struct.pack(">IIII", 0, major, minor, build), pack_sgstr(locale), struct.pack(">H", len(active_titles))]
    for t in active_titles:
        disp = (0x8000 if t.get("has_focus", True) else 0) | (int(t.get("title_location", 0)) & 0x7FFF)
        pid = t.get("product_id", ZERO16)
        sid = t.get("sandbox_id", ZERO16)
        parts.append(struct.pack(">IH", int(t["title_id"]), disp) + pid + sid + pack_sgstr(t.get("aum", "")))
    return b"".join(parts)


def encode_media_state(
    title_id,
    aum="",
    asset_id="",
    media_type=2,
    sound_level=2,
    enabled_commands=0xFFFF,
    playback_status=3,
    rate=1.0,
    position=0,
    media_start=0,
    media_end=0,
    min_seek=0,
    max_seek=0,
    metadata=None,
):
    metadata = metadata or []
    # Exact SmartGlass 0x0F03 MediaState wire layout (matches OpenXbox & xbox/sg.lua):
    # u32 title_id, sgstr aum, sgstr asset_id, u16 media_type, u16 sound_level,
    # u32 enabled_commands, u16 playback_status, f32 rate,
    # u64 position, u64 media_start, u64 media_end, u64 min_seek, u64 max_seek,
    # u16 metadata_count, [sgstr name, sgstr value]...
    body = [
        struct.pack(">I", title_id),
        pack_sgstr(aum),
        pack_sgstr(asset_id),
        struct.pack(
            ">HHIHfQQQQQH",
            media_type,
            sound_level,
            enabled_commands,
            playback_status,
            float(rate),
            int(position),
            int(media_start),
            int(media_end),
            int(min_seek),
            int(max_seek),
            len(metadata),
        ),
    ]
    for item in metadata:
        if isinstance(item, dict):
            k, v = item.get("name", ""), item.get("value", "")
        else:
            k, v = item[0], item[1]
        body.append(pack_sgstr(str(k)))
        body.append(pack_sgstr(str(v)))
    return b"".join(body)


def encode_system_text_config(
    text_session_id,
    text_buffer_version=0,
    text_options=0,
    input_scope=0,
    max_text_length=256,
    locale="en-US",
    prompt="",
):
    return (
        struct.pack(">QIIII", int(text_session_id), text_buffer_version, text_options, input_scope, max_text_length)
        + pack_sgstr(locale)
        + pack_sgstr(prompt)
    )


def decode_system_text_input(payload):
    pos = 0
    sid, base_ver, sub_ver, total_len, sel_start, sel_len, flags, chunk_start = struct.unpack_from(
        ">QIIIiiHI", payload, pos
    )
    pos += 34
    chunk, pos = unpack_sgstr(payload, pos)
    return {
        "text_session_id": sid,
        "base_version": base_ver,
        "submitted_version": sub_ver,
        "total_text_byte_len": total_len,
        "selection_start": sel_start,
        "selection_length": sel_len,
        "flags": flags,
        "text_chunk_byte_start": chunk_start,
        "text_chunk": chunk,
    }


def encode_system_text_ack(text_session_id, text_version_ack):
    return struct.pack(">QI", int(text_session_id), int(text_version_ack))


def decode_system_text_done(payload):
    sid, ver, flags, result = struct.unpack_from(">QIII", payload, 0)
    return {"text_session_id": sid, "text_version": ver, "flags": flags, "result": result}


def encode_system_text_done(text_session_id, text_version, flags, result):
    return struct.pack(">QIII", int(text_session_id), int(text_version), int(flags), int(result))


def encode_fragment(seq_begin, seq_end, data):
    return struct.pack(">IIH", seq_begin, seq_end, len(data)) + data


# ---- Session & FakeXbox Server -----------------------------------------------------------------

class Session:
    def __init__(self, n, pid, crypto, addr, now):
        self.n = n
        self.pid = pid
        self.crypto = crypto
        self.addr = addr
        self.opened = now
        self.last_heard = now
        self.seq = 0
        self.seen = set()
        self.channels = {}
        self.next_channel = FIRST_CHANNEL
        self.pending = {}
        self.next_heartbeat = now + HEARTBEAT
        self.next_status = now + STATUS_EVERY
        self.buttons = 0
        self.held = []
        self.broadcast = False
        self.closing_at = None
        self.closed = False
        self.close_reason = None
        self.channel_t = now
        self.text_session_id = 0
        self.text_version = 0

    def summary(self, now):
        return {
            "session": self.n,
            "pid": self.pid,
            "state": "closed" if self.closed else "open",
            "reason": self.close_reason,
            "addr": "%s:%d" % self.addr,
            "age": round(now - self.opened, 3),
            "idle": round(now - self.last_heard, 3),
            "channels": dict(self.channels),
            "broadcast": self.broadcast,
            "held": len(self.held),
            "pending": len(self.pending),
        }


class FakeXbox:
    def __init__(
        self,
        port=5050,
        bind="127.0.0.1",
        loss=0.0,
        seed=0,
        linger=10.0,
        control=None,
        fragment_every=0,
        liveid="FD00112233445566",
        name="XBOX",
        log=None,
        broadcast_disconnect_delay=0.0,
        status_every=STATUS_EVERY,
        input_warmup=0.0,
        discovery_flags=0x06,
    ):
        self.bind, self.req_port, self.req_control = bind, port, control
        self.loss, self.seed, self.linger = loss, seed, linger
        self.fragment_every, self.liveid, self.name = fragment_every, liveid, name
        self.broadcast_disconnect_delay = broadcast_disconnect_delay
        self.input_warmup = input_warmup
        self.status_every = status_every
        self.discovery_flags = discovery_flags
        self.log_fn = log
        self.port = self.control_port = None
        self.rng = random.Random(seed)
        secret = int.from_bytes(hashlib.sha256(b"fake-xbox-%d" % seed).digest(), "big")
        self.key = ec.derive_private_key(secret % (2**255) + 1, ec.SECP256R1(), default_backend())
        self.cert_der = self._make_cert_der()
        self.pubkey65 = self.key.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
        self.uuid = uuid.UUID(bytes=hashlib.sha256(b"fake-xbox-uuid-%d" % seed).digest()[:16])
        self._thread = self._loop = self._stop = None
        self._ready = threading.Event()
        self._init_state()

    def _init_state(self):
        self.asleep = False
        self.sessions = []
        self.events = []
        self.queued = []
        self.status_count = 0
        self.next_pid = 1
        self.t0 = time.monotonic()
        self.active_titles = [
            {
                "title_id": 714681658,
                "has_focus": True,
                "title_location": 0,
                "product_id": ZERO16,
                "sandbox_id": ZERO16,
                "aum": "Xbox.Dashboard_8wekyb3d8bbwe!Xbox.Dashboard.Application",
            }
        ]
        self.os_version = (10, 0, 26100)
        self.locale = "en-US"
        self.next_text_session = 100

    def now(self):
        return time.monotonic() - self.t0

    def log(self, text):
        line = "%9.3f %s" % (self.now(), text)
        if self.log_fn:
            self.log_fn(line)
        else:
            print(line, flush=True)

    def event(self, type_, **kw):
        ev = {"n": len(self.events), "t": round(self.now(), 3), "type": type_}
        ev.update(kw)
        self.events.append(ev)
        return ev

    def _make_cert_der(self):
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, self.liveid)])
        start = datetime.datetime(2020, 1, 1)
        cert = (
            x509.CertificateBuilder()
            .subject_name(name)
            .issuer_name(name)
            .public_key(self.key.public_key())
            .serial_number(1 + self.seed)
            .not_valid_before(start)
            .not_valid_after(start + datetime.timedelta(days=365 * 40))
            .sign(self.key, hashes.SHA256(), default_backend())
        )
        return cert.public_bytes(Encoding.DER)

    def _send(self, data, addr, what):
        if self.rng.random() < self.loss:
            self.log("drop out %s" % what)
            return
        self.transport.sendto(data, addr)

    def _blocked(self):
        return any(s.broadcast and not s.closed for s in self.sessions)

    def datagram(self, data, addr):
        if len(data) < 2:
            return
        ptype = struct.unpack_from(">H", data, 0)[0]
        if ptype == PKT_POWER_ON:
            self._on_power_on(data, addr)
            return
        if self.asleep:
            return
        if self.rng.random() < self.loss:
            self.log("drop in %d B from %s:%d" % (len(data), *addr))
            return
        try:
            if ptype == PKT_DISCOVERY_REQUEST:
                self._on_discovery(addr)
            elif ptype == PKT_CONNECT_REQUEST:
                self._on_connect(data, addr)
            elif ptype == PKT_MESSAGE:
                self._on_message(data, addr)
            else:
                self.log("ignored packet 0x%04X" % ptype)
        except Exception as e:
            self.log("bad 0x%04X from %s:%d: %s: %s" % (ptype, addr[0], addr[1], type(e).__name__, e))

    def _on_power_on(self, data, addr):
        # 0xDD02: header (6 bytes) + sgstr(live_id)
        if len(data) < 8:
            return
        try:
            lid, _ = unpack_sgstr(data, 6)
        except ValueError:
            return
        if lid.upper() == self.liveid.upper():
            was_asleep = self.asleep
            self.asleep = False
            self.event("power_on", live_id=lid, woke=was_asleep)
            self.log("PowerOn %s from %s:%d (woke=%s)" % (lid, addr[0], addr[1], was_asleep))

    def _on_discovery(self, addr):
        body = (
            struct.pack(">IH", self.discovery_flags, 1)  # XboxOne = 1
            + pack_sgstr(self.name)
            + pack_sgstr(str(self.uuid))
            + struct.pack(">IH", 0, len(self.cert_der))
            + self.cert_der
        )
        pkt = struct.pack(">HHH", PKT_DISCOVERY_RESPONSE, len(body), 2) + body
        self.log("discovery from %s:%d -> reply" % addr)
        self._send(pkt, addr, "DiscoveryResponse")

    def _on_connect(self, data, addr):
        if len(data) < 8 + 98 + 16 + 32:
            raise ValueError("truncated ConnectRequest")
        _ptype, ulen, plen, _ver = struct.unpack_from(">HHHH", data, 0)
        unprot = data[8 : 8 + ulen]
        if len(unprot) < 98:
            raise ValueError("bad unprotected length")
        key_type = struct.unpack_from(">H", unprot, 16)[0]
        if key_type != 0:
            self.log("connect ignored: unsupported key type %d" % key_type)
            return
        client_pub64 = unprot[18:82]
        iv = unprot[82:98]
        crypto = SGCrypto.from_keys(b"\x04" + client_pub64, privkey=self.key)
        signed, tag = data[:-32], data[-32:]
        if not hmac_mod.compare_digest(crypto.hmac(signed), tag):
            raise ValueError("bad ConnectRequest hmac")
        cipher = signed[8 + ulen :]
        plain = crypto.aes_decrypt(crypto.enc_key, iv, cipher)[:plen]
        userhash, pos = unpack_sgstr(plain, 0)
        jwt, pos = unpack_sgstr(plain, pos)
        req_num, grp_start, grp_end = struct.unpack_from(">III", plain, pos)
        if grp_end - grp_start > 1 and req_num != grp_start:
            self.log("connect fragment %d ignored" % req_num)
            return
        if self._blocked():
            self.queued.append((crypto, addr, userhash, jwt))
            return
        self._open_session(crypto, addr, userhash=userhash)

    def _open_session(self, crypto, addr, userhash=""):
        now = self.now()
        s = Session(len(self.sessions) + 1, self.next_pid, crypto, addr, now)
        self.next_pid += 1
        self.sessions.append(s)
        iv = bytes(self.rng.getrandbits(8) for _ in range(16))
        prot = struct.pack(">HHI", 0, 0, s.pid)  # Success, NotPaired, pid
        header = struct.pack(">HHHH", PKT_CONNECT_RESPONSE, 16, len(prot), 2)
        ct = crypto.aes_encrypt(crypto.enc_key, iv, pad16(prot))
        buf = header + iv + ct
        resp = buf + crypto.hmac(buf)
        self.event("open", session=s.n, pid=s.pid, addr="%s:%d" % addr, authenticated=bool(userhash))
        self.log("session %d open pid=%d for %s:%d" % (s.n, s.pid, addr[0], addr[1]))
        self._send(resp, addr, "ConnectResponse")
        if self._loop is not None:
            self._loop.call_later(0.02, self._send_status, s)
        else:
            self._send_status(s)

    def _find(self, pid):
        for s in self.sessions:
            if s.pid == pid and not s.closed:
                return s
        return None

    def _on_message(self, data, addr):
        if len(data) < 26:
            return
        _ptype, _plen, _seq, _tgt, src = struct.unpack_from(">HHIII", data, 0)
        s = self._find(src)
        if s is None:
            self.log("message from unknown pid %d dropped" % src)
            return
        msg = s.crypto.unpack_message(data)
        now = self.now()
        if msg["authenticated"]:
            s.last_heard = now
        s.addr = addr
        seq, mtype = msg["seq"], msg["type"]
        if msg["need_ack"]:
            self._ack(s, seq)
        if seq in s.seen:
            return
        s.seen.add(seq)
        payload = msg["payload"]
        if mtype == "Ack":
            ack = decode_ack(payload)
            for n in ack["processed_list"] + ack["rejected_list"]:
                s.pending.pop(n, None)
        elif mtype == "LocalJoin":
            self.event("local_join", session=s.n)
        elif mtype == "StartChannelRequest":
            self._start_channel(s, decode_start_channel_request(payload))
        elif mtype == "Gamepad":
            gp = decode_gamepad(payload)
            self._gamepad(s, msg["channel"], gp)
        elif mtype == "MediaCommand":
            mc = decode_media_command(payload)
            cmd_name = MEDIA_CMD_NAMES.get(mc["command"], str(mc["command"]))
            on_media = s.channels.get("SystemMedia") == msg["channel"]
            self.event(
                "media",
                session=s.n,
                command=cmd_name,
                title_id=mc["title_id"],
                request_id=mc["request_id"],
                seek_position=mc["seek_position"],
                on_media_channel=on_media,
            )
        elif mtype == "SystemTextInput":
            ti = decode_system_text_input(payload)
            on_text = s.channels.get("SystemText") == msg["channel"]
            s.text_version = ti["submitted_version"]
            self.event(
                "text_input",
                session=s.n,
                text_session_id=ti["text_session_id"],
                base_version=ti["base_version"],
                submitted_version=ti["submitted_version"],
                text=ti["text_chunk"],
                on_text_channel=on_text,
            )
            ack_payload = encode_system_text_ack(ti["text_session_id"], ti["submitted_version"])
            self._emit(s, "SystemTextAck", ack_payload, channel=msg["channel"], need_ack=True, track=True)
        elif mtype == "SystemTextDone":
            td = decode_system_text_done(payload)
            self.event(
                "text_done",
                session=s.n,
                text_session_id=td["text_session_id"],
                text_version=td["text_version"],
                result=td["result"],
            )
        elif mtype == "PowerOff":
            lid, _ = unpack_sgstr(payload, 0)
            self.event("power_off", session=s.n, live_id=lid)
            if lid.upper() == self.liveid.upper():
                self._enter_sleep("power_off")
        elif mtype == "TitleLaunch":
            loc = struct.unpack_from(">H", payload, 0)[0]
            uri, _ = unpack_sgstr(payload, 2)
            self.event("title_launch", session=s.n, location=loc, uri=uri)
        elif mtype == "Disconnect":
            reason = struct.unpack_from(">I", payload, 0)[0] if len(payload) >= 4 else 0
            self._disconnect(s, reason)

    def _ack(self, s, seq):
        payload = encode_ack(max(seq - 1, 0), [seq], [])
        self._emit(s, "Ack", payload, channel=ACK_CHANNEL, need_ack=False, track=False)

    def _emit(self, s, msg_type, payload, channel=CORE_CHANNEL, need_ack=False, track=False, is_fragment=False):
        s.seq += 1
        data = s.crypto.pack_message(
            msg_type,
            payload,
            seq=s.seq,
            tgt=s.pid,
            src=0,
            channel=channel,
            need_ack=need_ack,
            is_fragment=is_fragment,
        )
        if track:
            s.pending[s.seq] = [data, self.now(), 1]
        self._send(data, s.addr, "%s seq %d" % (msg_type, s.seq))
        return s.seq

    def _start_channel(self, s, req):
        svc = SERVICES.get(req["service"], req["service"].hex())
        cid = s.next_channel
        s.next_channel += 1
        s.channels[svc] = cid
        s.channel_t = self.now()
        if svc == "SystemBroadcast":
            s.broadcast = True
        resp = encode_start_channel_response(req["channel_request_id"], cid, 0)
        self._emit(s, "StartChannelResponse", resp, need_ack=True, track=True)

    def _gamepad(self, s, channel_id, gp):
        code = gp["buttons"]
        if s.channels.get("SystemInput") != channel_id:
            return
        before, s.buttons = s.buttons, code
        if gp["left_trigger"] > 0.5 or gp["right_trigger"] > 0.5:
            self.event("trigger", session=s.n, lt=gp["left_trigger"], rt=gp["right_trigger"])
        if before != 0 or code == 0:
            return
        since = self.now() - s.channel_t
        if since < self.input_warmup:
            self.event("dropped", session=s.n, buttons=button_name(code), code=code, since_channel=round(since, 3))
            return
        if s.broadcast:
            s.held.append((round(self.now(), 3), code))
        else:
            self._apply(s, code, None)

    def _apply(self, s, code, sent):
        kw = {"held": sent is not None}
        if sent is not None:
            kw["sent_t"] = sent
        self.event("applied", session=s.n, buttons=button_name(code), code=code, **kw)

    def _disconnect(self, s, _reason):
        if s.broadcast and self.broadcast_disconnect_delay > 0 and s.closing_at is None:
            s.closing_at = self.now() + self.broadcast_disconnect_delay
        else:
            self.close(s, "disconnect")

    def close(self, s, reason, apply_held=True):
        if s.closed:
            return
        s.closed, s.close_reason = True, reason
        held = len(s.held)
        for sent, code in s.held:
            if apply_held:
                self._apply(s, code, sent)
        s.held = []
        self.event("close", session=s.n, reason=reason, held=held if apply_held else 0, discarded=0 if apply_held else held)

    def _enter_sleep(self, reason="sleep"):
        if not self.asleep:
            for s in self.sessions:
                self.close(s, reason, apply_held=False)
            self.queued = []
            self.asleep = True

    def _send_status(self, s):
        if s.closed or self.asleep:
            return
        self.status_count += 1
        raw = encode_console_status(
            self.os_version[0], self.os_version[1], self.os_version[2], self.locale, self.active_titles
        )
        if self.fragment_every and self.status_count % self.fragment_every == 0:
            half = len(raw) // 2
            begin = s.seq + 1
            end = begin + 2
            for part in (raw[:half], raw[half:]):
                self._emit(s, "ConsoleStatus", encode_fragment(begin, end, part), need_ack=True, track=True, is_fragment=True)
        else:
            self._emit(s, "ConsoleStatus", raw, need_ack=True, track=True)

    def _push_media_state(self, params):
        raw = encode_media_state(
            title_id=int(params.get("title_id", 714681658)),
            aum=params.get("aum", ""),
            asset_id=params.get("asset_id", ""),
            media_type=int(params.get("media_type", 2)),
            sound_level=int(params.get("sound_level", 2)),
            enabled_commands=int(params.get("enabled_commands", 0xFFFF)),
            playback_status=int(params.get("playback_status", 3)),
            rate=float(params.get("rate", 1.0)),
            position=int(params.get("position", 0)),
            media_start=int(params.get("media_start", 0)),
            media_end=int(params.get("media_end", 0)),
            min_seek=int(params.get("min_seek", 0)),
            max_seek=int(params.get("max_seek", 0)),
            metadata=params.get("metadata", []),
        )
        sent = 0
        for s in self.sessions:
            if not s.closed:
                ch = s.channels.get("SystemMedia", CORE_CHANNEL)
                self._emit(s, "MediaState", raw, channel=ch, need_ack=True, track=True)
                sent += 1
        return sent

    def _push_media_removed(self):
        sent = 0
        for s in self.sessions:
            if not s.closed:
                ch = s.channels.get("SystemMedia", CORE_CHANNEL)
                self._emit(s, "MediaControllerRemoved", b"\x00\x00\x00\x00", channel=ch, need_ack=True, track=True)
                sent += 1
        return sent

    def _push_text_prompt(self, params):
        sid = int(params.get("text_session_id", self.next_text_session))
        self.next_text_session = sid + 1
        raw = encode_system_text_config(
            text_session_id=sid,
            text_buffer_version=int(params.get("version", 0)),
            text_options=int(params.get("text_options", 0)),
            input_scope=int(params.get("input_scope", 0)),
            max_text_length=int(params.get("max_length", 256)),
            locale=params.get("locale", self.locale),
            prompt=params.get("prompt", "Search"),
        )
        sent = 0
        for s in self.sessions:
            if not s.closed:
                s.text_session_id = sid
                s.text_version = int(params.get("version", 0))
                ch = s.channels.get("SystemText", CORE_CHANNEL)
                self._emit(s, "SystemTextConfiguration", raw, channel=ch, need_ack=True, track=True)
                sent += 1
        return sid, sent

    def tick(self):
        if self.asleep:
            return
        now = self.now()
        for s in self.sessions:
            if s.closed:
                continue
            if s.closing_at is not None and now >= s.closing_at:
                self.close(s, "disconnect")
                continue
            if now - s.last_heard >= self.linger:
                self.close(s, "linger")
                continue
            if now >= s.next_heartbeat:
                s.next_heartbeat = now + HEARTBEAT
                self._emit(s, "Ack", encode_ack(s.seq, [], []), need_ack=True, track=True)
            if self.status_every and now >= s.next_status:
                s.next_status = now + self.status_every
                self._send_status(s)
            for seq, p in list(s.pending.items()):
                if now - p[1] >= RESEND_EVERY:
                    if p[2] >= RESEND_MAX:
                        del s.pending[seq]
                        continue
                    p[1], p[2] = now, p[2] + 1
                    self._send(p[0], s.addr, "resend seq %d" % seq)
        while self.queued and not self._blocked():
            crypto, addr, userhash, _jwt = self.queued.pop(0)
            self._open_session(crypto, addr, userhash=userhash)

    def command(self, req):
        cmd = req.get("cmd")
        if cmd == "sleep":
            self._enter_sleep("sleep")
            return {"ok": True, "asleep": True}
        if cmd == "wake":
            self.asleep = False
            return {"ok": True, "asleep": False}
        if cmd == "events":
            since = int(req.get("since", 0))
            return {"ok": True, "events": self.events[since:], "next": len(self.events)}
        if cmd == "sessions":
            now = self.now()
            return {
                "ok": True,
                "asleep": self.asleep,
                "queued": len(self.queued),
                "sessions": [s.summary(now) for s in self.sessions],
            }
        if cmd == "reset":
            for s in self.sessions:
                if not s.closed:
                    s.closed = True
            self._init_state()
            return {"ok": True}
        if cmd == "loss":
            p = float(req.get("p", 0))
            if not 0 <= p <= 1:
                return {"ok": False, "error": "p must be 0..1"}
            self.loss = p
            return {"ok": True, "loss": p}
        if cmd == "console_status":
            if "active_titles" in req:
                self.active_titles = req["active_titles"]
            sent = 0
            for s in self.sessions:
                if not s.closed:
                    self._send_status(s)
                    sent += 1
            return {"ok": True, "sent": sent}
        if cmd == "media_state":
            sent = self._push_media_state(req)
            return {"ok": True, "sent": sent}
        if cmd == "media_removed":
            sent = self._push_media_removed()
            return {"ok": True, "sent": sent}
        if cmd == "text_prompt":
            sid, sent = self._push_text_prompt(req)
            return {"ok": True, "text_session_id": sid, "sent": sent}
        return {"ok": False, "error": "unknown cmd %r" % cmd}

    def _handle_line(self, line):
        try:
            req = json.loads(line)
            if not isinstance(req, dict):
                raise ValueError("not an object")
        except ValueError as e:
            return {"ok": False, "error": "bad json: %s" % e}
        return self.command(req)

    async def _main(self):
        self._loop = asyncio.get_running_loop()
        outer = self

        class Proto(asyncio.DatagramProtocol):
            def connection_made(self, transport):
                outer.transport = transport

            def datagram_received(self, data, addr):
                outer.datagram(data, addr)

        await self._loop.create_datagram_endpoint(Proto, local_addr=(self.bind, self.req_port))
        self.port = self.transport.get_extra_info("sockname")[1]
        servers = []
        ctl_udp_transport = None
        if self.req_control is not None:

            async def tcp(reader, writer):
                while True:
                    line = await reader.readline()
                    if not line:
                        break
                    if line.strip():
                        writer.write((json.dumps(outer._handle_line(line)) + "\n").encode())
                        await writer.drain()
                writer.close()

            class CtlUdp(asyncio.DatagramProtocol):
                def connection_made(self, transport):
                    self.transport = transport

                def datagram_received(self, data, addr):
                    self.transport.sendto((json.dumps(outer._handle_line(data)) + "\n").encode(), addr)

            srv = await asyncio.start_server(tcp, self.bind, self.req_control)
            self.control_port = srv.sockets[0].getsockname()[1]
            ctl_udp_transport, _ = await self._loop.create_datagram_endpoint(
                CtlUdp, local_addr=(self.bind, self.control_port)
            )
            servers.append(srv)

        self._ready.set()
        self._stop = asyncio.Event()
        while not self._stop.is_set():
            self.tick()
            try:
                await asyncio.wait_for(self._stop.wait(), 0.05)
            except asyncio.TimeoutError:
                pass
        for s in servers:
            s.close()
        if ctl_udp_transport is not None:
            ctl_udp_transport.close()
        self.transport.close()

    def run_forever(self):
        asyncio.run(self._main())

    def start(self):
        def run():
            try:
                asyncio.run(self._main())
            finally:
                self._ready.set()

        self._thread = threading.Thread(target=run, daemon=True)
        self._thread.start()
        self._ready.wait(10)
        return self

    def stop(self):
        if self._thread and self._loop:
            self._loop.call_soon_threadsafe(self._stop.set)
            self._thread.join(5)


def main():
    ap = argparse.ArgumentParser(description="Fake Xbox Series X SmartGlass console")
    ap.add_argument("--port", type=int, default=5050)
    ap.add_argument("--bind", default="127.0.0.1")
    ap.add_argument("--control", type=int, help="JSON-lines control port (TCP and UDP)")
    ap.add_argument("--loss", type=float, default=0.0)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--linger", type=float, default=10.0)
    ap.add_argument("--fragment-every", type=int, default=0)
    ap.add_argument("--liveid", default="FD00112233445566")
    ap.add_argument("--name", default="XBOX")
    ap.add_argument("--input-warmup", type=float, default=0.0)
    ap.add_argument("--broadcast-disconnect-delay", type=float, default=0.0)
    ap.add_argument("--status-every", type=float, default=STATUS_EVERY)
    a = ap.parse_args()
    srv = FakeXbox(
        port=a.port,
        bind=a.bind,
        loss=a.loss,
        seed=a.seed,
        linger=a.linger,
        control=a.control,
        fragment_every=a.fragment_every,
        liveid=a.liveid,
        name=a.name,
        broadcast_disconnect_delay=a.broadcast_disconnect_delay,
        status_every=a.status_every,
        input_warmup=a.input_warmup,
    )
    try:
        srv.run_forever()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
