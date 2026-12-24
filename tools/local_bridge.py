#!/usr/bin/env python3
"""Standalone Local Control4 WebView Bridge for Xbox Series X (LAN SmartGlass + Xbox Live).

Serves the real Control4 WebView UI (`src/xbox_driver/www/remote/`) locally on macOS/Linux/Windows
and connects LIVE to a real Xbox Series X on LAN (UDP 5050 SmartGlass) plus real Microsoft / Xbox
Live cloud services (Device Code OAuth, XCCS v4, DisplayCatalog artwork, Profile, PeopleHub,
UserPresence, Achievements) without needing a Control4 Director.

Dependencies: Python 3.9+ standard library + `cryptography`.

Usage:
    python3 tools/local_bridge.py
    python3 tools/local_bridge.py --ip 192.168.1.50 --port 8765
    python3 tools/local_bridge.py --client-id <AZURE_UUID> --state-file ~/.xbox_c4_bridge.json
"""

from __future__ import annotations

import argparse
import base64
import datetime
import errno
import hashlib
import hmac as hmac_mod
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
import queue
import re
import select
import signal
import socket
import ssl
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple
import urllib.error
import urllib.parse
import urllib.request
import uuid
import webbrowser

from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

# ==============================================================================
# Constants & Wire Protocol Tables (hardware-verified Series X SmartGlass)
# ==============================================================================

DRIVER_VERSION = "2.0.0"

PKT_CONNECT_REQUEST = 0xCC00
PKT_CONNECT_RESPONSE = 0xCC01
PKT_DISCOVERY_REQUEST = 0xDD00
PKT_DISCOVERY_RESPONSE = 0xDD01
PKT_POWER_ON = 0xDD02
PKT_MESSAGE = 0xD00D

CHANNEL_CORE = 0
CHANNEL_ACK = 0x1000000000000000
MSG_HEADER_LEN = 26
MAC_LEN = 32

SALT_PRE = bytes.fromhex("D637F1AAE2F0418C")
SALT_POST = bytes.fromhex("A8F81A574E228AB7")
SPKI_PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
ZERO16 = b"\x00" * 16

# Official 4 SmartGlass channels ONLY — NEVER open SystemBroadcast on Series X.
SERVICE_ORDER = ("SystemInput", "SystemMedia", "SystemText", "SystemInputTVRemote")
SERVICES = {
    "SystemInput": bytes.fromhex("fa20b8ca66fb46e0adb60b978a59d35f"),
    "SystemInputTVRemote": bytes.fromhex("d451e3b360bb4c71b3dbf994b1aca3a7"),
    "SystemMedia": bytes.fromhex("48a9ca24eb6d4e128c43d57469edd3cd"),
    "SystemText": bytes.fromhex("7af3e6a2488b40cba93179c04b7da3a0"),
}

MSG_TYPES = {
    "Null": 0x0000,
    "Ack": 0x0001,
    "Group": 0x0002,
    "LocalJoin": 0x0003,
    "StopActivity": 0x0005,
    "AuxilaryStream": 0x0019,
    "ActiveSurfaceChange": 0x001A,
    "Navigate": 0x001B,
    "Json": 0x001C,
    "Tunnel": 0x001D,
    "ConsoleStatus": 0x001E,
    "TitleTextConfiguration": 0x001F,
    "TitleTextInput": 0x0020,
    "TitleTextSelection": 0x0021,
    "MirroringRequest": 0x0022,
    "TitleLaunch": 0x0023,
    "StartChannelRequest": 0x0026,
    "StartChannelResponse": 0x0027,
    "StopChannel": 0x0028,
    "System": 0x0029,
    "Disconnect": 0x002A,
    "PairedIdentityStateChanged": 0x0036,
    "Unsnap": 0x0037,
    "GameDvrRecord": 0x0038,
    "PowerOff": 0x0039,
    "MediaControllerRemoved": 0x0F00,
    "MediaCommand": 0x0F01,
    "MediaCommandResult": 0x0F02,
    "MediaState": 0x0F03,
    "Gamepad": 0x0F0A,
    "SystemTextConfiguration": 0x0F2B,
    "SystemTextInput": 0x0F2C,
    "SystemTouch": 0x0F2E,
    "SystemTextAck": 0x0F34,
    "SystemTextDone": 0x0F35,
}
MSG_NAMES = {v: k for k, v in MSG_TYPES.items()}

BUTTONS = {
    "Clear": 0,
    "Enroll": 1,
    "Nexu": 2,
    "Menu": 4,
    "View": 8,
    "PadA": 16,
    "PadB": 32,
    "PadX": 64,
    "PadY": 128,
    "DPadUp": 256,
    "DPadDown": 512,
    "DPadLeft": 1024,
    "DPadRight": 2048,
    "LeftShoulder": 4096,
    "RightShoulder": 8192,
    "LeftThumbstick": 16384,
    "RightThumbstick": 32768,
}

# Hardware-verified Series X wire button inversion:
# logical "View" (two-squares) -> wire bitmask 4 (Menu),
# logical "Menu" (three-lines) -> wire bitmask 8 (View).
LOGICAL_BUTTONS = {
    "A": "PadA",
    "B": "PadB",
    "X": "PadX",
    "Y": "PadY",
    "Up": "DPadUp",
    "Down": "DPadDown",
    "Left": "DPadLeft",
    "Right": "DPadRight",
    "Xbox": "Nexu",
    "Xbox button": "Nexu",
    "Nexus": "Nexu",
    "View": "Menu",
    "Menu": "View",
    "LB": "LeftShoulder",
    "RB": "RightShoulder",
    "LS": "LeftThumbstick",
    "RS": "RightThumbstick",
}

ANALOG_TRIGGERS = {
    "LT": "left_trigger",
    "RT": "right_trigger",
}

MEDIA_COMMANDS = {
    "Play": 0x0002,
    "Pause": 0x0004,
    "PlayPauseToggle": 0x0008,
    "Stop": 0x0010,
    "Record": 0x0020,
    "NextTrack": 0x0040,
    "PreviousTrack": 0x0080,
    "FastForward": 0x0100,
    "Rewind": 0x0200,
    "ChannelUp": 0x0400,
    "ChannelDown": 0x0800,
    "Back": 0x1000,
    "View": 0x2000,
    "Menu": 0x4000,
    "Seek": 0x8000,
}

LOGICAL_MEDIA = {
    "Play": "Play",
    "Pause": "Pause",
    "Play/Pause": "PlayPauseToggle",
    "PlayPauseToggle": "PlayPauseToggle",
    "Stop": "Stop",
    "Record": "Record",
    "Next": "NextTrack",
    "NextTrack": "NextTrack",
    "Previous": "PreviousTrack",
    "PreviousTrack": "PreviousTrack",
    "Fast Forward": "FastForward",
    "FastForward": "FastForward",
    "Rewind": "Rewind",
    "Channel Up": "ChannelUp",
    "ChannelUp": "ChannelUp",
    "Channel Down": "ChannelDown",
    "ChannelDown": "ChannelDown",
    "Back": "Back",
    "View": "View",
    "Menu": "Menu",
    "Seek": "Seek",
}

XCCS_MEDIA_COMMANDS = {
    "Play": "Play",
    "Pause": "Pause",
    "Play/Pause": "Play",
    "Stop": "Stop",
    "Next": "Next",
    "NextTrack": "Next",
    "Previous": "Previous",
    "PreviousTrack": "Previous",
    "Fast Forward": "FastForward",
    "FastForward": "FastForward",
    "Rewind": "Rewind",
}

MEDIA_TYPE_NAMES = {
    0: "none",
    1: "music",
    2: "video",
    3: "image",
    4: "conversation",
    5: "game",
}

PLAYBACK_STATUS_NAMES = {
    0: "closed",
    1: "changing",
    2: "stopped",
    3: "playing",
    4: "paused",
}

CONNECT_RESULTS = {
    0: "Success",
    1: "Pending",
    2: "Prohibited",
    3: "AnonymousConnectionDisabled",
    4: "DeviceLimitExceeded",
    5: "SmartGlassDisabled",
    6: "UserAuthFailed",
    7: "UserSignInFailed",
    8: "UserSignInTimeout",
    9: "UserSignInRequired",
}

ANDROID_JOIN = {
    "device_type": 8,
    "native_width": 600,
    "native_height": 1024,
    "dpi_x": 160,
    "dpi_y": 160,
    "device_capabilities": b"\xff" * 8,
    "client_version": 160916000,
    "os_major_version": 22,
    "os_minor_version": 0,
    "display_name": "com.microsoft.xboxone.smartglass.beta",
}

MAX_FRAG_SPAN = 64
MAX_FRAG_ENTRIES = 128
FRAG_TTL = 15.0

# Xbox Live Cloud / OAuth Constants
DEFAULT_PUBLIC_CLIENT_ID = "1f907974-e22b-4810-a9de-d9647380c97e"
LIVE_DEVICE_URL = "https://login.live.com/oauth20_connect.srf"
LIVE_TOKEN_URL = "https://login.live.com/oauth20_token.srf"
LIVE_SCOPE = "service::user.auth.xboxlive.com::MBI_SSL"

ENTRA_DEVICE_URL = "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode"
ENTRA_TOKEN_URL = "https://login.microsoftonline.com/consumers/oauth2/v2.0/token"
ENTRA_SCOPE = "XboxLive.signin offline_access"

DEFAULT_VERIFY_URI = "https://www.microsoft.com/link"
USER_AUTH_URL = "https://user.auth.xboxlive.com/user/authenticate"
XSTS_URL = "https://xsts.auth.xboxlive.com/xsts/authorize"
XCCS_BASE = "https://xccs.xboxlive.com"
DISPLAY_CATALOG_URL = "https://displaycatalog.mp.microsoft.com/v7.0/products"
PROFILE_URL = (
    "https://profile.xboxlive.com/users/xuid({xuid})/profile/settings"
    "?settings=GameDisplayName,GameDisplayPicRaw,Gamerscore,Gamertag,ModernGamertag,UniqueModernGamertag"
)
PEOPLEHUB_URL = (
    "https://peoplehub.xboxlive.com/users/me/people/social/decoration/detail,presenceDetail,preferredColor"
)
PRESENCE_BATCH_URL = "https://userpresence.xboxlive.com/users/batch"
TITLEHUB_HISTORY_URL = (
    "https://titlehub.xboxlive.com/users/xuid({xuid})/titles/titlehistory/decoration/achievement,image?maxItems=5"
)
TITLEHUB_BATCH_URL = "https://titlehub.xboxlive.com/users/xuid({xuid})/titles/batch/decoration/image"
ACHIEVEMENTS_URL = (
    "https://achievements.xboxlive.com/users/xuid({xuid})/achievements?titleId={title_id}&unlockedOnly=true&maxItems=15"
)

XERR_MAP = {
    "2148916238": "child account: the console owner must be an adult or in a Family",
    "2148916233": "this Microsoft account has no Xbox profile",
    "2148916227": "account banned from Xbox Live",
    "2148916235": "Xbox Live is not available in this country",
    "2148916236": "adult verification needed",
    "2148916237": "adult verification needed",
}

XCCS_ERRORS = {
    "RemoteManagementDisabled": "Remote features are off on the console",
    "XboxNotPaired": "console not in this account",
    "CurrentConsoleNotFound": "console not in this account",
    "XboxDataNotFound": "console not in this account",
    "ErrorCallingWNS": "Xbox Live could not reach the console",
}

DEVICE_LABELS = {
    "Scarlett": "Xbox Series X|S",
    "XboxOne": "Xbox One",
    "Xbox360": "Xbox 360",
    "WindowsOneCore": "PC",
    "Win32": "PC",
    "PC": "PC",
    "iOS": "iOS",
    "Android": "Android",
    "Web": "Web",
    "Nintendo": "Nintendo",
    "PlayStation": "PlayStation",
}

IMAGE_PRIORITY = (
    "BoxArt",
    "BrandedKeyArt",
    "Tile",
    "Logo",
    "Poster",
    "TitledHeroArt",
    "SuperHeroArt",
)

NON_GAME_TITLE_IDS = {
    "714681658",
    "1652248101",
    "1297287259",
    "1536478497",
    "1814140343",
    "1144039928",
    "1072692534",
}

NON_GAME_NAMES = {
    "home", "xbox home", "dashboard", "guide", "settings", "store", "microsoft store",
    "my games & apps", "netflix", "youtube", "youtube tv", "hulu", "disney+", "disney plus",
    "prime video", "amazon prime video", "plex", "spotify", "apple tv", "apple music",
    "max", "hbo max", "peacock", "peacock tv", "paramount+", "paramount plus", "twitch",
    "crunchyroll", "edge", "microsoft edge", "media player", "movies & tv", "blu-ray",
    "blu-ray player", "espn", "fubo", "sling", "sling tv", "vudu", "fandango at home",
    "pandora", "iheartradio", "tidal", "kodi", "vlc", "xbox accessories", "xbox assist",
    "file explorer", "captures", "community",
}

NON_GAME_AUMID_PATTERNS = (
    "xbox.dashboard", "xbox.home", "xbox.settings", "microsoft.windowsstore",
    "microsoft.microsoftedge", "microsoft.mediaplayer", "microsoft.zunemusic",
    "microsoft.zunevideo", "microsoft.xboxaccessories", "netflix", "youtube", "hulu",
    "disney", "amazonvideo", "primevideo", "plex", "spotify", "appletv", "hbomax",
    "warnermedia", "peacock", "paramount", "twitch", "crunchyroll", "bluray",
)

CONSOLE_TYPES = {
    "XboxSeriesX": ("Xbox Series X", "xbox_series_x"),
    "XboxSeriesS": ("Xbox Series S", "xbox_series_s"),
    "XboxOneX": ("Xbox One X", "xbox"),
    "XboxOneS": ("Xbox One S", "xbox"),
    "XboxOne": ("Xbox One", "xbox"),
}

BYTES_PER_GB = 1073741824.0
MAX_ART_CACHE = 200
ART_CACHE_TTL_SEC = 14 * 86400
MAX_OFFLINE_FRIENDS = 50


# ==============================================================================
# Logging, Redaction, Time & State Persistence
# ==============================================================================

_RE_XBL = re.compile(r"XBL3\.0 x=\S+")
_RE_TOKEN_FIELD = re.compile(
    r"""(["']?(?:refresh_token|access_token|device_code|RpsTicket|rpsTicket|xsts)["']?\s*[:=]\s*["']?)[^"'\s&,}\]]+""",
    re.IGNORECASE,
)
_RE_LONG_BLOB = re.compile(r"[A-Za-z0-9\-_.+/=]{48,}")


def redact(text: Any) -> str:
    s = str(text or "")
    s = _RE_XBL.sub("XBL3.0 x=<redacted>", s)
    s = _RE_TOKEN_FIELD.sub(r"\1<redacted>", s)
    s = _RE_LONG_BLOB.sub("<redacted>", s)
    return s


def parse_iso_epoch(ts: Any) -> Optional[float]:
    if not isinstance(ts, str) or not ts:
        return None
    val = ts.strip()
    if val.endswith("Z"):
        val = val[:-1] + "+00:00"
    # Truncate >6 fractional second digits (Xbox APIs emit 7-digit .NET ticks)
    m = re.match(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(.*)$", val)
    if not m:
        return None
    base, frac, tz = m.group(1), m.group(2) or "", m.group(3) or "+00:00"
    if frac:
        frac = "." + frac[:6].ljust(6, "0")
    try:
        dt = datetime.datetime.fromisoformat(base + frac + tz)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return dt.timestamp()
    except ValueError:
        return None


def format_last_seen(iso_or_epoch: Any, now_epoch: Optional[float] = None) -> str:
    """Format an ISO 8601 UTC timestamp or epoch seconds into 'Last seen X ago'."""
    epoch: Optional[float] = None
    if isinstance(iso_or_epoch, (int, float)):
        epoch = float(iso_or_epoch) if iso_or_epoch > 0 else None
    elif isinstance(iso_or_epoch, str) and iso_or_epoch.strip():
        epoch = parse_iso_epoch(iso_or_epoch)
    if not epoch or epoch <= 0:
        return ""
    now = float(now_epoch if now_epoch is not None else time.time())
    delta = max(0, int(now - epoch))
    if delta < 60:
        return "Last seen just now"
    if delta < 3600:
        return f"Last seen {delta // 60}m ago"
    if delta < 86400:
        return f"Last seen {delta // 3600}h ago"
    return f"Last seen {delta // 86400}d ago"


def normalize_console_type(raw: Any) -> Tuple[str, str]:
    if isinstance(raw, str) and raw in CONSOLE_TYPES:
        return CONSOLE_TYPES[raw]
    if isinstance(raw, str) and raw.strip():
        low = raw.lower()
        if "series x" in low or "seriesx" in low:
            return "Xbox Series X", "xbox_series_x"
        if "series s" in low or "seriess" in low:
            return "Xbox Series S", "xbox_series_s"
        if "one x" in low or "onex" in low:
            return "Xbox One X", "xbox"
        if "one s" in low or "ones" in low:
            return "Xbox One S", "xbox"
        if "one" in low:
            return "Xbox One", "xbox"
        return raw.strip(), "xbox"
    return "Xbox Series X", "xbox_series_x"


def classify_is_game(info: Any) -> bool:
    if info is None:
        return False
    if not isinstance(info, dict):
        info = {"name": str(info)}
    tid = info.get("title_id") if info.get("title_id") is not None else info.get("titleId")
    if tid is not None and str(tid) in NON_GAME_TITLE_IDS:
        return False
    name = str(info.get("name") or "").strip().lower()
    if name and name in NON_GAME_NAMES:
        return False
    aumid = str(info.get("aumid") or info.get("aum") or "").lower()
    if aumid:
        for pat in NON_GAME_AUMID_PATTERNS:
            if pat in aumid:
                return False
    if info.get("is_game") is not None:
        return bool(info["is_game"])
    if info.get("isGame") is not None:
        return bool(info["isGame"])
    ctype = str(info.get("content_type") or info.get("contentType") or info.get("type") or "").lower()
    if ctype in ("game", "games"):
        return True
    if ctype in ("app", "apps", "application", "system"):
        return False
    return bool(name or (tid is not None and str(tid) not in ("", "0")))


class StateStore:
    """Thread-safe JSON persistence file with strict 0600 permissions."""

    def __init__(self, path: Optional[str]):
        self.path = os.path.expanduser(path) if path else None
        self._lock = threading.RLock()
        self._data: Dict[str, Any] = {}
        self.load()

    def load(self) -> None:
        if not self.path:
            return
        with self._lock:
            if not os.path.exists(self.path):
                self._data = {}
                return
            try:
                with open(self.path, "r", encoding="utf-8") as fh:
                    raw = json.load(fh)
                if isinstance(raw, dict):
                    self._data = raw
            except Exception:
                self._data = {}

    def save(self) -> None:
        if not self.path:
            return
        with self._lock:
            parent = os.path.dirname(os.path.abspath(self.path))
            if parent and not os.path.exists(parent):
                os.makedirs(parent, mode=0o700, exist_ok=True)
            fd, tmp = tempfile.mkstemp(prefix=".xbox_bridge_", dir=parent or None)
            try:
                os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    json.dump(self._data, fh, indent=2, sort_keys=True)
                os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR)
                os.replace(tmp, self.path)
                os.chmod(self.path, stat.S_IRUSR | stat.S_IWUSR)
            finally:
                if os.path.exists(tmp):
                    try:
                        os.unlink(tmp)
                    except OSError:
                        pass

    def get(self, key: str, default: Any = None) -> Any:
        with self._lock:
            return self._data.get(key, default)

    def set(self, key: str, value: Any) -> None:
        with self._lock:
            if value is None:
                self._data.pop(key, None)
            else:
                self._data[key] = value
            self.save()

    def get_session_id(self) -> str:
        with self._lock:
            sid = self._data.get("session_id")
            if not isinstance(sid, str) or not sid:
                sid = str(uuid.uuid4())
                self._data["session_id"] = sid
                self.save()
            return sid


# ==============================================================================
# SmartGlass Wire Codec & Crypto
# ==============================================================================

def pack_sgstr(text: Optional[str]) -> bytes:
    raw = (text or "").encode("utf-8")
    return struct.pack(">H", len(raw)) + raw + b"\x00"


def unpack_sgstr(data: bytes, pos: int) -> Tuple[str, int]:
    if pos + 2 > len(data):
        raise ValueError("truncated sgstr length")
    n = struct.unpack_from(">H", data, pos)[0]
    pos += 2
    if pos + n + 1 > len(data):
        raise ValueError("truncated sgstr body")
    val = data[pos : pos + n].decode("utf-8", errors="replace")
    return val, pos + n + 1


def pad16(data: bytes) -> bytes:
    rem = (16 - (len(data) % 16)) % 16
    if rem == 0:
        return data
    return data + bytes([rem]) * rem


def extract_cert_cn(der: bytes) -> Optional[str]:
    oid = b"\x06\x03\x55\x04\x03"  # 2.5.4.3 commonName
    cn = None
    idx = 0
    while True:
        pos = der.find(oid, idx)
        if pos == -1:
            return cn
        j = pos + len(oid)
        if j + 2 <= len(der):
            tag, length = der[j], der[j + 1]
            if tag in (0x0C, 0x13, 0x16) and length < 0x80 and j + 2 + length <= len(der):
                cn = der[j + 2 : j + 2 + length].decode("utf-8", errors="ignore")
        idx = j


def build_discovery_request() -> bytes:
    payload = bytes([0, 0, 0, 0, 0, 8, 0, 0, 0, 2])
    return struct.pack(">HHH", PKT_DISCOVERY_REQUEST, len(payload), 0) + payload


def build_power_on_packet(live_id: str) -> bytes:
    lid = (live_id or "").strip().upper()
    if not lid:
        raise ValueError("live_id is required")
    payload = pack_sgstr(lid)
    return struct.pack(">HHH", PKT_POWER_ON, len(payload), 0) + payload


def parse_discovery_response(data: bytes) -> Optional[Dict[str, Any]]:
    if not isinstance(data, (bytes, bytearray)) or len(data) < 16 or len(data) > 4096:
        return None
    try:
        ptype, _ulen, _ver = struct.unpack_from(">HHH", data, 0)
        if ptype != PKT_DISCOVERY_RESPONSE:
            return None
        flags, client_type = struct.unpack_from(">IH", data, 6)
        name, pos = unpack_sgstr(data, 12)
        dev_uuid, pos = unpack_sgstr(data, pos)
        last_error, cert_len = struct.unpack_from(">IH", data, pos)
        pos += 6
        if pos + cert_len > len(data):
            return None
        cert_der = bytes(data[pos : pos + cert_len])
        spki_idx = cert_der.find(SPKI_PREFIX)
        if spki_idx == -1:
            return None
        kstart = spki_idx + len(SPKI_PREFIX)
        pubkey = cert_der[kstart : kstart + 65]
        if len(pubkey) != 65 or pubkey[0] != 4:
            return None
        cn = extract_cert_cn(cert_der)
        live_id = cn.strip().upper() if cn else ""
        clean_name = re.sub(r"[\x00-\x1f\x7f]", "", name)[:64]
        clean_uuid = re.sub(r"[\x00-\x1f\x7f]", "", dev_uuid)[:64]
        return {
            "flags": flags,
            "accepts_authenticated": bool((flags >> 1) & 1),
            "accepts_anonymous": bool((flags >> 2) & 1),
            "client_type": client_type,
            "name": clean_name or "Xbox",
            "uuid": clean_uuid,
            "last_error": last_error,
            "cert_der": cert_der,
            "pubkey": pubkey,
            "live_id": live_id,
        }
    except Exception:
        return None


class SGCrypto:
    """SmartGlass ECDH P-256 + SHA-512 KDF + AES-128-CBC + HMAC-SHA-256."""

    def __init__(self, expanded_secret: bytes, pubkey65: bytes):
        if len(expanded_secret) != 64:
            raise ValueError("expanded secret must be 64 bytes")
        self.expanded = expanded_secret
        self.enc_key = expanded_secret[0:16]
        self.iv_key = expanded_secret[16:32]
        self.hash_key = expanded_secret[32:64]
        self.pubkey = pubkey65

    @classmethod
    def from_console_pubkey(cls, console_pubkey65: bytes) -> "SGCrypto":
        if len(console_pubkey65) != 65 or console_pubkey65[0] != 4:
            raise ValueError("console key must be 65-byte uncompressed P-256 point")
        peer_pub = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), console_pubkey65)
        privkey = ec.generate_private_key(ec.SECP256R1(), default_backend())
        shared = privkey.exchange(ec.ECDH(), peer_pub)
        expanded = hashlib.sha512(SALT_PRE + shared + SALT_POST).digest()
        own_pub = privkey.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
        return cls(expanded, own_pub)

    def aes_encrypt(self, key: bytes, iv: bytes, data: bytes) -> bytes:
        enc = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend()).encryptor()
        return enc.update(data) + enc.finalize()

    def aes_decrypt(self, key: bytes, iv: bytes, data: bytes) -> bytes:
        dec = Cipher(algorithms.AES(key), modes.CBC(iv), backend=default_backend()).decryptor()
        return dec.update(data) + dec.finalize()

    def hmac(self, data: bytes) -> bytes:
        return hmac_mod.new(self.hash_key, data, hashlib.sha256).digest()

    def message_iv(self, header16: bytes) -> bytes:
        return self.aes_encrypt(self.iv_key, ZERO16, header16)

    def _build_connect_part(
        self,
        client_uuid16: bytes,
        iv16: bytes,
        userhash: str,
        jwt: str,
        req_num: int,
        group_start: int,
        group_end: int,
    ) -> Tuple[bytes, int]:
        unprot = client_uuid16 + struct.pack(">H", 0) + self.pubkey[1:] + iv16
        prot = (
            pack_sgstr(userhash)
            + pack_sgstr(jwt)
            + struct.pack(">III", req_num, group_start, group_end)
        )
        header = struct.pack(">HHHH", PKT_CONNECT_REQUEST, len(unprot), len(prot), 2)
        buf = header + unprot + self.aes_encrypt(self.enc_key, iv16, pad16(prot))
        return buf + self.hmac(buf), len(unprot) + len(prot)

    def build_connect_requests(
        self,
        client_uuid16: bytes,
        request_num: int = 0,
        userhash: str = "",
        xsts: str = "",
    ) -> List[bytes]:
        userhash = userhash or ""
        xsts = xsts or ""
        first, total_len = self._build_connect_part(
            client_uuid16, os.urandom(16), userhash, xsts, request_num, request_num, request_num + 1
        )
        if total_len < 1024:
            return [first]
        # Multi-packet fragmentation for large XSTS tokens (exact sg.lua formula)
        fixed = 98 + 18
        max_size = 1024 - fixed
        uh_bytes = userhash.encode("utf-8")
        jwt_bytes = xsts.encode("utf-8")
        total = len(uh_bytes) + len(jwt_bytes)
        count = (total + max_size - 1) // max_size
        if count <= 1:
            return [first]
        out: List[bytes] = []
        pos = 0
        for n in range(count):
            available = max_size
            uh_part = ""
            if n == 0:
                uh_part = userhash
                available -= len(uh_bytes)
            part = jwt_bytes[pos : pos + available].decode("utf-8", errors="ignore")
            pos += len(part.encode("utf-8"))
            pkt, _ = self._build_connect_part(
                client_uuid16,
                os.urandom(16),
                uh_part,
                part,
                request_num + n,
                request_num,
                request_num + count,
            )
            out.append(pkt)
        return out

    def encode_message(
        self,
        msg_type: str,
        payload: bytes,
        seq: int,
        src: int = 0,
        tgt: int = 0,
        channel: int = CHANNEL_CORE,
        need_ack: bool = False,
        is_fragment: bool = False,
    ) -> bytes:
        tid = MSG_TYPES[msg_type] if isinstance(msg_type, str) else int(msg_type)
        flags = (2 << 14) | ((1 if need_ack else 0) << 13) | ((1 if is_fragment else 0) << 12) | (tid & 0x0FFF)
        header = struct.pack(">HHIIIHQ", PKT_MESSAGE, len(payload), seq, tgt, src, flags, channel)
        if not payload:
            return header
        iv = self.message_iv(header[:16])
        buf = header + self.aes_encrypt(self.enc_key, iv, pad16(payload))
        return buf + self.hmac(buf)

    def decode_packet(self, data: bytes) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
        if len(data) < 2:
            return None, "truncated"
        ptype = struct.unpack_from(">H", data, 0)[0]
        if ptype == PKT_CONNECT_RESPONSE:
            if len(data) < 8 + 16 + 16 + MAC_LEN:
                return None, "truncated connect response"
            _pt, ulen, plen, _ver = struct.unpack_from(">HHHH", data, 0)
            if ulen != 16:
                return None, "bad connect response ulen"
            iv = data[8:24]
            signed, tag = data[:-MAC_LEN], data[-MAC_LEN:]
            if not hmac_mod.compare_digest(self.hmac(signed), tag):
                return None, "bad hmac"
            cipher = signed[24:]
            if len(cipher) % 16 != 0 or plen > len(cipher):
                return None, "bad ciphertext length"
            plain = self.aes_decrypt(self.enc_key, iv, cipher)[:plen]
            if len(plain) < 8:
                return None, "truncated connect response body"
            res, pairing, pid = struct.unpack_from(">HHI", plain, 0)
            return {
                "kind": "connect_response",
                "authenticated": True,
                "connect_result": res,
                "pairing_state": pairing,
                "participant_id": pid,
            }, None

        if ptype == PKT_MESSAGE:
            if len(data) < MSG_HEADER_LEN:
                return None, "truncated message header"
            _pt, plen, seq, tgt, src, flags, channel = struct.unpack_from(">HHIIIHQ", data, 0)
            version = (flags >> 14) & 0x3
            need_ack = bool((flags >> 13) & 1)
            is_fragment = bool((flags >> 12) & 1)
            tid = flags & 0x0FFF
            authenticated = False
            payload = b""
            if len(data) > MSG_HEADER_LEN:
                if len(data) < MSG_HEADER_LEN + 16 + MAC_LEN:
                    return None, "truncated encrypted message"
                signed, tag = data[:-MAC_LEN], data[-MAC_LEN:]
                if not hmac_mod.compare_digest(self.hmac(signed), tag):
                    return None, "bad hmac"
                authenticated = True
                cipher = signed[MSG_HEADER_LEN:]
                if len(cipher) % 16 != 0 or plen > len(cipher):
                    return None, "bad length"
                iv = self.message_iv(data[:16])
                payload = self.aes_decrypt(self.enc_key, iv, cipher)[:plen]
            return {
                "kind": "message",
                "authenticated": authenticated,
                "plen": plen,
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
            }, None

        return None, "unsupported packet type 0x%04X" % ptype


# ---- Message Body Encoders / Decoders ----------------------------------------

def encode_ack(low_watermark: int = 0, processed: Optional[List[int]] = None, rejected: Optional[List[int]] = None) -> bytes:
    processed = processed or []
    rejected = rejected or []
    parts = [struct.pack(">II", low_watermark, len(processed))]
    for x in processed:
        parts.append(struct.pack(">I", x))
    parts.append(struct.pack(">I", len(rejected)))
    for x in rejected:
        parts.append(struct.pack(">I", x))
    return b"".join(parts)


def decode_ack(payload: bytes) -> Dict[str, Any]:
    low, n_proc = struct.unpack_from(">II", payload, 0)
    pos = 8
    proc = list(struct.unpack_from(">%dI" % n_proc, payload, pos)) if n_proc else []
    pos += 4 * n_proc
    n_rej = struct.unpack_from(">I", payload, pos)[0]
    pos += 4
    rej = list(struct.unpack_from(">%dI" % n_rej, payload, pos)) if n_rej else []
    return {"low_watermark": low, "processed_list": proc, "rejected_list": rej}


def encode_local_join(info: Dict[str, Any] = ANDROID_JOIN) -> bytes:
    return (
        struct.pack(
            ">HHHHH",
            info["device_type"],
            info["native_width"],
            info["native_height"],
            info["dpi_x"],
            info["dpi_y"],
        )
        + info["device_capabilities"]
        + struct.pack(
            ">III",
            info["client_version"],
            info["os_major_version"],
            info["os_minor_version"],
        )
        + pack_sgstr(info["display_name"])
    )


def encode_start_channel_request(req_id: int, service_uuid: bytes, title_id: int = 0, activity_id: int = 0) -> bytes:
    return struct.pack(">II", req_id, title_id) + service_uuid + struct.pack(">I", activity_id)


def decode_start_channel_response(payload: bytes) -> Dict[str, Any]:
    req_id, target_cid, result = struct.unpack_from(">IQI", payload, 0)
    return {"channel_request_id": req_id, "target_channel_id": target_cid, "result": result}


def encode_disconnect(reason: int = 4, error_code: int = 0) -> bytes:
    return struct.pack(">II", reason, error_code)


def encode_power_off(live_id: str) -> bytes:
    return pack_sgstr(live_id.upper())


def encode_gamepad(
    buttons: int = 0,
    left_trigger: float = 0.0,
    right_trigger: float = 0.0,
    left_thumbstick_x: float = 0.0,
    left_thumbstick_y: float = 0.0,
    right_thumbstick_x: float = 0.0,
    right_thumbstick_y: float = 0.0,
    timestamp: int = 0,
) -> bytes:
    return struct.pack(
        ">QHffffff",
        int(timestamp),
        int(buttons),
        float(left_trigger),
        float(right_trigger),
        float(left_thumbstick_x),
        float(left_thumbstick_y),
        float(right_thumbstick_x),
        float(right_thumbstick_y),
    )


def encode_media_command(request_id: int, title_id: int, command_id: int, seek_position: Optional[int] = None) -> bytes:
    out = struct.pack(">QII", int(request_id), int(title_id), int(command_id))
    if command_id == MEDIA_COMMANDS["Seek"]:
        out += struct.pack(">Q", int(seek_position or 0))
    return out


def decode_console_status(payload: bytes) -> Dict[str, Any]:
    pos = 0
    live_tv, major, minor, build = struct.unpack_from(">IIII", payload, pos)
    pos += 16
    locale, pos = unpack_sgstr(payload, pos)
    count = struct.unpack_from(">H", payload, pos)[0]
    pos += 2
    active_titles = []
    focus_title = None
    for _ in range(count):
        title_id, disp = struct.unpack_from(">IH", payload, pos)
        pos += 6
        product_id = payload[pos : pos + 16]
        pos += 16
        sandbox_id = payload[pos : pos + 16]
        pos += 16
        aum, pos = unpack_sgstr(payload, pos)
        item = {
            "title_id": title_id,
            "has_focus": bool(disp & 0x8000),
            "title_location": disp & 0x7FFF,
            "product_id": product_id,
            "sandbox_id": sandbox_id,
            "aum": aum,
        }
        active_titles.append(item)
        if item["has_focus"]:
            if focus_title is None or (focus_title["title_location"] != 0 and item["title_location"] == 0):
                focus_title = item
    os_ver = "%d.%d.%d" % (major, minor, build) if (major or minor or build) else ""
    return {
        "live_tv_provider": live_tv,
        "major_version": major,
        "minor_version": minor,
        "build_number": build,
        "os_version": os_ver,
        "locale": locale,
        "active_titles": active_titles,
        "focus_title": focus_title,
    }


def decode_media_state(payload: bytes, now_epoch: Optional[float] = None) -> Dict[str, Any]:
    pos = 0
    title_id = struct.unpack_from(">I", payload, pos)[0]
    pos += 4
    aum, pos = unpack_sgstr(payload, pos)
    asset_id, pos = unpack_sgstr(payload, pos)
    fmt = ">HHIHfQQQQQH"
    (
        media_type_i,
        sound_level,
        enabled_commands,
        playback_status_i,
        rate,
        position_ticks,
        media_start_ticks,
        media_end_ticks,
        min_seek_ticks,
        max_seek_ticks,
        meta_count,
    ) = struct.unpack_from(fmt, payload, pos)
    pos += struct.calcsize(fmt)
    metadata: Dict[str, str] = {}
    ci: Dict[str, str] = {}
    for _ in range(meta_count):
        k, pos = unpack_sgstr(payload, pos)
        v, pos = unpack_sgstr(payload, pos)
        if k:
            metadata[k] = v
            ci[k.lower()] = v

    start_s = media_start_ticks / 10_000_000.0
    end_s = media_end_ticks / 10_000_000.0
    pos_s = position_ticks / 10_000_000.0
    dur_s = end_s
    if start_s > 0 and end_s > start_s:
        dur_s = end_s - start_s
        if pos_s >= start_s:
            pos_s = pos_s - start_s

    title = ci.get("title") or ci.get("tracktitle") or ci.get("episodename") or ""
    subtitle = ci.get("subtitle") or ci.get("tracksubtitle") or ""
    artist = ci.get("artist") or ci.get("albumartist") or ci.get("musicartist") or ""
    show_title = ci.get("showtitle") or ci.get("series") or ci.get("seriestitle") or ""
    season = ci.get("season") or ci.get("seasonnumber") or ""
    episode = ci.get("episode") or ci.get("episodenumber") or ""
    if not subtitle and show_title:
        subtitle = f"{show_title} S{season}E{episode}" if (season and episode) else show_title
    elif not subtitle and artist:
        subtitle = artist

    return {
        "title_id": title_id,
        "aum": aum,
        "asset_id": asset_id,
        "media_type": MEDIA_TYPE_NAMES.get(media_type_i, "none"),
        "sound_level": sound_level,
        "enabled_commands": enabled_commands,
        "playback_status": PLAYBACK_STATUS_NAMES.get(playback_status_i, "stopped"),
        "rate": float(rate),
        "position_s": pos_s,
        "duration_s": dur_s,
        "min_seek_s": min_seek_ticks / 10_000_000.0,
        "max_seek_s": max_seek_ticks / 10_000_000.0,
        "title": title,
        "subtitle": subtitle,
        "artist": artist,
        "show_title": show_title,
        "season": season,
        "episode": episode,
        "updated_at": int(now_epoch if now_epoch is not None else time.time()),
        "metadata": metadata,
    }


def decode_system_text_config(payload: bytes) -> Dict[str, Any]:
    sid, buf_ver, text_opts, input_scope, max_len = struct.unpack_from(">QIIII", payload, 0)
    pos = 24
    locale, pos = unpack_sgstr(payload, pos)
    prompt, pos = unpack_sgstr(payload, pos)
    return {
        "text_session_id": sid,
        "text_buffer_version": buf_ver,
        "text_options": text_opts,
        "input_scope": input_scope,
        "max_text_length": max_len,
        "locale": locale,
        "prompt": prompt,
    }


def encode_system_text_input(
    text_session_id: int,
    base_version: int,
    submitted_version: int,
    text_chunk: str,
    selection_start: int = -1,
    selection_length: int = -1,
    flags: int = 0,
    chunk_start: int = 0,
) -> bytes:
    raw_len = len(text_chunk.encode("utf-8"))
    return (
        struct.pack(
            ">QIIIiiHI",
            int(text_session_id),
            int(base_version),
            int(submitted_version),
            raw_len,
            int(selection_start),
            int(selection_length),
            int(flags),
            int(chunk_start),
        )
        + pack_sgstr(text_chunk)
    )


def decode_system_text_input(payload: bytes) -> Dict[str, Any]:
    sid, base_ver, sub_ver, total_len, sel_start, sel_len, flags, chunk_start = struct.unpack_from(
        ">QIIIiiHI", payload, 0
    )
    chunk, _ = unpack_sgstr(payload, 34)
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


def encode_system_text_ack(text_session_id: int, text_version_ack: int) -> bytes:
    return struct.pack(">QI", int(text_session_id), int(text_version_ack))


def decode_system_text_ack(payload: bytes) -> Dict[str, Any]:
    sid, ver = struct.unpack_from(">QI", payload, 0)
    return {"text_session_id": sid, "text_version_ack": ver}


def encode_system_text_done(text_session_id: int, text_version: int, flags: int = 0, result: int = 1) -> bytes:
    return struct.pack(">QIII", int(text_session_id), int(text_version), int(flags), int(result))


def decode_system_text_done(payload: bytes) -> Dict[str, Any]:
    sid, ver, flags, result = struct.unpack_from(">QIII", payload, 0)
    return {"text_session_id": sid, "text_version": ver, "flags": flags, "result": result}


def decode_fragment(payload: bytes) -> Dict[str, Any]:
    seq_begin, seq_end, length = struct.unpack_from(">IIH", payload, 0)
    if 10 + length > len(payload):
        raise ValueError("truncated fragment")
    return {"sequence_begin": seq_begin, "sequence_end": seq_end, "data": payload[10 : 10 + length]}


# ==============================================================================
# LAN Console Discovery (UDP 5050 Broadcast + SSDP DIAL M-SEARCH)
# ==============================================================================

SSDP_GROUP = "239.255.255.250"
SSDP_PORT = 1900
SSDP_MSEARCH = (
    "M-SEARCH * HTTP/1.1\r\n"
    "HOST: 239.255.255.250:1900\r\n"
    'MAN: "ssdp:discover"\r\n'
    "MX: 1\r\n"
    "ST: urn:dial-multiscreen-org:service:dial:1\r\n\r\n"
).encode("ascii")


def _extract_ssdp_location_ip(data: bytes) -> Optional[str]:
    if not data or len(data) > 4096:
        return None
    text = data.decode("utf-8", errors="ignore")
    if not re.match(r"^HTTP/1\.[01]\s+200", text):
        return None
    for line in text.splitlines():
        m = re.match(r"^location\s*:\s*https?://(\d+\.\d+\.\d+\.\d+)[:/]", line.strip(), re.IGNORECASE)
        if m:
            return m.group(1)
    return None


def probe_xbox_unicast(ip: str, port: int = 5050, timeout: float = 1.2, tries: int = 2) -> Optional[Dict[str, Any]]:
    """Send 0xDD00 unicast DiscoveryRequest to (ip, port) and return parsed console info."""
    pkt = build_discovery_request()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.settimeout(timeout / max(1, tries))
        for _ in range(tries):
            try:
                sock.sendto(pkt, (ip, port))
            except OSError:
                return None
            deadline = time.monotonic() + (timeout / max(1, tries))
            while time.monotonic() < deadline:
                rem = max(0.05, deadline - time.monotonic())
                sock.settimeout(rem)
                try:
                    data, addr = sock.recvfrom(4096)
                except socket.timeout:
                    break
                except OSError:
                    break
                info = parse_discovery_response(data)
                if info:
                    info["ip"] = addr[0]
                    info["port"] = addr[1]
                    return info
    finally:
        sock.close()
    return None


def _enumerate_lan_ipv4_interfaces() -> List[Tuple[str, str]]:
    """Return active non-loopback IPv4 (ip, broadcast) pairs via stdlib ifconfig parsing."""
    pairs: List[Tuple[str, str]] = []
    seen = set()
    try:
        proc = subprocess.run(
            ["ifconfig"],
            capture_output=True,
            text=True,
            timeout=2.0,
            check=False,
        )
        out = proc.stdout or ""
    except Exception:
        out = ""
    # Matches macOS/BSD ("inet 192.168.1.5 netmask 0xffffff00 broadcast 192.168.1.255")
    # and Linux ("inet 192.168.1.5  netmask 255.255.255.0  broadcast 192.168.1.255" or "inet addr:... Bcast:...")
    pat = re.compile(
        r"inet(?:\s+addr:|\s+)(\d+\.\d+\.\d+\.\d+)\b.*?(?:broadcast|Bcast:)\s*(\d+\.\d+\.\d+\.\d+)",
        re.IGNORECASE,
    )
    for m in pat.finditer(out):
        ip, bcast = m.group(1), m.group(2)
        if ip.startswith("127.") or ip.startswith("169.254."):
            continue
        key = (ip, bcast)
        if key not in seen:
            seen.add(key)
            pairs.append(key)
    return pairs


def discover_consoles(
    timeout: float = 2.0,
    sg_port: int = 5050,
    unicast_targets: Optional[List[str]] = None,
) -> List[Dict[str, Any]]:
    """Discover Xbox consoles via UDP 5050 broadcast/subnet/multicast + SSDP DIAL M-SEARCH + unicast probe."""
    found: Dict[str, Dict[str, Any]] = {}
    disc_pkt = build_discovery_request()
    lan_ifaces = _enumerate_lan_ipv4_interfaces()

    def record(info: Dict[str, Any]) -> None:
        key = info.get("live_id") or info.get("ip") or ""
        if not key:
            return
        if key not in found:
            found[key] = info

    # 1. UDP SmartGlass discovery (limited broadcast + per-interface subnet broadcast + multicast + unicast)
    sg_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sg_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sg_sock.setblocking(False)
        targets: List[Tuple[str, int]] = []
        seen_t = set()

        def add_target(host: str, port: int) -> None:
            t = (host, port)
            if host and t not in seen_t:
                seen_t.add(t)
                targets.append(t)

        add_target("255.255.255.255", sg_port)
        for _ip, bcast in lan_ifaces:
            add_target(bcast, sg_port)
        if sg_port == 5050:
            add_target(SSDP_GROUP, 5050)
        for ip in unicast_targets or []:
            add_target(ip, sg_port)

        # 2. SSDP DIAL M-SEARCH (sent 2x with IP_MULTICAST_TTL=2 on every active LAN interface)
        ssdp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        ssdp_candidates: Dict[str, int] = {}
        try:
            ssdp_sock.setblocking(False)
            try:
                ssdp_sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 2)
            except OSError:
                pass

            def send_ssdp_all() -> None:
                if lan_ifaces:
                    for iface_ip, _ in lan_ifaces:
                        try:
                            ssdp_sock.setsockopt(
                                socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(iface_ip)
                            )
                            ssdp_sock.sendto(SSDP_MSEARCH, (SSDP_GROUP, SSDP_PORT))
                        except OSError:
                            pass
                else:
                    try:
                        ssdp_sock.sendto(SSDP_MSEARCH, (SSDP_GROUP, SSDP_PORT))
                    except OSError:
                        pass

            now0 = time.monotonic()
            end = now0 + max(0.3, timeout)
            next_bcast = 0.0
            bcasts_left = 3
            next_ssdp = 0.0
            ssdps_left = 2
            while time.monotonic() < end:
                now = time.monotonic()
                if bcasts_left > 0 and now >= next_bcast:
                    for tgt in targets:
                        try:
                            sg_sock.sendto(disc_pkt, tgt)
                        except OSError:
                            pass
                    # Retry any SSDP-discovered candidates with unicast 0xDD00
                    for cip, tries in list(ssdp_candidates.items()):
                        if tries < 2:
                            try:
                                sg_sock.sendto(disc_pkt, (cip, sg_port))
                            except OSError:
                                pass
                            ssdp_candidates[cip] = tries + 1
                    bcasts_left -= 1
                    next_bcast = now + max(0.15, timeout / 3.0)

                if ssdps_left > 0 and now >= next_ssdp:
                    send_ssdp_all()
                    ssdps_left -= 1
                    next_ssdp = now + max(0.25, timeout / 2.5)

                wait_s = min(0.15, max(0.01, end - now))
                rlist, _, _ = select.select([sg_sock, ssdp_sock], [], [], wait_s)
                if sg_sock in rlist:
                    try:
                        data, addr = sg_sock.recvfrom(4096)
                        info = parse_discovery_response(data)
                        if info:
                            info["ip"] = addr[0]
                            info["port"] = addr[1]
                            record(info)
                    except OSError:
                        pass
                if ssdp_sock in rlist:
                    try:
                        data, addr = ssdp_sock.recvfrom(4096)
                        ip = _extract_ssdp_location_ip(data) or addr[0]
                        if ip and ip not in ssdp_candidates:
                            ssdp_candidates[ip] = 1
                            try:
                                sg_sock.sendto(disc_pkt, (ip, sg_port))
                            except OSError:
                                pass
                            # Ensure >= 0.5s grace window after discovering a new SSDP candidate
                            end = max(end, time.monotonic() + 0.5)
                    except OSError:
                        pass
        finally:
            ssdp_sock.close()
    finally:
        sg_sock.close()

    return list(found.values())


# ==============================================================================
# Full Real Xbox Series X SmartGlass Session Manager (UDP 5050)
# ==============================================================================

class SmartGlassSession:
    """Thread-safe real SmartGlass UDP session implementing hardware-verified Series X rules."""

    CONNECT_WAIT = 3.0
    AUTH_CONNECT_WAIT = 6.0
    JOIN_WAIT = 5.0
    RETRY_GAP = 2.0
    ATTEMPTS = 2
    HEARTBEAT = 3.0
    DEAD = 10.0
    RESEND = 1.0
    RESENDS = 3
    HOLD = 0.1
    KEY_GAP = 0.05
    SETTLE = 1.0
    QUEUE_MAX = 16
    SUBMIT_ACK_FALLBACK = 0.5
    FRAG_PACE = 0.015
    AUTO_RECONNECT_BACKOFF = (2.0, 5.0, 10.0, 30.0)

    def __init__(
        self,
        ip: Optional[str] = None,
        port: int = 5050,
        live_id: Optional[str] = None,
        auth_creds_fn: Optional[Callable[[], Optional[Tuple[str, str]]]] = None,
        on_state_change: Optional[Callable[[str, str], None]] = None,
        on_console_status: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_media_state: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_media_removed: Optional[Callable[[], None]] = None,
        on_text_state: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_discovery: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_auth_required: Optional[Callable[[int, str], None]] = None,
        log_fn: Optional[Callable[[str, str], None]] = None,
        settle_sec: Optional[float] = None,
    ):
        self.ip = ip
        self.port = port
        self.live_id = (live_id or "").upper() or None
        self.auth_creds_fn = auth_creds_fn
        self.on_state_change = on_state_change
        self.on_console_status = on_console_status
        self.on_media_state = on_media_state
        self.on_media_removed = on_media_removed
        self.on_text_state = on_text_state
        self.on_discovery = on_discovery
        self.on_auth_required = on_auth_required
        self._log_fn = log_fn
        self.settle_sec = self.SETTLE if settle_sec is None else float(settle_sec)

        self._lock = threading.RLock()
        self._stop_ev = threading.Event()
        self._wake_r, self._wake_w = socket.socketpair()
        self._wake_r.setblocking(False)
        self._wake_w.setblocking(False)
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        self._sock.bind(("0.0.0.0", 0))
        self._sock.setblocking(False)

        # Discovery & session state
        self.discovery_info: Optional[Dict[str, Any]] = None
        self.state = "closed"  # closed | connecting | joining | settling | ready | retrying
        self.status_text = "Disconnected"
        self.ctx: Optional[SGCrypto] = None
        self.participant: Optional[int] = None
        self.tx_seq = 0
        self.rx_contig = 0
        self.rx_seen: set = set()
        self.join_seq: Optional[int] = None
        self.channels: Dict[str, int] = {}
        self.channel_reqs: Dict[int, str] = {}
        self.frags: Dict[int, Tuple[bytes, float]] = {}
        self.pending: Dict[int, Dict[str, Any]] = {}
        self.queue: List[Dict[str, Any]] = []
        self.attempt = 0
        self.used_auth = False
        self._force_auth = False
        self._auth_gen = 0
        self._intentional_close = False
        self._auto_reconnect_idx = 0
        self.focus_title: Optional[int] = None
        self.media_title: Optional[int] = None
        self.media_req = 0
        self.last_rx = 0.0
        self.opened_at = 0.0
        self.pressing = False

        # Timers (monotonic deadlines)
        self._connect_deadline: Optional[float] = None
        self._join_deadline: Optional[float] = None
        self._settle_deadline: Optional[float] = None
        self._retry_deadline: Optional[float] = None
        self._auto_reconnect_deadline: Optional[float] = None
        self._next_heartbeat: Optional[float] = None
        self._hold_deadline: Optional[float] = None
        self._gap_deadline: Optional[float] = None
        self._wake_burst_times: List[Tuple[float, bytes]] = []
        self._wake_bcast_targets: List[Tuple[str, int]] = []
        self._wake_unicast_err_logged = False
        self._paced_sends: List[Tuple[float, bytes]] = []

        # SystemText keyboard state machine
        self.text_active = False
        self.text_session_id: Optional[int] = None
        self.text_version = 0
        self.text_max_length = 256
        self.text_prompt = ""
        self.text_locale = ""
        self.text_buffer = ""
        self._text_pending_submit_ver: Optional[int] = None
        self._text_submit_deadline: Optional[float] = None

        self.stats = {"connects": 0, "tx": 0, "rx": 0, "dup_rx": 0, "unauth_rx": 0, "bad_rx": 0}
        self._thread = threading.Thread(target=self._loop, name="SmartGlassSession", daemon=True)
        self._thread.start()

    def _log(self, level: str, msg: str) -> None:
        if self._log_fn:
            self._log_fn(level, f"sg: {msg}")

    def _poke(self) -> None:
        try:
            self._wake_w.send(b"\x01")
        except OSError:
            pass

    def _set_status(self, state: str, text: str) -> None:
        changed = (state != self.state) or (text != self.status_text)
        self.state = state
        self.status_text = text
        if changed and self.on_state_change:
            try:
                self.on_state_change(state, text)
            except Exception:
                pass

    def set_target(self, ip: str, port: Optional[int] = None, live_id: Optional[str] = None, info: Optional[Dict[str, Any]] = None) -> None:
        with self._lock:
            self.ip = ip
            if port is not None:
                self.port = port
            if live_id:
                self.live_id = live_id.upper()
            if info:
                self.discovery_info = info
                if info.get("live_id"):
                    self.live_id = info["live_id"].upper()
        self._poke()

    def is_ready(self) -> bool:
        with self._lock:
            return self.state == "ready"

    def get_text_state(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "active": bool(self.text_active),
                "prompt": self.text_prompt if self.text_active else "",
                "maxLength": int(self.text_max_length or 256),
            }

    def _emit_text_state(self) -> None:
        if self.on_text_state:
            try:
                self.on_text_state(self.get_text_state())
            except Exception:
                pass

    def _rebind_sock_locked(self) -> None:
        """Bind a fresh ephemeral UDP source port so Xbox never associates retries with a dying session."""
        new_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        new_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        new_sock.bind(("0.0.0.0", 0))
        new_sock.setblocking(False)
        old_sock = self._sock
        self._sock = new_sock
        if old_sock is not None:
            try:
                old_sock.close()
            except OSError:
                pass

    def _send_raw(self, data: bytes, addr: Optional[Tuple[str, int]] = None) -> None:
        target = addr or (self.ip, self.port)
        if not target[0]:
            return
        try:
            self._sock.sendto(data, target)
            self.stats["tx"] += 1
        except OSError as exc:
            self._log("warn", f"UDP send error: {exc}")

    def _send_msg(
        self,
        msg_type: str,
        payload: bytes,
        channel: int = CHANNEL_CORE,
        need_ack: bool = False,
        track: bool = True,
    ) -> Optional[int]:
        if not self.ctx or self.participant is None:
            return None
        self.tx_seq += 1
        seq = self.tx_seq
        pkt = self.ctx.encode_message(
            msg_type,
            payload,
            seq=seq,
            src=self.participant,
            tgt=0,
            channel=channel,
            need_ack=need_ack,
        )
        self._send_raw(pkt)
        if need_ack and track:
            self.pending[seq] = {
                "data": pkt,
                "tries": 1,
                "type": msg_type,
                "next_at": time.monotonic() + self.RESEND,
            }
        return seq

    def _ack(self, seq: int) -> None:
        self._send_msg(
            "Ack",
            encode_ack(self.rx_contig, [seq], []),
            channel=CHANNEL_CORE,
            need_ack=False,
        )

    def _note_rx(self, seq: int) -> None:
        if seq == self.rx_contig + 1:
            self.rx_contig = seq
            while (self.rx_contig + 1) in self.rx_seen:
                self.rx_seen.remove(self.rx_contig + 1)
                self.rx_contig += 1
        elif seq > self.rx_contig:
            self.rx_seen.add(seq)

    def _is_dup_rx(self, seq: int) -> bool:
        return seq > 0 and (seq <= self.rx_contig or seq in self.rx_seen)

    def probe_now(self) -> Optional[Dict[str, Any]]:
        """Send a synchronous unicast 0xDD00 probe to the configured IP."""
        with self._lock:
            ip, port = self.ip, self.port
        if not ip:
            return None
        info = probe_xbox_unicast(ip, port, timeout=1.2, tries=2)
        if info:
            with self._lock:
                self.discovery_info = info
                if info.get("live_id"):
                    self.live_id = info["live_id"].upper()
            if self.on_discovery:
                try:
                    self.on_discovery(info)
                except Exception:
                    pass
        return info

    def open(self) -> bool:
        """Open (or begin probing then opening) an encrypted SmartGlass session."""
        with self._lock:
            if not self.ip:
                return False
            self._intentional_close = False
            self._auto_reconnect_deadline = None
            if self.state in ("connecting", "joining", "settling", "ready"):
                return True
            self.attempt = 0
            if not self.discovery_info or not self.discovery_info.get("pubkey"):
                self._start_discovery_probe_locked()
                self._poke()
                return True
            self._start_attempt()
            self._poke()
            return True

    def _start_discovery_probe_locked(self) -> None:
        self._rebind_sock_locked()
        self.attempt += 1
        self.ctx = None
        self._set_status("connecting", "Connecting")
        self._send_raw(build_discovery_request())
        self._connect_deadline = time.monotonic() + self.CONNECT_WAIT

    def _transmit_connect_locked(self, ctx: SGCrypto, uhs: str, xsts: str) -> None:
        now = time.monotonic()
        self.used_auth = bool(uhs and xsts)
        self._connect_deadline = now + (self.AUTH_CONNECT_WAIT if self.used_auth else self.CONNECT_WAIT)
        # Fresh client UUID + fresh ECDH keys every attempt (Series X rule)
        dgrams = ctx.build_connect_requests(uuid.uuid4().bytes, 0, uhs, xsts)
        self.stats["connects"] += 1
        self._log("debug", f"ConnectRequest attempt {self.attempt} ({'auth' if self.used_auth else 'anon'})")
        if dgrams:
            self._send_raw(dgrams[0])
            for idx, extra in enumerate(dgrams[1:], 1):
                self._paced_sends.append((now + idx * self.FRAG_PACE, extra))

    def _fetch_creds_worker(self, gen: int, ctx: SGCrypto, anon_ok: bool) -> None:
        uhs, xsts = "", ""
        if self.auth_creds_fn is not None:
            try:
                creds = self.auth_creds_fn()
                if creds and creds[0] and creds[1]:
                    uhs, xsts = creds[0], creds[1]
            except Exception:
                pass
        with self._lock:
            if self._stop_ev.is_set() or self._auth_gen != gen or self.state != "connecting" or self.ctx is not ctx:
                return
            if uhs and xsts:
                self._transmit_connect_locked(ctx, uhs, xsts)
            elif anon_ok:
                self._force_auth = False
                self._transmit_connect_locked(ctx, "", "")
            else:
                if self.on_auth_required:
                    try:
                        self.on_auth_required(3, CONNECT_RESULTS[3])
                    except Exception:
                        pass
                self._close_locked("console requires sign-in (anonymous disabled)", send_disconnect=False, allow_reconnect=False)
        self._poke()

    def _start_attempt(self) -> None:
        info = self.discovery_info
        if not info or not info.get("pubkey"):
            self._start_discovery_probe_locked()
            return
        try:
            ctx = SGCrypto.from_console_pubkey(info["pubkey"])
        except Exception as exc:
            self._close_locked(f"key exchange failed: {exc}", send_disconnect=False, allow_reconnect=False)
            return

        anon_ok = info.get("accepts_anonymous", True) is not False
        need_auth = (not anon_ok) or self._force_auth
        if need_auth and self.auth_creds_fn is None:
            if self.on_auth_required:
                try:
                    self.on_auth_required(3, CONNECT_RESULTS[3])
                except Exception:
                    pass
            self._close_locked("console requires sign-in (anonymous disabled)", send_disconnect=False, allow_reconnect=False)
            return

        self._rebind_sock_locked()
        now = time.monotonic()
        self._auth_gen += 1
        gen = self._auth_gen
        self.ctx = ctx
        self.attempt += 1
        self.participant = None
        self.tx_seq = 0
        self.rx_contig = 0
        self.rx_seen.clear()
        self.pending.clear()
        self.channels.clear()
        self.channel_reqs.clear()
        self.frags.clear()
        self._paced_sends.clear()
        self.focus_title = None
        self.media_title = None
        self.media_req = 0
        self.used_auth = False
        self.last_rx = now
        self.opened_at = now
        self._join_deadline = None
        self._settle_deadline = None
        self._retry_deadline = None
        self._auto_reconnect_deadline = None
        self._next_heartbeat = None
        self._set_status("connecting", "Connecting")

        if need_auth:
            # Fetch XSTS credentials outside self._lock so the UDP loop never freezes
            self._connect_deadline = now + self.AUTH_CONNECT_WAIT
            threading.Thread(
                target=self._fetch_creds_worker,
                args=(gen, ctx, anon_ok),
                name="SGAuthFetch",
                daemon=True,
            ).start()
        else:
            self._transmit_connect_locked(ctx, "", "")

    def _retry_or_fail(self, reason: str) -> None:
        if self.attempt < self.ATTEMPTS:
            self._log("info", f"{reason} (attempt {self.attempt}); retrying in {self.RETRY_GAP}s")
            self._auth_gen += 1
            self.ctx = None
            self._paced_sends.clear()
            self._set_status("retrying", "Connecting")
            self._retry_deadline = time.monotonic() + self.RETRY_GAP
        else:
            self._close_locked(reason, send_disconnect=False, allow_reconnect=True)

    def _schedule_auto_reconnect_locked(self) -> None:
        if self._intentional_close or not self.ip or self._stop_ev.is_set():
            return
        idx = min(self._auto_reconnect_idx, len(self.AUTO_RECONNECT_BACKOFF) - 1)
        delay = self.AUTO_RECONNECT_BACKOFF[idx]
        self._auto_reconnect_idx = min(self._auto_reconnect_idx + 1, len(self.AUTO_RECONNECT_BACKOFF) - 1)
        self._auto_reconnect_deadline = time.monotonic() + delay
        self._log("debug", f"auto-reconnect scheduled in {delay:.0f}s")

    def close(self, why: Optional[str] = None, send_disconnect: bool = True) -> None:
        with self._lock:
            self._intentional_close = True
            self._auto_reconnect_deadline = None
            self._close_locked(why, send_disconnect=send_disconnect, allow_reconnect=False)
        self._poke()

    def _close_locked(self, why: Optional[str], send_disconnect: bool, allow_reconnect: bool = False) -> None:
        if send_disconnect and self.ctx and self.participant is not None:
            try:
                self._send_msg("Disconnect", encode_disconnect(4, 0), channel=CHANNEL_CORE, need_ack=False, track=False)
            except Exception:
                pass
        was_text = self.text_active
        self._auth_gen += 1
        self.ctx = None
        self.participant = None
        self.pending.clear()
        self.channels.clear()
        self.channel_reqs.clear()
        self.frags.clear()
        self._paced_sends.clear()
        self.pressing = False
        self._connect_deadline = None
        self._join_deadline = None
        self._settle_deadline = None
        self._retry_deadline = None
        self._next_heartbeat = None
        self._hold_deadline = None
        self._gap_deadline = None
        self.text_active = False
        self.text_session_id = None
        self.text_buffer = ""
        self._text_pending_submit_ver = None
        self._text_submit_deadline = None
        if why:
            self.queue.clear()
            self._log("info", f"session closed: {why}")
        self._set_status("closed", "Disconnected")
        if was_text:
            self._emit_text_state()
        if allow_reconnect:
            self._schedule_auto_reconnect_locked()

    def stop(self) -> None:
        self.close("shutdown", send_disconnect=True)
        self._stop_ev.set()
        self._poke()
        self._thread.join(timeout=3.0)
        for s in (self._sock, self._wake_r, self._wake_w):
            try:
                s.close()
            except OSError:
                pass

    # ---- High-Level Input Commands -------------------------------------------

    def wake(self, live_id: Optional[str] = None) -> bool:
        with self._lock:
            lid = (live_id or self.live_id or "").strip().upper()
            if not lid:
                return False
            self._intentional_close = False
            self._wake_unicast_err_logged = False
            pkt = build_power_on_packet(lid)
            bcasts: List[Tuple[str, int]] = []
            if self.port == 5050:
                seen_b = set()
                for bcast in ["255.255.255.255"] + [b for _, b in _enumerate_lan_ipv4_interfaces()]:
                    if bcast and bcast not in seen_b:
                        seen_b.add(bcast)
                        bcasts.append((bcast, 5050))
            self._wake_bcast_targets = bcasts
            now = time.monotonic()
            self._wake_burst_times = [(now + i * 0.2, pkt) for i in range(5)]
        self._poke()
        return True

    def _send_wake_pulse_locked(self, pkt: bytes) -> None:
        soft_errnos = {
            getattr(errno, "EHOSTDOWN", 64),
            getattr(errno, "EHOSTUNREACH", 65),
            getattr(errno, "ENETUNREACH", 51),
        }
        has_bcast = bool(self._wake_bcast_targets)
        if self.ip:
            try:
                self._sock.sendto(pkt, (self.ip, self.port))
                self.stats["tx"] += 1
            except OSError as exc:
                if has_bcast and getattr(exc, "errno", None) in soft_errnos:
                    if not self._wake_unicast_err_logged:
                        self._wake_unicast_err_logged = True
                        self._log(
                            "info",
                            f"unicast 0xDD02 to {self.ip} returned {exc.strerror or exc}; continuing via LAN broadcast",
                        )
                else:
                    self._log("warn", f"UDP send error: {exc}")
        for btarget in self._wake_bcast_targets:
            try:
                self._sock.sendto(pkt, btarget)
                self.stats["tx"] += 1
            except OSError as exc:
                self._log("debug", f"broadcast 0xDD02 to {btarget[0]}:{btarget[1]} failed: {exc}")

    def power_off(self, live_id: Optional[str] = None) -> bool:
        with self._lock:
            lid = (live_id or self.live_id or "").strip().upper()
            if self.state != "ready" or not self.ctx or not lid:
                return False
            self._send_msg("PowerOff", encode_power_off(lid), channel=CHANNEL_CORE, need_ack=True)
        self._poke()
        return True

    def press(self, button_name: str) -> bool:
        if not isinstance(button_name, str):
            return False
        with self._lock:
            if not self.ip:
                return False
            if button_name in ANALOG_TRIGGERS:
                item = {"kind": "trigger", "trigger": ANALOG_TRIGGERS[button_name]}
            else:
                wire_key = LOGICAL_BUTTONS.get(button_name, button_name)
                if wire_key not in BUTTONS or wire_key == "Clear":
                    return False
                item = {"kind": "button", "code": BUTTONS[wire_key], "name": button_name}
            if len(self.queue) >= self.QUEUE_MAX:
                return False
            self.queue.append(item)
            if self.state == "closed":
                self.open()
            else:
                self._pump_locked()
        self._poke()
        return True

    def gamepad(self, state: Dict[str, Any]) -> bool:
        with self._lock:
            if not self.ip:
                return False
            item = {"kind": "gamepad", "state": dict(state)}
            if self.state == "ready" and "SystemInput" in self.channels and not self.pressing and not self.queue:
                self._send_gamepad_locked(item["state"])
                self._poke()
                return True
            if len(self.queue) >= self.QUEUE_MAX:
                return False
            self.queue.append(item)
            if self.state == "closed":
                self.open()
        self._poke()
        return True

    def media(self, cmd_name: str, seek_s: Optional[float] = None) -> bool:
        if not isinstance(cmd_name, str):
            return False
        canonical = LOGICAL_MEDIA.get(cmd_name, cmd_name)
        if canonical not in MEDIA_COMMANDS:
            return False
        seek_ticks = None
        if canonical == "Seek":
            if seek_s is None or float(seek_s) < 0:
                return False
            seek_ticks = int(float(seek_s) * 10_000_000)
        with self._lock:
            if not self.ip:
                return False
            if len(self.queue) >= self.QUEUE_MAX:
                return False
            self.queue.append({"kind": "media", "name": canonical, "seek_position": seek_ticks})
            if self.state == "closed":
                self.open()
            else:
                self._pump_locked()
        self._poke()
        return True

    def send_text(self, text: str, submit: bool = False) -> Tuple[bool, str]:
        with self._lock:
            if self.state != "ready" or "SystemText" not in self.channels:
                return False, "Text channel not ready"
            if not self.text_active or self.text_session_id is None:
                return False, "No active text box on Xbox"
            s = str(text or "")
            if self.text_max_length > 0 and len(s) > self.text_max_length:
                s = s[: self.text_max_length]
            base_ver = self.text_version
            sub_ver = base_ver + 1
            self.text_buffer = s
            payload = encode_system_text_input(self.text_session_id, base_ver, sub_ver, s)
            self._send_msg("SystemTextInput", payload, channel=self.channels["SystemText"], need_ack=True)
            if submit:
                self._text_pending_submit_ver = sub_ver
                self._text_submit_deadline = time.monotonic() + self.SUBMIT_ACK_FALLBACK
        self._poke()
        return True, "Text sent"

    def cancel_text(self) -> bool:
        with self._lock:
            if self.state != "ready" or "SystemText" not in self.channels:
                return False
            if not self.text_active or self.text_session_id is None:
                return False
            sid, ver = self.text_session_id, self.text_version
            self.text_active = False
            self.text_session_id = None
            self.text_buffer = ""
            self._text_pending_submit_ver = None
            self._text_submit_deadline = None
            self._send_msg(
                "SystemTextDone",
                encode_system_text_done(sid, ver, flags=0, result=0),
                channel=self.channels["SystemText"],
                need_ack=True,
            )
            self._emit_text_state()
        self._poke()
        return True

    def _finish_text_submit_locked(self) -> None:
        if not self.text_active or self.text_session_id is None:
            return
        sid, ver = self.text_session_id, self.text_version
        self._text_pending_submit_ver = None
        self._text_submit_deadline = None
        if "SystemText" in self.channels:
            self._send_msg(
                "SystemTextDone",
                encode_system_text_done(sid, ver, flags=0, result=1),
                channel=self.channels["SystemText"],
                need_ack=True,
            )
        self.text_active = False
        self.text_session_id = None
        self.text_buffer = ""
        self._emit_text_state()

    # ---- Pump & Internal RX Loop ---------------------------------------------

    def _send_gamepad_locked(self, st: Dict[str, Any]) -> None:
        ch = self.channels.get("SystemInput")
        if ch is None:
            return
        payload = encode_gamepad(
            buttons=int(st.get("buttons", 0)),
            left_trigger=float(st.get("left_trigger", 0.0)),
            right_trigger=float(st.get("right_trigger", 0.0)),
            left_thumbstick_x=float(st.get("left_thumbstick_x", 0.0)),
            left_thumbstick_y=float(st.get("left_thumbstick_y", 0.0)),
            right_thumbstick_x=float(st.get("right_thumbstick_x", 0.0)),
            right_thumbstick_y=float(st.get("right_thumbstick_y", 0.0)),
        )
        self._send_msg("Gamepad", payload, channel=ch, need_ack=False)

    def _pump_locked(self) -> None:
        if self.state != "ready" or self.pressing or not self.queue:
            return
        item = self.queue.pop(0)
        kind = item["kind"]
        now = time.monotonic()
        if kind == "gamepad":
            self._send_gamepad_locked(item["state"])
            self._pump_locked()
            return
        if kind == "media":
            self.pressing = True
            title = self.media_title or self.focus_title
            if title and "SystemMedia" in self.channels:
                self.media_req += 1
                payload = encode_media_command(
                    self.media_req,
                    title,
                    MEDIA_COMMANDS[item["name"]],
                    item.get("seek_position"),
                )
                self._send_msg("MediaCommand", payload, channel=self.channels["SystemMedia"], need_ack=True)
            else:
                self._log("info", f"media {item['name']} dropped: no focus title yet")
            self._gap_deadline = now + self.KEY_GAP
            return
        if kind == "trigger":
            self.pressing = True
            self._send_gamepad_locked({item["trigger"]: 1.0})
            self._hold_deadline = now + self.HOLD
            return
        if kind == "button":
            self.pressing = True
            self._send_gamepad_locked({"buttons": item["code"]})
            self._hold_deadline = now + self.HOLD

    def _reassemble_locked(self, msg: Dict[str, Any], now: float) -> Optional[Tuple[str, bytes]]:
        frag = decode_fragment(msg["payload"])
        s_begin, s_end, fdata = frag["sequence_begin"], frag["sequence_end"], frag["data"]
        span = s_end - s_begin
        if span <= 0 or span > MAX_FRAG_SPAN:
            return None
        if msg["seq"] < s_begin or msg["seq"] >= s_end:
            return None

        # Evict expired fragments and enforce cap
        for seq_k, (_, ts) in list(self.frags.items()):
            if now - ts > FRAG_TTL:
                del self.frags[seq_k]
        if msg["seq"] not in self.frags and len(self.frags) >= MAX_FRAG_ENTRIES:
            oldest = min(self.frags.items(), key=lambda kv: kv[1][1])[0]
            del self.frags[oldest]

        self.frags[msg["seq"]] = (fdata, now)
        parts = []
        for s in range(s_begin, s_end):
            entry = self.frags.get(s)
            if not entry:
                return None
            parts.append(entry[0])
        for s in range(s_begin, s_end):
            self.frags.pop(s, None)
        return msg["type"], b"".join(parts)

    def _ack_pending_seq_locked(self, seq: int) -> None:
        if seq not in self.pending:
            return
        del self.pending[seq]
        if seq == self.join_seq and self.state == "joining":
            for idx, svc_name in enumerate(SERVICE_ORDER, 1):
                self.channel_reqs[idx] = svc_name
                self._send_msg(
                    "StartChannelRequest",
                    encode_start_channel_request(idx, SERVICES[svc_name]),
                    channel=CHANNEL_CORE,
                    need_ack=True,
                )

    def _dispatch_body_locked(self, mtype: Any, payload: bytes) -> None:
        if mtype == "Ack":
            ack = decode_ack(payload)
            low_wm = ack["low_watermark"]
            if low_wm > 0:
                for seq in [s for s in list(self.pending.keys()) if s <= low_wm]:
                    self._ack_pending_seq_locked(seq)
            for seq in ack["processed_list"]:
                self._ack_pending_seq_locked(seq)
            for seq in ack["rejected_list"]:
                entry = self.pending.pop(seq, None)
                if entry is not None:
                    self._log("warn", f"console rejected {entry['type']} (seq {seq})")
        elif mtype == "StartChannelResponse":
            resp = decode_start_channel_response(payload)
            name = self.channel_reqs.get(resp["channel_request_id"])
            if name and resp["result"] == 0:
                self.channels[name] = resp["target_channel_id"]
                if self.state == "joining" and all(s in self.channels for s in SERVICE_ORDER):
                    self._join_deadline = None
                    self._set_status("settling", "Connecting")
                    self._settle_deadline = time.monotonic() + self.settle_sec
            elif name:
                self._log("warn", f"channel {name} refused (result={resp['result']})")
                if name == "SystemInput":
                    self._close_locked("console refused SystemInput channel", send_disconnect=True, allow_reconnect=False)
        elif mtype == "ConsoleStatus":
            cs = decode_console_status(payload)
            ft = cs.get("focus_title")
            self.focus_title = ft["title_id"] if ft else None
            if self.on_console_status:
                try:
                    self.on_console_status(cs)
                except Exception:
                    pass
        elif mtype == "MediaState":
            ms = decode_media_state(payload, time.time())
            self.media_title = ms["title_id"] if ms.get("title_id") else None
            if self.on_media_state:
                try:
                    self.on_media_state(ms)
                except Exception:
                    pass
        elif mtype == "MediaControllerRemoved":
            self.media_title = None
            if self.on_media_removed:
                try:
                    self.on_media_removed()
                except Exception:
                    pass
        elif mtype == "SystemTextConfiguration":
            cfg = decode_system_text_config(payload)
            self.text_active = True
            self.text_session_id = cfg["text_session_id"]
            self.text_version = cfg["text_buffer_version"]
            self.text_max_length = cfg["max_text_length"] or 256
            self.text_prompt = cfg["prompt"]
            self.text_locale = cfg["locale"]
            self.text_buffer = ""
            self._text_pending_submit_ver = None
            self._text_submit_deadline = None
            self._emit_text_state()
        elif mtype == "SystemTextInput":
            ti = decode_system_text_input(payload)
            if self.text_active and ti["text_session_id"] == self.text_session_id:
                if ti["submitted_version"] >= self.text_version:
                    self.text_version = ti["submitted_version"]
                self.text_buffer = ti["text_chunk"]
                if "SystemText" in self.channels:
                    self._send_msg(
                        "SystemTextAck",
                        encode_system_text_ack(self.text_session_id, self.text_version),
                        channel=self.channels["SystemText"],
                        need_ack=False,
                    )
        elif mtype == "SystemTextAck":
            ta = decode_system_text_ack(payload)
            if self.text_active and ta["text_session_id"] == self.text_session_id:
                if ta["text_version_ack"] > self.text_version:
                    self.text_version = ta["text_version_ack"]
                if self._text_pending_submit_ver is not None and ta["text_version_ack"] >= self._text_pending_submit_ver:
                    self._finish_text_submit_locked()
        elif mtype == "SystemTextDone":
            td = decode_system_text_done(payload)
            if self.text_session_id is None or td["text_session_id"] == self.text_session_id:
                was = self.text_active
                self.text_active = False
                self.text_session_id = None
                self.text_buffer = ""
                self._text_pending_submit_ver = None
                self._text_submit_deadline = None
                if was:
                    self._emit_text_state()
        elif mtype == "Disconnect":
            self._close_locked("closed by console", send_disconnect=False, allow_reconnect=True)

    def _on_datagram_locked(self, data: bytes, addr: Tuple[str, int]) -> None:
        if len(data) < 2:
            return
        ptype = struct.unpack_from(">H", data, 0)[0]
        if ptype == PKT_DISCOVERY_RESPONSE:
            info = parse_discovery_response(data)
            if info:
                info["ip"] = addr[0]
                info["port"] = addr[1]
                self.discovery_info = info
                if info.get("live_id"):
                    self.live_id = info["live_id"].upper()
                if self.on_discovery:
                    try:
                        self.on_discovery(info)
                    except Exception:
                        pass
                if self.state == "connecting" and self.ctx is None:
                    self._connect_deadline = None
                    self.attempt = 0
                    self._start_attempt()
            return

        if self.state == "closed" or self.ctx is None:
            return

        msg, err = self.ctx.decode_packet(data)
        if not msg:
            self.stats["bad_rx"] += 1
            return

        if not msg.get("authenticated"):
            self.stats["unauth_rx"] += 1
            # Never refresh last_rx on unauthenticated header-only packets (security hardening),
            # but DO ack and advance rx_contig for valid empty-payload console messages (e.g., MediaControllerRemoved)
            # so Xbox does not retransmit until teardown or freeze our receive window.
            if (
                msg.get("kind") == "message"
                and msg.get("src") == 0
                and self.participant is not None
                and msg.get("tgt") == self.participant
                and msg.get("plen") == 0
            ):
                seq = msg["seq"]
                if self._is_dup_rx(seq):
                    self.stats["dup_rx"] += 1
                    if msg["need_ack"]:
                        self._ack(seq)
                elif self.rx_contig < seq <= self.rx_contig + 32:
                    if msg["need_ack"]:
                        self._ack(seq)
                    self._note_rx(seq)
                    if msg.get("type") == "MediaControllerRemoved" and self.media_title is not None:
                        self._dispatch_body_locked("MediaControllerRemoved", b"")
            return

        if msg["kind"] == "message" and self.participant is not None and msg["tgt"] not in (0, self.participant):
            return

        now = time.monotonic()
        self.last_rx = now
        self.stats["rx"] += 1

        if msg["kind"] == "connect_response":
            if self.state != "connecting":
                return
            self._connect_deadline = None
            res = msg["connect_result"]
            if res != 0:
                reason = CONNECT_RESULTS.get(res, f"error {res}")
                if res in (3, 9) and not self.used_auth and self.auth_creds_fn is not None:
                    self._log("info", f"anonymous connect refused ({reason}); retrying authenticated")
                    self._force_auth = True
                    self.attempt = 0
                    self._start_attempt()
                    return
                if res in (3, 6, 9) and self.on_auth_required:
                    try:
                        self.on_auth_required(res, reason)
                    except Exception:
                        pass
                self._close_locked(f"connect refused ({reason})", send_disconnect=False, allow_reconnect=False)
                return
            self.participant = msg["participant_id"]
            self._auto_reconnect_idx = 0
            self._auto_reconnect_deadline = None
            self._set_status("joining", "Connecting")
            self.join_seq = self._send_msg("LocalJoin", encode_local_join(), channel=CHANNEL_CORE, need_ack=True)
            self._next_heartbeat = now + self.HEARTBEAT
            self._join_deadline = now + self.JOIN_WAIT
            return

        if msg["kind"] == "message":
            seq = msg["seq"]
            if self._is_dup_rx(seq):
                self.stats["dup_rx"] += 1
                if msg["need_ack"]:
                    self._ack(seq)
                return
            if msg["need_ack"]:
                self._ack(seq)
            self._note_rx(seq)
            if msg["is_fragment"]:
                try:
                    assembled = self._reassemble_locked(msg, now)
                except Exception:
                    return
                if assembled:
                    self._dispatch_body_locked(assembled[0], assembled[1])
                return
            try:
                self._dispatch_body_locked(msg["type"], msg["payload"])
            except Exception as exc:
                self._log("debug", f"dispatch {msg['type']} failed: {exc}")

    def _tick_locked(self, now: float) -> float:
        # 1. Wake burst pulses & paced multi-fragment sends
        if self._wake_burst_times:
            due = [item for item in self._wake_burst_times if now >= item[0]]
            self._wake_burst_times = [item for item in self._wake_burst_times if now < item[0]]
            for _, pkt in due:
                self._send_wake_pulse_locked(pkt)

        if self._paced_sends:
            due = [item for item in self._paced_sends if now >= item[0]]
            self._paced_sends = [item for item in self._paced_sends if now < item[0]]
            for _, pkt in due:
                self._send_raw(pkt)

        # 2. Connect / join / settle / retry / auto-reconnect timers
        if self._connect_deadline is not None and now >= self._connect_deadline:
            self._connect_deadline = None
            self._retry_or_fail("the console did not answer")

        if self._join_deadline is not None and now >= self._join_deadline:
            self._join_deadline = None
            self._close_locked(None, send_disconnect=True, allow_reconnect=False)
            self._retry_or_fail("the console did not open channels")

        if self._settle_deadline is not None and now >= self._settle_deadline:
            self._settle_deadline = None
            self._auto_reconnect_idx = 0
            self._set_status("ready", "Connected")
            self._log("info", f"ready in {now - self.opened_at:.2f}s")
            self._pump_locked()

        if self._retry_deadline is not None and now >= self._retry_deadline:
            self._retry_deadline = None
            self._start_attempt()

        if self._auto_reconnect_deadline is not None and now >= self._auto_reconnect_deadline:
            self._auto_reconnect_deadline = None
            if self.state == "closed" and not self._intentional_close and self.ip:
                self.attempt = 0
                self._start_discovery_probe_locked()

        # 3. Heartbeat & dead-session timeout (heartbeat Ack is NOT tracked in self.pending;
        #    liveness is governed solely by DEAD = 10.0s on authenticated RX)
        if self._next_heartbeat is not None and now >= self._next_heartbeat:
            if now - self.last_rx > self.DEAD:
                self._close_locked(f"no response for {int(self.DEAD)}s", send_disconnect=True, allow_reconnect=True)
            else:
                self._next_heartbeat = now + self.HEARTBEAT
                self._send_msg(
                    "Ack",
                    encode_ack(self.rx_contig, [], []),
                    channel=CHANNEL_CORE,
                    need_ack=True,
                    track=False,
                )

        # 4. Outbound Ack resends (for tracked reliable messages only)
        for seq, p in list(self.pending.items()):
            if now >= p["next_at"]:
                if p["tries"] > self.RESENDS:
                    self._close_locked(
                        f"{p['type']} (seq {seq}) never acknowledged",
                        send_disconnect=True,
                        allow_reconnect=True,
                    )
                    break
                p["tries"] += 1
                p["next_at"] = now + self.RESEND
                self._send_raw(p["data"])

        # 5. Gamepad hold / key gap timers
        if self._hold_deadline is not None and now >= self._hold_deadline:
            self._hold_deadline = None
            self._send_gamepad_locked({"buttons": 0})
            self._gap_deadline = now + self.KEY_GAP

        if self._gap_deadline is not None and now >= self._gap_deadline:
            self._gap_deadline = None
            self.pressing = False
            self._pump_locked()

        # 6. Text submit fallback timer
        if self._text_submit_deadline is not None and now >= self._text_submit_deadline:
            self._text_submit_deadline = None
            if self.text_active and self._text_pending_submit_ver is not None:
                self.text_version = self._text_pending_submit_ver
                self._finish_text_submit_locked()

        # Compute next sleep duration
        deadlines = [
            d
            for d in (
                self._connect_deadline,
                self._join_deadline,
                self._settle_deadline,
                self._retry_deadline,
                self._auto_reconnect_deadline,
                self._next_heartbeat,
                self._hold_deadline,
                self._gap_deadline,
                self._text_submit_deadline,
            )
            if d is not None
        ]
        for p in self.pending.values():
            deadlines.append(p["next_at"])
        for t, _ in self._wake_burst_times:
            deadlines.append(t)
        for t, _ in self._paced_sends:
            deadlines.append(t)
        if not deadlines:
            return 0.25
        return max(0.01, min(0.25, min(deadlines) - now))

    def _loop(self) -> None:
        while not self._stop_ev.is_set():
            with self._lock:
                wait_s = self._tick_locked(time.monotonic())
                sock = self._sock
            try:
                rlist, _, _ = select.select([sock, self._wake_r], [], [], wait_s)
            except (OSError, ValueError):
                if self._stop_ev.is_set():
                    break
                continue
            if self._wake_r in rlist:
                try:
                    self._wake_r.recv(1024)
                except OSError:
                    pass
            if sock in rlist:
                while True:
                    try:
                        data, addr = sock.recvfrom(8192)
                    except BlockingIOError:
                        break
                    except OSError:
                        break
                    with self._lock:
                        self._on_datagram_locked(data, addr)


# ==============================================================================
# Xbox Live Cloud Client (Dual-Mode OAuth + XCCS v4 + Social + Achievements)
# ==============================================================================

def _http_json_ex(
    method: str,
    url: str,
    headers: Optional[Dict[str, str]] = None,
    body: Optional[bytes] = None,
    timeout: float = 15.0,
) -> Tuple[int, Optional[Any], str, Dict[str, str]]:
    req_headers = {"User-Agent": "XboxC4LocalBridge/2.0"}
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(url, data=body, headers=req_headers, method=method)
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            try:
                parsed = json.loads(raw) if raw.strip() else {}
            except ValueError:
                parsed = None
            return resp.status, parsed, raw, resp_headers
    except urllib.error.HTTPError as err:
        raw = ""
        try:
            raw = err.read().decode("utf-8", errors="replace")
        except Exception:
            pass
        resp_headers = {k.lower(): v for k, v in err.headers.items()} if err.headers else {}
        try:
            parsed = json.loads(raw) if raw.strip() else {}
        except ValueError:
            parsed = None
        return err.code, parsed, raw, resp_headers
    except Exception as exc:
        return 0, None, str(exc), {}


def _http_json(
    method: str,
    url: str,
    headers: Optional[Dict[str, str]] = None,
    body: Optional[bytes] = None,
    timeout: float = 15.0,
) -> Tuple[int, Optional[Any], str]:
    code, parsed, raw, _ = _http_json_ex(method, url, headers=headers, body=body, timeout=timeout)
    return code, parsed, raw


_RE_DIAG_CTRL = re.compile(r"[\x00-\x1f\x7f]+")
_RE_DIAG_TOKEN = re.compile(r"[A-Za-z0-9\-._~+/=]{32,}")


def _scrub_diag(text: Any, max_len: int = 120) -> str:
    if not isinstance(text, str) or not text:
        return ""
    cleaned = _RE_DIAG_CTRL.sub(" ", text)
    cleaned = _RE_DIAG_TOKEN.sub("[redacted]", cleaned).strip()
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len] + "..."
    return cleaned


def _extract_xbl_diag(parsed: Any, raw: str, resp_headers: Optional[Dict[str, str]]) -> Tuple[str, str]:
    xerr = ""
    if isinstance(parsed, dict) and parsed.get("XErr") not in (None, ""):
        xerr = str(parsed["XErr"]).strip()
    elif isinstance(resp_headers, dict):
        for k, v in resp_headers.items():
            if isinstance(k, str) and k.lower() == "x-err" and v not in (None, ""):
                xerr = str(v).strip()
                break
    detail = ""
    if isinstance(parsed, dict):
        msg = parsed.get("Message") or parsed.get("error_description") or parsed.get("error")
        if isinstance(msg, str) and msg:
            detail = _scrub_diag(msg, 120)
    if not detail and isinstance(raw, str) and raw:
        detail = _scrub_diag(raw, 120)
    return xerr, detail


def _format_rps_ticket(token: str, prefix: str) -> str:
    if not isinstance(token, str):
        return ""
    raw = token[2:] if token.startswith(("d=", "t=")) else token
    return raw if not prefix else prefix + raw


def _is_legacy_live_client_id(cid: Optional[str]) -> bool:
    return bool(cid and len(cid) == 16 and re.fullmatch(r"[0-9A-Fa-f]{16}", cid))


class XboxLiveClient:
    """Full Microsoft OAuth Device Code + Xbox Live XBL/XSTS + XCCS v4 + Social/Catalog client."""

    MARGIN = 300
    ACCESS_MARGIN = 60
    XCCS_RETRY_GAPS = (5.0, 15.0)
    ACHIEVEMENT_MAX_AGE_SEC = 3600
    MAX_SEEN_ACHIEVEMENTS = 200

    def __init__(
        self,
        store: StateStore,
        client_id_override: Optional[str] = None,
        on_change: Optional[Callable[[], None]] = None,
        on_signed_in: Optional[Callable[[], None]] = None,
        log_fn: Optional[Callable[[str, str], None]] = None,
    ):
        self.store = store
        self.client_override = (client_id_override or "").strip() or None
        self.on_change = on_change
        self.on_signed_in = on_signed_in
        self._log_fn = log_fn
        self._lock = threading.RLock()
        self._token_lock = threading.Lock()

        # Auth state (invalidate stale saved tokens if client ID or auth mode changed)
        eff_cid, eff_mode = self.effective_client()
        saved = self.store.get("auth") or {}
        saved_rt: Optional[str] = saved.get("rt")
        stored_mode: Optional[str] = saved.get("client_mode")
        stored_cid: Optional[str] = saved.get("client_id")
        stale = False
        if saved_rt:
            if stored_cid and stored_cid != eff_cid:
                stale = True
            elif stored_mode in ("live", "entra") and stored_mode != eff_mode:
                stale = True

        if stale:
            self.rt: Optional[str] = None
            self.rt_at: Optional[float] = None
            self.signed_in_at: Optional[float] = None
            self.client_mode: str = eff_mode
            self.rt_client_id: Optional[str] = None
            self.gamertag: str = ""
            self.xuid: str = ""
            self.status: str = "none"
            self.store.set("auth", None)
            self._log(
                "info",
                f"cleared stale saved sign-in from previous client/mode ({stored_mode or 'unknown'} -> {eff_mode})",
            )
        else:
            self.rt = saved_rt
            self.rt_at = saved.get("rt_at")
            self.signed_in_at = saved.get("signed_in_at") or self.rt_at
            self.client_mode = stored_mode if stored_mode in ("live", "entra") else eff_mode
            self.rt_client_id = stored_cid or (eff_cid if saved_rt else None)
            self.gamertag = str(saved.get("gamertag") or "")
            self.xuid = str(saved.get("xuid") or "")
            self.status = "ok" if self.rt else "none"  # none | code | ok | needed
        self.reason: str = ""
        self.access: Optional[Dict[str, Any]] = None
        self.user: Optional[Dict[str, Any]] = None
        self.xsts: Optional[Dict[str, Any]] = None
        self.rps_pref: Dict[str, Tuple[str, str, str]] = {}

        # Active device code flow
        self._device_flow: Optional[Dict[str, Any]] = None
        self._poll_cancel = threading.Event()
        self._poll_thread: Optional[threading.Thread] = None

        # Cached cloud data
        self.devices: List[Dict[str, Any]] = []
        self.storage: Dict[str, Any] = {
            "freeGb": 0,
            "totalGb": 0,
            "freePct": 0,
            "low": False,
            "text": "",
            "drives": [],
        }
        self.storage_threshold_gb = 50.0
        self.library: Dict[str, Any] = {"loading": False, "updatedAt": 0, "games": [], "apps": [], "all": []}
        self.profile: Dict[str, Any] = {
            "xuid": self.xuid,
            "gamertag": self.gamertag,
            "gamerpic": "",
            "gamerscore": 0,
        }
        self.friends: Dict[str, Any] = {"online": [], "offline": [], "offlineMoreCount": 0}
        self.gamers: List[Dict[str, Any]] = []
        self.last_achievement: Optional[Dict[str, Any]] = self.store.get("last_achievement")
        self._ach_counts: Dict[str, int] = {}
        self._ach_baselined: bool = False
        self._ach_seen: Dict[str, float] = {}
        self.artwork_cache: Dict[str, Dict[str, Any]] = self.store.get("artwork_cache") or {}

    def _log(self, level: str, msg: str) -> None:
        if self._log_fn:
            self._log_fn(level, f"xbl: {redact(msg)}")

    def effective_client(self) -> Tuple[str, str]:
        if not self.client_override:
            return DEFAULT_PUBLIC_CLIENT_ID, "entra"
        if _is_legacy_live_client_id(self.client_override):
            return self.client_override, "live"
        return self.client_override, "entra"

    @staticmethod
    def _mode_endpoints(mode: str) -> Tuple[str, str, str, str]:
        if mode == "live":
            return LIVE_DEVICE_URL, LIVE_TOKEN_URL, LIVE_SCOPE, ""
        return ENTRA_DEVICE_URL, ENTRA_TOKEN_URL, ENTRA_SCOPE, "d="

    def _ticket_candidates(self, mode: str) -> List[Tuple[str, str, str]]:
        if mode == "live":
            base = [
                ("bare/v1", "", "1"),
                ("d=/v1", "d=", "1"),
                ("t=/v1", "t=", "1"),
                ("t=/v0", "t=", "0"),
            ]
        else:
            base = [
                ("d=/v1", "d=", "1"),
                ("bare/v1", "", "1"),
                ("t=/v1", "t=", "1"),
            ]
        pref = self.rps_pref.get(mode)
        if not pref:
            return base
        return [pref] + [c for c in base if c[0] != pref[0]]

    def signed_in(self) -> bool:
        with self._lock:
            return self.status == "ok" and bool(self.rt)

    def _persist_auth(self) -> None:
        with self._lock:
            if not self.rt:
                self.store.set("auth", None)
            else:
                self.store.set(
                    "auth",
                    {
                        "rt": self.rt,
                        "rt_at": self.rt_at,
                        "signed_in_at": self.signed_in_at,
                        "client_mode": self.client_mode,
                        "client_id": self.rt_client_id,
                        "gamertag": self.gamertag,
                        "xuid": self.xuid,
                    },
                )

    def _notify(self) -> None:
        if self.on_change:
            try:
                self.on_change()
            except Exception:
                pass

    def auth_view(self) -> Dict[str, Any]:
        with self._lock:
            _, eff_mode = self.effective_client()
            mode = self.client_mode or eff_mode
            if self.status == "none":
                st_text = "Not signed in"
            elif self.status == "code":
                st_text = "Waiting for code: enter it at the Sign-in URL, then approve access"
            elif self.status == "ok":
                st_text = f"Signed in as {self.gamertag or '?'}"
            else:
                st_text = f"Sign-in needed ({self.reason or 'unknown error'})"
            df = self._device_flow if self.status == "code" else None
            return {
                "status": self.status,
                "statusText": st_text,
                "reason": self.reason,
                "userCode": df["user_code"] if df else "",
                "verificationUri": df["uri"] if df else "",
                "qrUrl": df["qr_url"] if df else "",
                "expiresAt": int(df["expires"]) if df else 0,
                "mode": mode,
            }

    # ---- Device Code Sign-In -------------------------------------------------

    def start_signin(self) -> Tuple[bool, str]:
        self.cancel_signin(notify=False)
        cid, mode = self.effective_client()
        device_url, _, scope, _ = self._mode_endpoints(mode)
        params = [("client_id", cid), ("scope", scope)]
        if mode == "live":
            params.append(("response_type", "device_code"))
        body = urllib.parse.urlencode(params).encode("utf-8")
        code, j, raw = _http_json(
            "POST",
            device_url,
            headers={"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"},
            body=body,
        )
        if 200 <= code < 300 and isinstance(j, dict) and j.get("device_code") and j.get("user_code"):
            user_code = str(j["user_code"])
            uri = str(j.get("verification_uri") or j.get("verification_url") or DEFAULT_VERIFY_URI)
            qr_url = "https://www.microsoft.com/link?otc=" + urllib.parse.quote(user_code, safe="")
            flow = {
                "device_code": str(j["device_code"]),
                "user_code": user_code,
                "uri": uri,
                "qr_url": qr_url,
                "interval": max(2, int(j.get("interval") or 5)),
                "expires": time.time() + int(j.get("expires_in") or 900),
                "client_id": cid,
                "mode": mode,
            }
            with self._lock:
                self._device_flow = flow
                self.status = "code"
                self.reason = ""
                self._poll_cancel = threading.Event()
                self._poll_thread = threading.Thread(
                    target=self._poll_device_flow, args=(flow, self._poll_cancel), daemon=True
                )
                self._poll_thread.start()
            self._log("info", f"Device code started ({mode} mode): code={user_code} url={uri}")
            self._notify()
            return True, f"Enter code {user_code} at {uri}"

        err_msg = ""
        if isinstance(j, dict):
            err_msg = str(j.get("error_description") or j.get("error") or "")
        if not err_msg:
            err_msg = f"HTTP {code}: {raw[:120]}"
        with self._lock:
            self.status = "needed"
            self.reason = redact(err_msg)
        self._notify()
        return False, redact(err_msg)

    def cancel_signin(self, notify: bool = True) -> None:
        with self._lock:
            self._poll_cancel.set()
            self._device_flow = None
            if self.status == "code":
                self.status = "ok" if self.rt else "none"
        if notify:
            self._notify()

    def sign_out(self) -> None:
        with self._lock:
            self._poll_cancel.set()
            self._device_flow = None
            self.rt = None
            self.rt_at = None
            self.signed_in_at = None
            self.rt_client_id = None
            self.gamertag = ""
            self.xuid = ""
            self.access = None
            self.user = None
            self.xsts = None
            self.rps_pref.clear()
            self.status = "none"
            self.reason = ""
            self.devices = []
            self.storage = {"freeGb": 0, "totalGb": 0, "freePct": 0, "low": False, "text": "", "drives": []}
            self.library = {"loading": False, "updatedAt": 0, "games": [], "apps": [], "all": []}
            self.profile = {"xuid": "", "gamertag": "", "gamerpic": "", "gamerscore": 0}
            self.friends = {"online": [], "offline": [], "offlineMoreCount": 0}
            self.gamers = []
            self.last_achievement = None
            self._ach_counts = {}
            self._ach_baselined = False
            self._ach_seen = {}
            self.store.set("auth", None)
            self.store.set("last_achievement", None)
        self._notify()

    def _poll_device_flow(self, flow: Dict[str, Any], cancel_ev: threading.Event) -> None:
        _, token_url, _, _ = self._mode_endpoints(flow["mode"])
        interval = flow["interval"]
        while not cancel_ev.wait(interval):
            if time.time() >= flow["expires"]:
                with self._lock:
                    if self._device_flow is flow:
                        self._device_flow = None
                        self.status = "ok" if self.rt else "none"
                        self.reason = "Device code expired before sign-in completed"
                self._notify()
                return

            body = urllib.parse.urlencode(
                [
                    ("client_id", flow["client_id"]),
                    ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                    ("device_code", flow["device_code"]),
                ]
            ).encode("utf-8")
            code, j, _ = _http_json(
                "POST",
                token_url,
                headers={"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"},
                body=body,
            )
            j = j if isinstance(j, dict) else {}
            if 200 <= code < 300 and j.get("access_token") and j.get("refresh_token"):
                now = time.time()
                with self._lock:
                    if self._device_flow is not flow:
                        return
                    self.rt = str(j["refresh_token"])
                    self.rt_at = now
                    self.signed_in_at = now
                    self.client_mode = flow["mode"]
                    self.rt_client_id = flow["client_id"]
                    self.access = {
                        "token": str(j["access_token"]),
                        "exp": now + float(j.get("expires_in") or 3600),
                        "mode": flow["mode"],
                    }
                    self.user = None
                    self.xsts = None
                    self._device_flow = None
                    self.status = "ok"
                    self.reason = ""
                    self._persist_auth()
                self._log("info", f"Signed in ({flow['mode']} mode)")
                # Immediately complete XSTS so gamertag/xuid are populated
                self.get_creds()
                self._notify()
                if self.on_signed_in:
                    try:
                        self.on_signed_in()
                    except Exception:
                        pass
                return

            err = j.get("error")
            if err == "authorization_pending":
                continue
            if err == "slow_down":
                interval += 5
                continue
            if code == 0 or code >= 500:
                continue
            with self._lock:
                if self._device_flow is flow:
                    self._device_flow = None
                    self.status = "ok" if self.rt else "needed"
                    self.reason = str(err or f"HTTP {code}")
            self._notify()
            return

    # ---- Token Chain (Refresh -> User Auth -> XSTS) --------------------------

    def invalidate(self) -> None:
        with self._lock:
            self.user = None
            self.xsts = None

    def get_creds(self) -> Optional[Dict[str, str]]:
        """Return {'header', 'uhs', 'xsts', 'xuid', 'gamertag'} or None."""
        with self._token_lock:
            now = time.time()
            with self._lock:
                if self.status != "ok" or not self.rt:
                    return None
                if self.xsts and self.user and now < self.xsts["na"] - self.MARGIN:
                    uhs = self.xsts["uhs"] or self.user["uhs"]
                    return {
                        "header": f"XBL3.0 x={uhs};{self.xsts['token']}",
                        "uhs": uhs,
                        "xsts": self.xsts["token"],
                        "xuid": self.xuid,
                        "gamertag": self.gamertag,
                    }
                need_refresh = not (self.access and now < self.access["exp"] - self.ACCESS_MARGIN)
                need_user = not (self.user and now < self.user["na"] - self.MARGIN)

            if need_refresh:
                if not self._refresh_msa():
                    return None
                need_user = True
            if need_user:
                if not self._auth_user():
                    return None
            if not self._auth_xsts():
                return None

            with self._lock:
                if not self.xsts or not self.user:
                    return None
                uhs = self.xsts["uhs"] or self.user["uhs"]
                return {
                    "header": f"XBL3.0 x={uhs};{self.xsts['token']}",
                    "uhs": uhs,
                    "xsts": self.xsts["token"],
                    "xuid": self.xuid,
                    "gamertag": self.gamertag,
                }

    def get_smartglass_creds(self) -> Optional[Tuple[str, str]]:
        creds = self.get_creds()
        if creds and creds.get("uhs") and creds.get("xsts"):
            return creds["uhs"], creds["xsts"]
        return None

    def _refresh_msa(self) -> bool:
        with self._lock:
            cid, mode = self.effective_client()
            rt = self.rt
        if not rt:
            return False
        _, token_url, scope, _ = self._mode_endpoints(mode)
        body = urllib.parse.urlencode(
            [
                ("client_id", cid),
                ("grant_type", "refresh_token"),
                ("refresh_token", rt),
                ("scope", scope),
            ]
        ).encode("utf-8")
        code, j, _ = _http_json(
            "POST",
            token_url,
            headers={"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"},
            body=body,
        )
        j = j if isinstance(j, dict) else {}
        if 200 <= code < 300 and j.get("access_token"):
            now = time.time()
            with self._lock:
                if j.get("refresh_token") and j["refresh_token"] != self.rt:
                    self.rt = str(j["refresh_token"])
                self.rt_at = now
                self.client_mode = mode
                self.rt_client_id = cid
                self._persist_auth()
                self.access = {
                    "token": str(j["access_token"]),
                    "exp": now + float(j.get("expires_in") or 3600),
                    "mode": mode,
                }
            return True
        if 400 <= code < 500 and code != 429:
            err = str(j.get("error") or f"HTTP {code}")
            with self._lock:
                self.status = "needed"
                self.reason = f"Refresh token rejected ({err})"
                self.access = self.user = self.xsts = None
            self._notify()
        return False

    def _auth_user(self) -> bool:
        with self._lock:
            if not self.access:
                return False
            mode = self.access.get("mode") or self.client_mode or self.effective_client()[1]
            token = self.access["token"]
            candidates = self._ticket_candidates(mode)

        tried: List[str] = []
        for idx, cand in enumerate(candidates):
            label, prefix, contract = cand
            payload = json.dumps(
                {
                    "RelyingParty": "http://auth.xboxlive.com",
                    "TokenType": "JWT",
                    "Properties": {
                        "AuthMethod": "RPS",
                        "SiteName": "user.auth.xboxlive.com",
                        "RpsTicket": _format_rps_ticket(token, prefix),
                    },
                }
            ).encode("utf-8")
            code, j, raw, resp_headers = _http_json_ex(
                "POST",
                USER_AUTH_URL,
                headers={
                    "x-xbl-contract-version": contract,
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                },
                body=payload,
            )
            j = j if isinstance(j, dict) else {}
            na = parse_iso_epoch(j.get("NotAfter"))
            xui = ((j.get("DisplayClaims") or {}).get("xui") or [{}])[0]
            uhs = xui.get("uhs") if isinstance(xui, dict) else None
            if 200 <= code < 300 and j.get("Token") and na and uhs:
                with self._lock:
                    self.rps_pref[mode] = cand
                    self.user = {"token": str(j["Token"]), "uhs": str(uhs), "na": na}
                self._log("debug", f"user.auth ok ({mode} mode, {label})")
                return True

            if code in (400, 401, 403):
                xerr, detail = _extract_xbl_diag(j, raw, resp_headers)
                tried.append(f"{label}:HTTP{code}" + (f"/{xerr}" if xerr else ""))
                known = XERR_MAP.get(xerr) if xerr else None
                if known:
                    self._log(
                        "warn",
                        f"user.auth refused (HTTP {code}, format={label}, xerr={xerr}, detail={detail or 'empty'})",
                    )
                    with self._lock:
                        self.status = "needed"
                        self.reason = known
                        self.access = self.user = self.xsts = None
                    self._notify()
                    return False

                if idx + 1 < len(candidates):
                    next_label = candidates[idx + 1][0]
                    self._log(
                        "debug",
                        f"user.auth HTTP {code} with {label} (xerr={xerr or 'none'}, detail={detail or 'empty'}); trying {next_label}",
                    )
                    continue

                self._log(
                    "warn",
                    f"user.auth refused after {len(candidates)} formats "
                    f"({', '.join(tried)}; detail={detail or 'empty'})",
                )
                msg = f"Xbox Live refused the Microsoft sign-in (HTTP {code}"
                if xerr:
                    msg += f", XErr {xerr}"
                if detail:
                    msg += f": {detail}"
                msg += ")"
                if code == 403:
                    msg += "; if this persists, set an Entra ID OAuth Client ID Override"
                with self._lock:
                    if code == 403 and xerr == "00000005":
                        self.rt = None
                        self.rt_at = None
                        self.rt_client_id = None
                        self._persist_auth()
                    self.status = "needed"
                    self.reason = msg
                    self.access = self.user = self.xsts = None
                self._notify()
                return False

            # Network or 5xx error: do not wipe access token
            return False
        return False

    def _auth_xsts(self) -> bool:
        with self._lock:
            if not self.user:
                return False
            user_token = self.user["token"]
            user_uhs = self.user["uhs"]
        payload = json.dumps(
            {
                "RelyingParty": "http://xboxlive.com",
                "TokenType": "JWT",
                "Properties": {"UserTokens": [user_token], "SandboxId": "RETAIL"},
            }
        ).encode("utf-8")
        code, j, raw, resp_headers = _http_json_ex(
            "POST",
            XSTS_URL,
            headers={
                "x-xbl-contract-version": "1",
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            body=payload,
        )
        j = j if isinstance(j, dict) else {}
        na = parse_iso_epoch(j.get("NotAfter"))
        if 200 <= code < 300 and j.get("Token") and na:
            xui = ((j.get("DisplayClaims") or {}).get("xui") or [{}])[0]
            uhs = (xui.get("uhs") if isinstance(xui, dict) else None) or user_uhs
            gtg = xui.get("gtg") if isinstance(xui, dict) else None
            xid = xui.get("xid") if isinstance(xui, dict) else None
            changed = False
            with self._lock:
                self.xsts = {"token": str(j["Token"]), "uhs": str(uhs), "na": na}
                if gtg and str(gtg) != self.gamertag:
                    self.gamertag = str(gtg)
                    self.profile["gamertag"] = self.gamertag
                    changed = True
                if xid and str(xid) != self.xuid:
                    self.xuid = str(xid)
                    self.profile["xuid"] = self.xuid
                    changed = True
                if changed:
                    self._persist_auth()
            if changed:
                self._notify()
            return True
        if code in (401, 403):
            xerr, detail = _extract_xbl_diag(j, raw, resp_headers)
            self._log(
                "warn",
                f"xsts refused (HTTP {code}, xerr={xerr or 'none'}, detail={detail or 'empty'})",
            )
            reason = XERR_MAP.get(xerr) if xerr else None
            if not reason:
                reason = "Xbox Live refused the account" + (f", XErr {xerr}" if xerr else "")
            with self._lock:
                self.status = "needed"
                self.reason = reason
                self.access = self.user = self.xsts = None
            self._notify()
        return False

    def _xbl_request(
        self,
        method: str,
        url: str,
        extra_headers: Dict[str, str],
        body_obj: Optional[Any] = None,
        reauth: bool = False,
    ) -> Tuple[int, Optional[Any], str]:
        creds = self.get_creds()
        if not creds:
            return 0, None, "Not signed in"
        headers = {"Authorization": creds["header"], "Accept": "application/json"}
        headers.update(extra_headers)
        body = None
        if body_obj is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(body_obj).encode("utf-8")
        code, j, raw = _http_json(method, url, headers=headers, body=body)
        if code == 401 and not reauth:
            self.invalidate()
            return self._xbl_request(method, url, extra_headers, body_obj, reauth=True)
        return code, j, raw

    # ---- XCCS v4 (Consoles, Storage, Installed Apps, Launch, Power) ----------

    def _xccs_request(self, method: str, path: str, body_obj: Optional[Any] = None) -> Tuple[int, Optional[Any], str]:
        return self._xbl_request(
            method,
            XCCS_BASE + path,
            {"x-xbl-contract-version": "4", "skillplatform": "RemoteManagement"},
            body_obj,
        )

    def _update_storage_from_raw(self, raw_drives: List[Dict[str, Any]]) -> Dict[str, Any]:
        drives = []
        for d in raw_drives:
            if not isinstance(d, dict):
                continue
            free_b = float(d.get("freeSpaceBytes") or 0)
            total_b = float(d.get("totalSpaceBytes") or 0)
            free_gb = round(free_b / BYTES_PER_GB, 1)
            total_gb = round(total_b / BYTES_PER_GB, 1)
            free_pct = int(round((free_b / total_b) * 100)) if total_b > 0 else 0
            drives.append(
                {
                    "id": str(d.get("storageDeviceId") or ""),
                    "name": str(d.get("storageDeviceName") or "Storage"),
                    "isDefault": bool(d.get("isDefault")),
                    "freeGb": free_gb,
                    "totalGb": total_gb,
                    "freePct": free_pct,
                }
            )
        default_drive = next((d for d in drives if d["isDefault"]), drives[0] if drives else None)
        parts = []
        if default_drive:
            parts.append(f"{default_drive['name']}: {default_drive['freeGb']:.1f} GB free ({default_drive['freePct']}%)")
        for d in drives:
            if d is not default_drive:
                parts.append(f"{d['name']}: {d['freeGb']:.1f} GB free ({d['freePct']}%)")
        summary = {
            "freeGb": default_drive["freeGb"] if default_drive else 0,
            "totalGb": default_drive["totalGb"] if default_drive else 0,
            "freePct": default_drive["freePct"] if default_drive else 0,
            "low": bool(default_drive and default_drive["freeGb"] < self.storage_threshold_gb),
            "text": ", ".join(parts),
            "drives": drives,
        }
        with self._lock:
            self.storage = summary
        return summary

    def list_devices(self, target_live_id: Optional[str] = None) -> Tuple[bool, List[Dict[str, Any]]]:
        code, j, _ = self._xccs_request("GET", "/lists/devices?queryCurrentDevice=false&includeStorageDevices=true")
        if not (200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("result"), list)):
            return False, []
        out = []
        matched_storage = None
        for d in j["result"]:
            if not isinstance(d, dict):
                continue
            ctype, mkey = normalize_console_type(d.get("consoleType"))
            did = str(d.get("id") or "")
            out.append(
                {
                    "id": did,
                    "name": str(d.get("name") or did).strip(),
                    "model": ctype,
                    "modelKey": mkey,
                    "powerState": str(d.get("powerState") or "Unknown"),
                    "remoteEnabled": str(d.get("remoteManagementEnabled", "")).lower() == "true",
                }
            )
            sdevs = d.get("storageDevices")
            if isinstance(sdevs, list) and sdevs:
                if target_live_id and did.upper() == target_live_id.upper():
                    matched_storage = sdevs
                elif matched_storage is None and not target_live_id:
                    matched_storage = sdevs
        with self._lock:
            self.devices = out
        if matched_storage:
            self._update_storage_from_raw(matched_storage)
        return True, out

    def poll_storage(self, live_id: str) -> Tuple[bool, Dict[str, Any]]:
        if not live_id:
            return False, self.storage
        code, j, _ = self._xccs_request("GET", "/lists/storageDevices?deviceId=" + urllib.parse.quote(live_id))
        if 200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("result"), list) and j["result"]:
            return True, self._update_storage_from_raw(j["result"])
        ok, _ = self.list_devices(target_live_id=live_id)
        return ok, self.storage

    def list_installed_apps(self, live_id: str) -> Tuple[bool, Any]:
        if not live_id:
            return False, "Live ID is empty"
        with self._lock:
            self.library["loading"] = True
        code, j, raw = self._xccs_request("GET", "/lists/installedApps?deviceId=" + urllib.parse.quote(live_id))
        if not (200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("result"), list)):
            with self._lock:
                self.library["loading"] = False
            return False, f"HTTP {code}: {redact(raw[:100])}"

        games, apps, all_items = [], [], []
        for raw_item in j["result"]:
            if not isinstance(raw_item, dict):
                continue
            pid = str(raw_item.get("oneStoreProductId") or raw_item.get("productId") or "")
            ctype = str(raw_item.get("contentType") or "")
            name = str(raw_item.get("name") or "")
            aumid = str(raw_item.get("aumid") or "")
            tid = raw_item.get("titleId")
            is_game = classify_is_game(
                {
                    "title_id": tid,
                    "aumid": aumid,
                    "name": name,
                    "is_game": bool(raw_item.get("isGame")) or ctype.lower() == "game",
                    "content_type": ctype,
                }
            )
            size_bytes = float(raw_item.get("sizeInBytes") or 0)
            art = self.get_cached_art(pid) or (self.get_cached_art(str(tid)) if tid else "") or ""
            item = {
                "id": pid,
                "name": name,
                "titleId": int(tid) if isinstance(tid, (int, float)) or (isinstance(tid, str) and tid.isdigit()) else 0,
                "aumid": aumid,
                "art": art,
                "isGame": is_game,
                "sizeGb": round(size_bytes / BYTES_PER_GB, 1) if size_bytes > 0 else 0,
            }
            all_items.append(item)
            if is_game:
                games.append(item)
            else:
                apps.append(item)

        games.sort(key=lambda x: x["name"].lower())
        apps.sort(key=lambda x: x["name"].lower())
        all_items.sort(key=lambda x: x["name"].lower())
        with self._lock:
            self.library = {
                "loading": False,
                "updatedAt": int(time.time()),
                "games": games,
                "apps": apps,
                "all": all_items,
            }
        # Resolve DisplayCatalog artwork for titles missing art
        missing_ids = [it["id"] for it in all_items if it["id"] and not it["art"]]
        if missing_ids:
            art_map = self.resolve_display_catalog_art(missing_ids)
            if art_map:
                with self._lock:
                    for it in self.library["all"]:
                        if it["id"] in art_map:
                            it["art"] = art_map[it["id"]]
        return True, self.library

    def send_xccs_command(
        self, live_id: str, cmd_type: str, cmd_name: str, parameters: Optional[List[Dict[str, Any]]] = None
    ) -> Tuple[bool, str]:
        if not live_id:
            return False, "Live ID is empty"
        body = {
            "destination": "Xbox",
            "type": cmd_type,
            "command": cmd_name,
            "sessionId": self.store.get_session_id(),
            "sourceId": "com.microsoft.smartglass",
            "parameters": parameters if parameters is not None else [{}],
            "linkedXboxId": live_id.upper(),
        }
        max_tries = len(self.XCCS_RETRY_GAPS) + 1
        for attempt in range(max_tries):
            code, j, raw = self._xccs_request("POST", "/commands", body)
            j = j if isinstance(j, dict) else {}
            st_obj = j.get("status") if isinstance(j.get("status"), dict) else {}
            ec = st_obj.get("errorCode")
            em = st_obj.get("errorMessage") or j.get("message") or ""
            if 200 <= code < 300 and (ec is None or ec == "OK"):
                self._log("info", f"XCCS {cmd_type}/{cmd_name} -> OK")
                return True, "OK"
            retryable = (code == 0 or code >= 500 or code == 429 or ec == "ErrorCallingWNS")
            raw_diag = f"HTTP {code}, errorCode={ec or 'none'}" + (
                f", errorMessage={_scrub_diag(str(em), 100)}" if em else ""
            )
            if retryable and attempt + 1 < max_tries:
                gap = float(self.XCCS_RETRY_GAPS[attempt])
                self._log(
                    "info",
                    f"XCCS {cmd_type}/{cmd_name} retry {attempt + 1}/{max_tries - 1} in {gap:.0f}s ({raw_diag})",
                )
                time.sleep(gap)
                continue
            reason = XCCS_ERRORS.get(ec, str(ec)) if ec else f"HTTP {code}: {_scrub_diag(raw, 80)}"
            self._log("warn", f"XCCS {cmd_type}/{cmd_name} failed: {reason} ({raw_diag})")
            return False, reason
        return False, "Command failed"

    def launch_app(self, live_id: str, product_id: str) -> Tuple[bool, str]:
        if not product_id:
            return False, "Missing product ID"
        if "://" in product_id:
            return self.send_xccs_command(live_id, "Shell", "ActivateApplicationWithUri", [{"uri": product_id}])
        return self.send_xccs_command(
            live_id, "Shell", "ActivateApplicationWithOneStoreProductId", [{"oneStoreProductId": product_id}]
        )

    def wake_up(self, live_id: str) -> Tuple[bool, str]:
        return self.send_xccs_command(live_id, "Power", "WakeUp", [{}])

    def turn_off(self, live_id: str) -> Tuple[bool, str]:
        return self.send_xccs_command(live_id, "Power", "TurnOff", [{}])

    def reboot(self, live_id: str) -> Tuple[bool, str]:
        return self.send_xccs_command(live_id, "Power", "Reboot", [{}])

    def media_command(self, live_id: str, cmd_name: str) -> Tuple[bool, str]:
        mapped = XCCS_MEDIA_COMMANDS.get(cmd_name)
        if not mapped:
            return False, f"Unsupported cloud media command: {cmd_name}"
        return self.send_xccs_command(live_id, "Media", mapped, [{}])

    # ---- DisplayCatalog Artwork Cache & TitleHub -----------------------------

    def _prune_art_cache(self) -> None:
        now = time.time()
        valid = []
        for k, v in list(self.artwork_cache.items()):
            if not isinstance(v, dict) or not v.get("url") or (now - float(v.get("ts") or 0)) > ART_CACHE_TTL_SEC:
                self.artwork_cache.pop(k, None)
            else:
                valid.append((k, float(v.get("used") or v.get("ts") or 0)))
        if len(valid) > MAX_ART_CACHE:
            valid.sort(key=lambda kv: kv[1], reverse=True)
            for k, _ in valid[MAX_ART_CACHE:]:
                self.artwork_cache.pop(k, None)

    def get_cached_art(self, key: str) -> Optional[str]:
        if not key:
            return None
        with self._lock:
            entry = self.artwork_cache.get(str(key))
            if not isinstance(entry, dict) or not entry.get("url"):
                return None
            if (time.time() - float(entry.get("ts") or 0)) > ART_CACHE_TTL_SEC:
                self.artwork_cache.pop(str(key), None)
                return None
            entry["used"] = time.time()
            return str(entry["url"])

    @staticmethod
    def _pick_best_image(images: Any) -> Optional[str]:
        if not isinstance(images, list):
            return None
        by_purpose: Dict[str, str] = {}
        fallback = None
        for img in images:
            if not isinstance(img, dict):
                continue
            uri = img.get("Uri") or img.get("url") or img.get("uri")
            if not isinstance(uri, str) or not uri:
                continue
            if uri.startswith("//"):
                uri = "https:" + uri
            if fallback is None:
                fallback = uri
            purpose = img.get("ImagePurpose") or img.get("type")
            if isinstance(purpose, str) and purpose not in by_purpose:
                by_purpose[purpose] = uri
        for p in IMAGE_PRIORITY:
            if p in by_purpose:
                return by_purpose[p]
        return fallback

    def resolve_display_catalog_art(self, product_ids: List[str]) -> Dict[str, str]:
        art_map: Dict[str, str] = {}
        missing: List[str] = []
        seen = set()
        for raw_pid in product_ids:
            pid = str(raw_pid or "").strip()
            if not pid or pid in seen:
                continue
            seen.add(pid)
            cached = self.get_cached_art(pid)
            if cached:
                art_map[pid] = cached
            else:
                missing.append(pid)
        if not missing:
            return art_map

        dirty = False
        now = time.time()
        for i in range(0, len(missing), 20):
            batch = missing[i : i + 20]
            url = (
                f"{DISPLAY_CATALOG_URL}?bigIds={urllib.parse.quote(','.join(batch))}"
                "&market=US&languages=en-us&MS-CV=DGU1mcuYo0WMMp+F.1"
            )
            code, j, _ = _http_json("GET", url, headers={"Accept": "application/json"})
            if 200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("Products"), list):
                for prod in j["Products"]:
                    if not isinstance(prod, dict) or not prod.get("ProductId"):
                        continue
                    lps = prod.get("LocalizedProperties")
                    lp = lps[0] if isinstance(lps, list) and lps else {}
                    uri = self._pick_best_image(lp.get("Images") if isinstance(lp, dict) else None)
                    if uri:
                        pid = str(prod["ProductId"])
                        art_map[pid] = uri
                        with self._lock:
                            self.artwork_cache[pid] = {"url": uri, "ts": now, "used": now}
                        dirty = True
        if dirty:
            with self._lock:
                self._prune_art_cache()
                self.store.set("artwork_cache", self.artwork_cache)
        return art_map

    def resolve_title(self, title_id: int) -> Optional[Dict[str, Any]]:
        creds = self.get_creds()
        if not creds or not creds.get("xuid"):
            return None
        tid_str = str(title_id)
        url = TITLEHUB_BATCH_URL.format(xuid=urllib.parse.quote(creds["xuid"]))
        code, j, _ = self._xbl_request(
            "POST",
            url,
            {"x-xbl-contract-version": "2", "Accept-Language": "en-US"},
            {"titleIds": [tid_str]},
        )
        if 200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("titles"), list) and j["titles"]:
            t = j["titles"][0]
            if isinstance(t, dict):
                name = str(t.get("name") or "")
                art = t.get("displayImage") or self._pick_best_image(t.get("images")) or ""
                if isinstance(art, str) and art.startswith("//"):
                    art = "https:" + art
                is_g = classify_is_game({"title_id": tid_str, "name": name, "content_type": t.get("type")})
                if art:
                    now = time.time()
                    with self._lock:
                        self.artwork_cache[tid_str] = {"url": art, "ts": now, "used": now}
                        self._prune_art_cache()
                        self.store.set("artwork_cache", self.artwork_cache)
                return {"title_id": title_id, "name": name, "art": art, "is_game": is_g}
        return None

    # ---- Profile, Friends (PeopleHub + UserPresence), Achievements -----------

    def fetch_profile(self) -> bool:
        creds = self.get_creds()
        if not creds or not creds.get("xuid"):
            return False
        url = PROFILE_URL.format(xuid=urllib.parse.quote(creds["xuid"]))
        code, j, _ = self._xbl_request("GET", url, {"x-xbl-contract-version": "2", "Accept-Language": "en-US"})
        if not (200 <= code < 300 and isinstance(j, dict)):
            return False
        users = j.get("profileUsers")
        pu = users[0] if isinstance(users, list) and users else {}
        settings = {}
        for item in pu.get("settings") or []:
            if isinstance(item, dict) and item.get("id"):
                settings[item["id"]] = item.get("value")
        xuid = str(pu.get("id") or creds["xuid"])
        gtg = (
            settings.get("UniqueModernGamertag")
            or settings.get("ModernGamertag")
            or settings.get("Gamertag")
            or settings.get("GameDisplayName")
            or creds.get("gamertag")
            or self.gamertag
        )
        with self._lock:
            self.xuid = xuid
            self.gamertag = str(gtg or "")
            self.profile = {
                "xuid": xuid,
                "gamertag": self.gamertag,
                "gamerpic": str(settings.get("GameDisplayPicRaw") or ""),
                "gamerscore": int(settings.get("Gamerscore") or 0),
            }
            self._persist_auth()
        return True

    def fetch_friends(self) -> bool:
        code, j, _ = self._xbl_request(
            "GET", PEOPLEHUB_URL, {"x-xbl-contract-version": "5", "Accept-Language": "en-US"}
        )
        if not (200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("people"), list)):
            return False
        online, all_offline = [], []
        for p in j["people"]:
            if not isinstance(p, dict) or not p.get("xuid"):
                continue
            state = str(p.get("presenceState") or "Offline")
            dev = ""
            pdevs = p.get("presenceDevices")
            pdet = p.get("presenceDetails")
            if isinstance(pdevs, list) and pdevs:
                dev = DEVICE_LABELS.get(str(pdevs[0]), str(pdevs[0]))
            elif isinstance(pdet, list) and pdet and isinstance(pdet[0], dict):
                raw_dev = str(pdet[0].get("Device") or "")
                dev = DEVICE_LABELS.get(raw_dev, raw_dev)
            raw_last_seen = str(p.get("lastSeenDateTimeUtc") or "")
            last_seen = parse_iso_epoch(raw_last_seen) or 0.0
            is_online_or_away = state in ("Online", "Away")
            last_seen_text = "" if is_online_or_away else format_last_seen(last_seen)
            raw_presence_text = str(p.get("presenceText") or "")
            if is_online_or_away:
                display_text = raw_presence_text or state
            else:
                display_text = last_seen_text or raw_presence_text or "Offline"
            gtg = str(p.get("modernGamertag") or p.get("gamertag") or p.get("displayName") or "")
            entry = {
                "xuid": str(p["xuid"]),
                "gamertag": gtg,
                "gamerpic": str(p.get("displayPicRaw") or ""),
                "state": state,
                "statusText": display_text,
                "presenceText": display_text,
                "lastSeen": "" if is_online_or_away else raw_last_seen,
                "lastSeenText": last_seen_text,
                "device": dev,
                "_last_seen": last_seen,
            }
            if is_online_or_away:
                online.append(entry)
            else:
                all_offline.append(entry)

        online.sort(key=lambda x: x["gamertag"].lower())
        all_offline.sort(key=lambda x: (-x["_last_seen"], x["gamertag"].lower()))
        capped_offline = all_offline[:MAX_OFFLINE_FRIENDS]
        more_count = max(0, len(all_offline) - MAX_OFFLINE_FRIENDS)

        # Strip internal sort key
        def clean(lst: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
            return [{k: v for k, v in item.items() if k != "_last_seen"} for item in lst]

        with self._lock:
            self.friends = {
                "online": clean(online),
                "offline": clean(capped_offline),
                "offlineMoreCount": more_count,
            }
        self._poll_monitored_gamers()
        return True

    def _poll_monitored_gamers(self) -> None:
        """Populate Gamer 1 (self) + up to 3 friends via UserPresence batch API."""
        candidates: List[Tuple[str, str]] = []
        with self._lock:
            if self.xuid and self.gamertag:
                candidates.append((self.xuid, self.gamertag))
            for fr in self.friends["online"][:3]:
                if len(candidates) >= 4:
                    break
                if fr["xuid"] != self.xuid:
                    candidates.append((fr["xuid"], fr["gamertag"]))
        if not candidates:
            return
        xuids = [c[0] for c in candidates]
        code, j, _ = self._xbl_request(
            "POST",
            PRESENCE_BATCH_URL,
            {"x-xbl-contract-version": "3", "Accept-Language": "en-US"},
            {"users": xuids, "level": "all"},
        )
        by_xuid: Dict[str, Dict[str, Any]] = {}
        if 200 <= code < 300 and isinstance(j, list):
            for entry in j:
                if isinstance(entry, dict) and entry.get("xuid"):
                    by_xuid[str(entry["xuid"])] = entry

        slots = []
        for idx, (xuid, gtg) in enumerate(candidates, 1):
            entry = by_xuid.get(xuid, {})
            state = str(entry.get("state") or "Offline")
            is_online = state in ("Online", "Away")
            best_dev, best_name, best_game, best_score = "", "", False, -1
            if is_online and isinstance(entry.get("devices"), list):
                for dev in entry["devices"]:
                    if not isinstance(dev, dict):
                        continue
                    dlabel = DEVICE_LABELS.get(str(dev.get("type") or ""), str(dev.get("type") or ""))
                    if not best_dev and dlabel:
                        best_dev = dlabel
                    for t in dev.get("titles") or []:
                        if not isinstance(t, dict):
                            continue
                        score = (10 if t.get("state") == "Active" else 0) + (5 if t.get("placement") == "Full" else 0)
                        is_g = classify_is_game({"title_id": t.get("id"), "name": t.get("name")})
                        if is_g:
                            score += 20
                        if score > best_score:
                            best_score = score
                            best_dev = dlabel
                            best_name = str(t.get("name") or "")
                            best_game = is_g
            if not is_online:
                st_text = "Offline"
            elif best_game and best_name:
                st_text = f"Playing {best_name}" + (f" on {best_dev}" if best_dev else "")
            elif best_name:
                st_text = f"Using {best_name}" + (f" on {best_dev}" if best_dev else "")
            else:
                st_text = "Online" + (f" on {best_dev}" if best_dev else "")
            slots.append(
                {
                    "slot": idx,
                    "enabled": True,
                    "gamertag": gtg,
                    "online": is_online,
                    "gaming": best_game,
                    "playing": best_name,
                    "device": best_dev,
                    "statusText": st_text,
                }
            )
        with self._lock:
            self.gamers = slots

    def _prune_seen_achievements(self) -> None:
        if len(self._ach_seen) <= self.MAX_SEEN_ACHIEVEMENTS:
            return
        ordered = sorted(self._ach_seen.items(), key=lambda kv: kv[1], reverse=True)
        self._ach_seen = dict(ordered[: self.MAX_SEEN_ACHIEVEMENTS])

    @staticmethod
    def _parse_achievement_item(a: Dict[str, Any], title_name: str) -> Dict[str, Any]:
        gs = 0
        for r in a.get("rewards") or []:
            if isinstance(r, dict) and str(r.get("type") or "").lower() == "gamerscore":
                gs = int(r.get("value") or 0)
        icon = ""
        for m in a.get("mediaAssets") or []:
            if isinstance(m, dict) and str(m.get("type") or "").lower() == "icon" and m.get("url"):
                icon = str(m["url"])
                break
        rar = a.get("rarity") if isinstance(a.get("rarity"), dict) else {}
        rarity = (
            f"{float(rar['currentPercentage']):.1f}%"
            if rar.get("currentPercentage") is not None
            else str(rar.get("currentCategory") or "")
        )
        assoc = a.get("titleAssociations")
        assoc_name = assoc[0].get("name") if isinstance(assoc, list) and assoc and isinstance(assoc[0], dict) else ""
        return {
            "name": str(a.get("name") or ""),
            "game": str(assoc_name or title_name or ""),
            "description": str(a.get("description") or a.get("lockedDescription") or ""),
            "gamerscore": gs,
            "rarity": rarity,
            "iconUrl": icon,
        }

    def poll_achievements(self, now_epoch: Optional[float] = None) -> List[Dict[str, Any]]:
        """Two-step achievement polling with baseline, pre-sign-in, and >1h age filtering."""
        creds = self.get_creds()
        if not creds or not creds.get("xuid"):
            return []
        url = TITLEHUB_HISTORY_URL.format(xuid=urllib.parse.quote(creds["xuid"]))
        code, j, _ = self._xbl_request("GET", url, {"x-xbl-contract-version": "2", "Accept-Language": "en-US"})
        if not (200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("titles"), list)):
            return []

        now = float(now_epoch if now_epoch is not None else time.time())
        titles = j["titles"]

        if not self._ach_baselined:
            with self._lock:
                for t in titles:
                    if isinstance(t, dict) and t.get("titleId"):
                        ach_obj = t.get("achievement") if isinstance(t.get("achievement"), dict) else {}
                        self._ach_counts[str(t["titleId"])] = int(ach_obj.get("currentAchievements") or 0)
                self._ach_baselined = True
                need_display = self.last_achievement is None
            if need_display:
                self.fetch_recent_achievement()
            return []

        changed: List[Tuple[str, str]] = []
        with self._lock:
            for t in titles:
                if not isinstance(t, dict) or not t.get("titleId"):
                    continue
                tid = str(t["titleId"])
                ach_obj = t.get("achievement") if isinstance(t.get("achievement"), dict) else {}
                cur = int(ach_obj.get("currentAchievements") or 0)
                prev = self._ach_counts.get(tid, 0)
                if cur > prev:
                    changed.append((tid, str(t.get("name") or "")))
                self._ach_counts[tid] = cur

        if not changed:
            return []

        fresh_with_ts: List[Tuple[float, Dict[str, Any]]] = []
        for tid, tname in changed:
            aurl = ACHIEVEMENTS_URL.format(xuid=urllib.parse.quote(creds["xuid"]), title_id=urllib.parse.quote(tid))
            acode, aj, _ = self._xbl_request("GET", aurl, {"x-xbl-contract-version": "2", "Accept-Language": "en-US"})
            if not (200 <= acode < 300 and isinstance(aj, dict) and isinstance(aj.get("achievements"), list)):
                continue
            with self._lock:
                signed_in_at = self.signed_in_at
                for a in aj["achievements"]:
                    if not isinstance(a, dict):
                        continue
                    if a.get("progressState") != "Achieved" and not a.get("unlocked"):
                        continue
                    prog = a.get("progression") if isinstance(a.get("progression"), dict) else {}
                    ts = parse_iso_epoch(prog.get("timeUnlocked") or a.get("timeUnlocked"))
                    key = f"{tid}:{a.get('id') or a.get('name') or ''}"
                    if not ts or key in self._ach_seen:
                        continue
                    self._ach_seen[key] = ts
                    after_signin = (signed_in_at is None) or (ts >= signed_in_at)
                    recent_enough = (now - ts) <= self.ACHIEVEMENT_MAX_AGE_SEC
                    if after_signin and recent_enough:
                        fresh_with_ts.append((ts, self._parse_achievement_item(a, tname)))
                self._prune_seen_achievements()

        fresh_with_ts.sort(key=lambda pair: pair[0])
        fresh = [item for _, item in fresh_with_ts]
        if fresh:
            with self._lock:
                self.last_achievement = fresh[-1]
                self.store.set("last_achievement", fresh[-1])
        return fresh

    def fetch_recent_achievement(self) -> bool:
        creds = self.get_creds()
        if not creds or not creds.get("xuid"):
            return False
        url = TITLEHUB_HISTORY_URL.format(xuid=urllib.parse.quote(creds["xuid"]))
        code, j, _ = self._xbl_request("GET", url, {"x-xbl-contract-version": "2", "Accept-Language": "en-US"})
        if not (200 <= code < 300 and isinstance(j, dict) and isinstance(j.get("titles"), list)):
            return False
        for t in j["titles"]:
            if not isinstance(t, dict) or not t.get("titleId"):
                continue
            ach_obj = t.get("achievement") or {}
            if not isinstance(ach_obj, dict) or int(ach_obj.get("currentAchievements") or 0) <= 0:
                continue
            tid = str(t["titleId"])
            tname = str(t.get("name") or "")
            aurl = ACHIEVEMENTS_URL.format(xuid=urllib.parse.quote(creds["xuid"]), title_id=urllib.parse.quote(tid))
            acode, aj, _ = self._xbl_request("GET", aurl, {"x-xbl-contract-version": "2", "Accept-Language": "en-US"})
            if not (200 <= acode < 300 and isinstance(aj, dict) and isinstance(aj.get("achievements"), list)):
                continue
            best = None
            best_epoch = -1.0
            for a in aj["achievements"]:
                if not isinstance(a, dict):
                    continue
                if a.get("progressState") != "Achieved" and not a.get("unlocked"):
                    continue
                prog = a.get("progression") if isinstance(a.get("progression"), dict) else {}
                ts = parse_iso_epoch(prog.get("timeUnlocked") or a.get("timeUnlocked")) or 0.0
                if ts >= best_epoch:
                    best_epoch = ts
                    best = self._parse_achievement_item(a, tname)
            if best:
                with self._lock:
                    self.last_achievement = best
                    self.store.set("last_achievement", best)
                return True
        return False


# ==============================================================================
# Local Bridge Coordinator (Connects WebView UI <-> SmartGlass + Xbox Live)
# ==============================================================================

class LocalBridge:
    """Bridges Control4 WebView XBOX_CMD/XBOX_UI envelopes to live SmartGlass + Xbox Live."""

    POWER_WATCH_DELAYS = (2.0, 5.0, 10.0, 20.0, 30.0)
    PRESENCE_POLL_SEC = 3.0
    STORAGE_POLL_SEC = 900.0
    STORAGE_OPEN_MIN_GAP_SEC = 60.0
    FRIENDS_IDLE_POLL_SEC = 1800.0
    FRIENDS_OPEN_POLL_SEC = 60.0
    GAMERS_POLL_SEC = 30.0
    ACHIEVEMENTS_GAMING_POLL_SEC = 60.0
    ACHIEVEMENTS_IDLE_POLL_SEC = 900.0
    CLOUD_TICK_SEC = 5.0

    def __init__(
        self,
        ip: Optional[str] = None,
        xbox_port: int = 5050,
        live_id: Optional[str] = None,
        client_id: Optional[str] = None,
        state_file: Optional[str] = None,
        verbose: bool = False,
        settle_sec: Optional[float] = None,
    ):
        self.verbose = verbose
        self.store = StateStore(state_file)
        self._lock = threading.RLock()
        self._stop_ev = threading.Event()
        self._cloud_wake = threading.Event()
        self._power_watch_gen = 0
        self._monitor_thread: Optional[threading.Thread] = None
        self._cloud_thread: Optional[threading.Thread] = None
        self._people_tab_open = False
        self._last_storage_poll = 0.0
        self._last_friends_poll = 0.0
        self._last_gamers_poll = 0.0
        self._last_ach_poll = 0.0
        self._last_library_poll = 0.0
        self._sse_clients: Dict[str, "queue.Queue[Dict[str, Any]]"] = {}
        self._sse_lock = threading.Lock()

        cached_console = self.store.get("console") or {}
        eff_ip = ip or cached_console.get("ip")
        eff_live_id = (live_id or cached_console.get("live_id") or "").upper() or None

        self.device: Dict[str, Any] = {
            "name": cached_console.get("name") or "Xbox",
            "model": cached_console.get("model") or "Xbox Series X",
            "modelKey": cached_console.get("model_key") or "xbox_series_x",
            "osVersion": "",
            "ip": eff_ip or "",
            "liveId": eff_live_id or "",
            "powerState": "Unknown",
            "connection": "Disconnected",
            "acceptsAnonymous": True,
            "lastError": "",
        }
        self.now_playing: Dict[str, Any] = {
            "appName": "",
            "titleId": 0,
            "isGame": False,
            "art": "",
            "playbackStatus": "stopped",
            "mediaType": "none",
            "title": "",
            "subtitle": "",
            "positionSec": 0,
            "durationSec": 0,
            "rate": 1.0,
            "updatedAt": int(time.time()),
        }
        self.keyboard: Dict[str, Any] = {"active": False, "prompt": "", "maxLength": 256}
        # Simulated local room so the WebView Volume dock is live & testable
        self.room: Dict[str, Any] = {
            "roomId": 1,
            "name": "Local Room",
            "roomName": "Local Room",
            "volume": 45,
            "level": 45,
            "muted": False,
            "powerOn": True,
            "enabled": True,
            "xboxSelected": True,
            "hasVolumeControl": True,
            "disabledReason": "",
        }

        self.xbl = XboxLiveClient(
            store=self.store,
            client_id_override=client_id,
            on_change=self._on_xbl_change,
            on_signed_in=self._on_xbl_signed_in,
            log_fn=self.log,
        )
        self.sg = SmartGlassSession(
            ip=eff_ip,
            port=xbox_port,
            live_id=eff_live_id,
            auth_creds_fn=self.xbl.get_smartglass_creds,
            on_state_change=self._on_sg_state_change,
            on_console_status=self._on_console_status,
            on_media_state=self._on_media_state,
            on_media_removed=self._on_media_removed,
            on_text_state=self._on_text_state,
            on_discovery=self._on_discovery_info,
            on_auth_required=self._on_auth_required,
            log_fn=self.log,
            settle_sec=settle_sec,
        )

    def log(self, level: str, msg: str) -> None:
        if level == "debug" and not self.verbose:
            return
        ts = time.strftime("%H:%M:%S")
        print(f"[{ts}] [{level}] {redact(msg)}", flush=True)

    # ---- SSE Subscription & Envelope Broadcast -------------------------------

    def add_sse_client(self, client_id: str) -> "queue.Queue[Dict[str, Any]]":
        q: "queue.Queue[Dict[str, Any]]" = queue.Queue(maxsize=128)
        with self._sse_lock:
            self._sse_clients[client_id] = q
        return q

    def remove_sse_client(self, client_id: str) -> None:
        with self._sse_lock:
            self._sse_clients.pop(client_id, None)

    def push_ui(self, kind: str, payload: Dict[str, Any]) -> None:
        raw_json = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        b64 = base64.b64encode(raw_json).decode("ascii")
        frame = {
            "data": {
                "devicecommand": {
                    "command": "XBOX_UI",
                    "params": {
                        "param": [{"name": kind, "value": {"static": b64}}],
                    },
                }
            }
        }
        with self._sse_lock:
            queues = list(self._sse_clients.values())
        for q in queues:
            try:
                q.put_nowait(frame)
            except queue.Full:
                try:
                    q.get_nowait()
                    q.put_nowait(frame)
                except Exception:
                    pass

    def push_snapshot(self) -> None:
        self.push_ui("SNAPSHOT", self.build_snapshot())

    def push_patch(self, patch: Dict[str, Any]) -> None:
        self.push_ui("PATCH", patch)

    def push_result(self, req_id: Optional[str], ok: bool, message: str = "") -> None:
        if req_id:
            self.push_ui("RESULT", {"req": str(req_id), "ok": bool(ok), "message": str(message or "")})

    # ---- Snapshot Assembly (exact driver.lua / app.js schema) ----------------

    def build_snapshot(self) -> Dict[str, Any]:
        with self._lock:
            dev = dict(self.device)
            np = dict(self.now_playing)
            kbd = dict(self.keyboard)
            rm = dict(self.room)
        with self.xbl._lock:
            st = dict(self.xbl.storage)
            lib = {
                "loading": bool(self.xbl.library.get("loading")),
                "updatedAt": int(self.xbl.library.get("updatedAt") or 0),
                "games": [
                    {
                        "id": g["id"],
                        "name": g["name"],
                        "art": g.get("art", ""),
                        "isGame": True,
                        "sizeGb": g.get("sizeGb", 0),
                    }
                    for g in self.xbl.library.get("games", [])
                ],
                "apps": [
                    {
                        "id": a["id"],
                        "name": a["name"],
                        "art": a.get("art", ""),
                        "isGame": False,
                        "sizeGb": a.get("sizeGb", 0),
                    }
                    for a in self.xbl.library.get("apps", [])
                ],
            }
            ppl = {
                "profile": dict(self.xbl.profile),
                "lastAchievement": dict(self.xbl.last_achievement) if self.xbl.last_achievement else None,
                "gamers": list(self.xbl.gamers),
                "friends": {
                    "online": list(self.xbl.friends.get("online", [])),
                    "offline": list(self.xbl.friends.get("offline", [])),
                    "offlineMoreCount": int(self.xbl.friends.get("offlineMoreCount") or 0),
                },
            }
        return {
            "version": DRIVER_VERSION,
            "ts": int(time.time()),
            "device": dev,
            "nowPlaying": np,
            "keyboard": kbd,
            "room": rm,
            "volume": rm,
            "storage": st,
            "library": lib,
            "people": ppl,
            "auth": self.xbl.auth_view(),
        }

    # ---- SmartGlass & Xbox Live Callbacks ------------------------------------

    def _save_console_meta(self) -> None:
        with self._lock:
            self.store.set(
                "console",
                {
                    "ip": self.device["ip"],
                    "live_id": self.device["liveId"],
                    "name": self.device["name"],
                    "model": self.device["model"],
                    "model_key": self.device["modelKey"],
                },
            )

    def _on_discovery_info(self, info: Dict[str, Any]) -> None:
        with self._lock:
            if info.get("name"):
                self.device["name"] = info["name"]
            if info.get("ip"):
                self.device["ip"] = info["ip"]
            if info.get("live_id"):
                self.device["liveId"] = info["live_id"].upper()
            if "accepts_anonymous" in info:
                self.device["acceptsAnonymous"] = bool(info["accepts_anonymous"])
            self.device["powerState"] = "On"
            if self.device["lastError"].startswith(("Console did not go to sleep", "Xbox Live could not reach")):
                self.device["lastError"] = ""
            dev = dict(self.device)
        self._save_console_meta()
        self.push_patch({"device": dev})

    def _on_sg_state_change(self, state: str, text: str) -> None:
        with self._lock:
            if state == "ready":
                self.device["connection"] = "Connected"
                self.device["powerState"] = "On"
                self.device["lastError"] = ""
            elif state in ("connecting", "joining", "settling", "retrying"):
                self.device["connection"] = "Connecting"
            else:
                self.device["connection"] = "Asleep" if self.device["powerState"] == "Asleep" else "Disconnected"
            dev = dict(self.device)
        self.push_patch({"device": dev})

    def _on_auth_required(self, code: int, reason: str) -> None:
        with self._lock:
            self.device["acceptsAnonymous"] = False
            self.device["lastError"] = f"Console requires Microsoft sign-in ({reason})"
            dev = dict(self.device)
        self.push_patch({"device": dev})

    def _on_console_status(self, cs: Dict[str, Any]) -> None:
        dev_changed = False
        with self._lock:
            if cs.get("os_version") and cs["os_version"] != self.device["osVersion"]:
                self.device["osVersion"] = cs["os_version"]
                dev_changed = True
            if self.device["powerState"] != "On":
                self.device["powerState"] = "On"
                dev_changed = True
        ft = cs.get("focus_title")
        if ft:
            tid = int(ft.get("title_id") or 0)
            aum = str(ft.get("aum") or "")
            matched = None
            with self.xbl._lock:
                for item in self.xbl.library.get("all", []):
                    if (tid and item.get("titleId") == tid) or (aum and item.get("aumid") == aum):
                        matched = item
                        break
            if matched:
                name, is_g, art = matched["name"], matched["isGame"], matched.get("art", "")
            elif "dashboard" in aum.lower() or tid == 714681658:
                name, is_g, art = "Home", False, ""
            else:
                name = aum or (str(tid) if tid else "Xbox Home")
                is_g = classify_is_game({"title_id": tid, "aumid": aum, "name": name})
                art = self.xbl.get_cached_art(str(tid)) or ""
                if tid and self.xbl.signed_in() and not art:
                    threading.Thread(target=self._resolve_active_title_async, args=(tid,), daemon=True).start()
            with self._lock:
                self.now_playing["appName"] = name
                self.now_playing["titleId"] = tid
                self.now_playing["isGame"] = is_g
                if art:
                    self.now_playing["art"] = art
                if not self.now_playing["title"] or is_g:
                    self.now_playing["title"] = name
                self.now_playing["updatedAt"] = int(time.time())
                patch: Dict[str, Any] = {"nowPlaying": dict(self.now_playing)}
                if dev_changed:
                    patch["device"] = dict(self.device)
            self.push_patch(patch)
        elif dev_changed:
            with self._lock:
                dev = dict(self.device)
            self.push_patch({"device": dev})

    def _resolve_active_title_async(self, title_id: int) -> None:
        info = self.xbl.resolve_title(title_id)
        if not info:
            return
        with self._lock:
            if self.now_playing["titleId"] != title_id:
                return
            if info.get("name"):
                self.now_playing["appName"] = info["name"]
                if info.get("is_game") or not self.now_playing["title"]:
                    self.now_playing["title"] = info["name"]
            self.now_playing["isGame"] = bool(info.get("is_game"))
            if info.get("art"):
                self.now_playing["art"] = info["art"]
            np = dict(self.now_playing)
        self.push_patch({"nowPlaying": np})

    def _on_media_state(self, ms: Dict[str, Any]) -> None:
        with self._lock:
            self.now_playing["playbackStatus"] = ms.get("playback_status", "stopped")
            self.now_playing["mediaType"] = ms.get("media_type", "none")
            if ms.get("title"):
                self.now_playing["title"] = ms["title"]
            self.now_playing["subtitle"] = ms.get("subtitle", "")
            self.now_playing["positionSec"] = float(ms.get("position_s") or 0)
            self.now_playing["durationSec"] = float(ms.get("duration_s") or 0)
            self.now_playing["rate"] = float(ms.get("rate") or 1.0)
            self.now_playing["updatedAt"] = int(ms.get("updated_at") or time.time())
            if ms.get("title_id"):
                self.now_playing["titleId"] = int(ms["title_id"])
            np = dict(self.now_playing)
        self.push_patch({"nowPlaying": np})

    def _on_media_removed(self) -> None:
        with self._lock:
            self.now_playing["playbackStatus"] = "stopped"
            self.now_playing["positionSec"] = 0
            self.now_playing["durationSec"] = 0
            self.now_playing["subtitle"] = ""
            self.now_playing["updatedAt"] = int(time.time())
            np = dict(self.now_playing)
        self.push_patch({"nowPlaying": np})

    def _on_text_state(self, st: Dict[str, Any]) -> None:
        with self._lock:
            self.keyboard = {
                "active": bool(st.get("active")),
                "prompt": str(st.get("prompt") or ""),
                "maxLength": int(st.get("maxLength") or 256),
            }
            kbd = dict(self.keyboard)
        self.push_patch({"keyboard": kbd})

    def _on_xbl_change(self) -> None:
        self.push_patch({"auth": self.xbl.auth_view()})

    def _on_xbl_signed_in(self) -> None:
        threading.Thread(target=self.refresh_cloud_all, daemon=True).start()

    def refresh_cloud_all(self) -> None:
        if not self.xbl.signed_in():
            return
        with self._lock:
            lid = self.device["liveId"]
        ok, devs = self.xbl.list_devices(target_live_id=lid or None)
        if ok and devs:
            matched = next((d for d in devs if lid and d["id"].upper() == lid.upper()), devs[0])
            with self._lock:
                if not self.device["liveId"] and matched.get("id"):
                    self.device["liveId"] = matched["id"].upper()
                    self.sg.live_id = self.device["liveId"]
                if matched.get("model"):
                    self.device["model"] = matched["model"]
                    self.device["modelKey"] = matched["modelKey"]
                if matched.get("name") and self.device["name"] == "Xbox":
                    self.device["name"] = matched["name"]
                lid = self.device["liveId"]
            self._save_console_meta()
        if lid:
            self.xbl.poll_storage(lid)
            self.xbl.list_installed_apps(lid)
        self.xbl.fetch_profile()
        self.xbl.fetch_friends()
        self.xbl.poll_achievements()
        now = time.monotonic()
        with self._lock:
            self._last_storage_poll = now
            self._last_friends_poll = now
            self._last_gamers_poll = now
            self._last_ach_poll = now
            self._last_library_poll = now
        self.push_snapshot()

    # ---- Initial Startup & Command Execution ---------------------------------

    def startup(self, auto_discover: bool = True) -> None:
        if auto_discover:
            self.log("info", "No --ip specified; discovering Xbox consoles on LAN (UDP 5050 + SSDP)...")
            cached_targets = [self.device["ip"]] if self.device["ip"] else None
            consoles = discover_consoles(timeout=2.0, sg_port=self.sg.port, unicast_targets=cached_targets)
            if consoles:
                picked = consoles[0]
                self.sg.set_target(picked["ip"], picked.get("port", self.sg.port), picked.get("live_id"), picked)
                self._on_discovery_info(picked)
                self.log(
                    "info",
                    f"Discovered Xbox: name={picked['name']} ip={picked['ip']} live_id={picked.get('live_id', '')} "
                    f"accepts_anonymous={picked.get('accepts_anonymous')}",
                )
                self.sg.open()
            elif self.device["ip"]:
                with self._lock:
                    self.device["powerState"] = "Asleep"
                    self.device["connection"] = "Asleep"
                self.log(
                    "info",
                    f"No LAN discovery reply; using cached console {self.device['name']} ({self.device['ip']}) — may be asleep",
                )
            else:
                self.log("warn", "No Xbox consoles responded on LAN (you can wake or run Discover Consoles in the UI)")
        elif self.device["ip"]:
            info = self.sg.probe_now()
            if info:
                self.log(
                    "info",
                    f"Console online: name={info['name']} ip={info['ip']} live_id={info.get('live_id', '')} "
                    f"accepts_anonymous={info.get('accepts_anonymous')}",
                )
                self.sg.open()
            else:
                with self._lock:
                    self.device["powerState"] = "Asleep"
                    self.device["connection"] = "Asleep"
                self.log("info", f"Console at {self.device['ip']} did not answer discovery (may be asleep)")

        if self.xbl.signed_in():
            threading.Thread(target=self.refresh_cloud_all, daemon=True).start()
        self._start_presence_monitor()
        self._start_cloud_poller()

    def _start_cloud_poller(self) -> None:
        with self._lock:
            if self._cloud_thread is not None and self._cloud_thread.is_alive():
                return
            self._cloud_thread = threading.Thread(
                target=self._cloud_poll_loop, name="XboxCloudPoller", daemon=True
            )
            self._cloud_thread.start()

    def _run_cloud_poll_step(self, now: Optional[float] = None) -> List[str]:
        """Run any due periodic Xbox Live cloud polls; returns list of scopes executed."""
        if not self.xbl.signed_in():
            return []
        t = float(now if now is not None else time.monotonic())
        with self._lock:
            lid = self.device["liveId"]
            people_open = self._people_tab_open
            is_gaming = bool(self.now_playing.get("isGame"))
            due_storage = bool(lid) and (t - self._last_storage_poll >= self.STORAGE_POLL_SEC)
            friends_cadence = self.FRIENDS_OPEN_POLL_SEC if people_open else self.FRIENDS_IDLE_POLL_SEC
            due_friends = (t - self._last_friends_poll) >= friends_cadence
            due_gamers = (not due_friends) and ((t - self._last_gamers_poll) >= self.GAMERS_POLL_SEC)
            ach_cadence = self.ACHIEVEMENTS_GAMING_POLL_SEC if is_gaming else self.ACHIEVEMENTS_IDLE_POLL_SEC
            due_ach = (t - self._last_ach_poll) >= ach_cadence

        ran: List[str] = []
        if due_storage:
            with self._lock:
                self._last_storage_poll = t
            ok, _ = self.xbl.poll_storage(lid)
            ran.append("storage")
            if ok:
                self.push_patch({"storage": self.build_snapshot()["storage"]})

        if due_friends:
            with self._lock:
                self._last_friends_poll = t
                self._last_gamers_poll = t
            ok = self.xbl.fetch_friends()
            ran.append("friends")
            if ok:
                self.push_patch({"people": self.build_snapshot()["people"]})
        elif due_gamers:
            with self._lock:
                self._last_gamers_poll = t
            self.xbl._poll_monitored_gamers()
            ran.append("gamers")
            self.push_patch({"people": self.build_snapshot()["people"]})

        if due_ach:
            with self._lock:
                self._last_ach_poll = t
            fresh = self.xbl.poll_achievements()
            ran.append("achievements")
            if fresh:
                self.push_patch({"people": self.build_snapshot()["people"]})

        return ran

    def _cloud_poll_loop(self) -> None:
        while not self._stop_ev.is_set():
            self._cloud_wake.wait(self.CLOUD_TICK_SEC)
            self._cloud_wake.clear()
            if self._stop_ev.is_set():
                return
            try:
                self._run_cloud_poll_step()
            except Exception as exc:
                self.log("debug", f"cloud poll error: {exc}")

    def _poll_storage_on_open_async(self) -> None:
        lid = self.device["liveId"]
        if not (self.xbl.signed_in() and lid):
            return
        now = time.monotonic()
        with self._lock:
            if (now - self._last_storage_poll) < self.STORAGE_OPEN_MIN_GAP_SEC:
                return
            self._last_storage_poll = now
        ok, _ = self.xbl.poll_storage(lid)
        if ok:
            self.push_patch({"storage": self.build_snapshot()["storage"]})

    def _start_presence_monitor(self) -> None:
        with self._lock:
            if self._monitor_thread is not None and self._monitor_thread.is_alive():
                return
            self._monitor_thread = threading.Thread(
                target=self._presence_monitor_loop, name="XboxPresenceMonitor", daemon=True
            )
            self._monitor_thread.start()

    def _mark_asleep(self) -> None:
        with self._lock:
            changed = (
                self.device["powerState"] != "Asleep"
                or self.device["connection"] != "Asleep"
                or self.now_playing["playbackStatus"] != "stopped"
            )
            self.device["powerState"] = "Asleep"
            self.device["connection"] = "Asleep"
            if self.device["lastError"].startswith("Console did not go to sleep"):
                self.device["lastError"] = ""
            self.now_playing["playbackStatus"] = "stopped"
            dev = dict(self.device)
            np = dict(self.now_playing)
        if self.sg.state != "closed":
            self.sg.close("console asleep", send_disconnect=False)
        if changed:
            self.log("info", "Console confirmed asleep on LAN (no 0xDD00 response)")
            self.push_patch({"device": dev, "nowPlaying": np})

    def _mark_awake(self, info: Optional[Dict[str, Any]] = None) -> None:
        if info:
            self._on_discovery_info(info)
        else:
            with self._lock:
                changed = self.device["powerState"] != "On"
                self.device["powerState"] = "On"
                dev = dict(self.device)
            if changed:
                self.push_patch({"device": dev})
        if self.sg.state == "closed" and self.device["ip"]:
            self.sg.open()

    def _trigger_probe_and_open(self) -> None:
        if not self.device["ip"]:
            return

        def _worker() -> None:
            info = self.sg.probe_now()
            if info:
                self._mark_awake(info)

        threading.Thread(target=_worker, name="XboxProbeNow", daemon=True).start()

    def _presence_monitor_loop(self) -> None:
        """Continuous lightweight LAN 0xDD00 presence monitor (parity with xbox/monitor.lua)."""
        silent_streak = 0
        while not self._stop_ev.wait(self.PRESENCE_POLL_SEC):
            with self._lock:
                ip = self.device["ip"]
                port = self.sg.port
                pstate = self.device["powerState"]
            if not ip:
                silent_streak = 0
                continue
            if self.sg.state != "closed":
                silent_streak = 0
                continue
            info = probe_xbox_unicast(ip, port, timeout=0.6, tries=2)
            if self._stop_ev.is_set():
                return
            if info:
                silent_streak = 0
                self._mark_awake(info)
            else:
                silent_streak += 1
                if pstate == "On" and silent_streak >= 2:
                    self._mark_asleep()

    def _start_power_watch(self, target: str) -> None:
        with self._lock:
            self._power_watch_gen += 1
            gen = self._power_watch_gen
        threading.Thread(
            target=self._watch_power_transition,
            args=(gen, target),
            name=f"PowerWatch-{target}",
            daemon=True,
        ).start()

    def _watch_power_transition(self, gen: int, target: str) -> None:
        """Confirm power transition via LAN 0xDD00 probes (2s, 5s, 10s, 20s, 30s)."""
        prev_t = 0.0
        silent_hits = 0
        for checkpoint in self.POWER_WATCH_DELAYS:
            wait_s = max(0.05, float(checkpoint) - prev_t)
            prev_t = float(checkpoint)
            if self._stop_ev.wait(wait_s):
                return
            with self._lock:
                if self._power_watch_gen != gen:
                    return
                ip = self.device["ip"]
                port = self.sg.port
            if not ip:
                return
            info = probe_xbox_unicast(ip, port, timeout=0.8, tries=2)
            if self._stop_ev.is_set():
                return
            with self._lock:
                if self._power_watch_gen != gen:
                    return
            if target == "on":
                if info:
                    self._mark_awake(info)
                    return
            elif target == "off":
                if info is None:
                    silent_hits += 1
                    if silent_hits >= 2:
                        self._mark_asleep()
                        return
                else:
                    silent_hits = 0

        # Watch window elapsed without reaching target state
        with self._lock:
            if self._power_watch_gen != gen:
                return
        if target == "off":
            # One final check if we already saw 1 silent hit on the last checkpoint
            if silent_hits == 1:
                info = probe_xbox_unicast(self.device["ip"], self.sg.port, timeout=0.8, tries=2)
                if info is None:
                    self._mark_asleep()
                    return
            self.log("warn", "Console did not go to sleep (still awake on LAN after Power Off)")
            with self._lock:
                self.device["powerState"] = "On"
                self.device["lastError"] = "Console did not go to sleep (still awake on LAN)"
                dev = dict(self.device)
            self.push_patch({"device": dev})
            if self.sg.state == "closed":
                self.sg.open()

    def handle_command_envelope(self, raw_body: Dict[str, Any]) -> Tuple[bool, str]:
        command = raw_body.get("command")
        tparams = raw_body.get("tParams") if isinstance(raw_body.get("tParams"), dict) else {}
        data_b64 = tparams.get("DATA")
        if command == "XBOX_BOOT":
            if isinstance(data_b64, str) and data_b64:
                try:
                    diag = base64.b64decode(data_b64).decode("utf-8", errors="replace")
                    self.log("warn", f"WebView boot diagnostics: {diag[:300]}")
                except Exception:
                    pass
            return True, "OK"

        if command != "XBOX_CMD" or not isinstance(data_b64, str) or not data_b64:
            return False, "Missing XBOX_CMD DATA"

        try:
            padded = data_b64 + "=" * ((4 - len(data_b64) % 4) % 4)
            cmd = json.loads(base64.b64decode(padded).decode("utf-8"))
        except Exception as exc:
            return False, f"Invalid DATA payload: {exc}"

        if not isinstance(cmd, dict):
            return False, "Invalid command object"

        action = str(cmd.get("action") or "")
        payload = cmd.get("payload") if isinstance(cmd.get("payload"), dict) else {}
        req_id = cmd.get("req")

        if action == "OPEN":
            if self.device["ip"]:
                if self.device["powerState"] != "On":
                    self._trigger_probe_and_open()
                elif self.sg.state == "closed":
                    self.sg.open()
            if payload.get("tab") == "people":
                with self._lock:
                    self._people_tab_open = True
                self._cloud_wake.set()
            if self.xbl.signed_in() and self.device["liveId"]:
                threading.Thread(target=self._poll_storage_on_open_async, daemon=True).start()
            self.push_snapshot()
            self.push_result(req_id, True, "OK")
            return True, "OK"

        if action in ("PING", "CLOSE", "SELECT_TAB"):
            if action == "CLOSE":
                with self._lock:
                    self._people_tab_open = False
            elif action == "SELECT_TAB":
                tab = payload.get("tab")
                with self._lock:
                    self._people_tab_open = (tab == "people")
                self._cloud_wake.set()
                if tab == "people" and self.xbl.signed_in():
                    threading.Thread(target=self._refresh_people_async, daemon=True).start()
            return True, "OK"

        if action == "BUTTON":
            btn = payload.get("button")
            if self.device["ip"] and self.device["powerState"] != "On":
                self._trigger_probe_and_open()
            ok = bool(btn and self.sg.press(str(btn)))
            self.push_result(req_id, ok, f"Sent {btn}" if ok else "Console unreachable")
            return True, "OK"

        if action == "MEDIA":
            mcmd = payload.get("command")
            seek_s = payload.get("seek_s")
            if self.device["ip"] and self.device["powerState"] != "On":
                self._trigger_probe_and_open()
            ok = bool(mcmd and self.sg.media(str(mcmd), seek_s))
            if not ok and mcmd and self.xbl.signed_in() and self.device["liveId"]:
                threading.Thread(
                    target=self._cloud_media_async, args=(req_id, str(mcmd)), daemon=True
                ).start()
                return True, "OK"
            self.push_result(req_id, ok, f"Sent {mcmd}" if ok else "Console unreachable")
            return True, "OK"

        if action == "TEXT":
            text = str(payload.get("text") or "")
            submit = bool(payload.get("submit"))
            ok, msg = self.sg.send_text(text, submit=submit)
            self.push_result(req_id, ok, msg)
            return True, "OK"

        if action == "TEXT_CANCEL":
            self.sg.cancel_text()
            self.push_result(req_id, True, "Cancelled")
            return True, "OK"

        if action == "VOLUME":
            with self._lock:
                vcmd = payload.get("command")
                if vcmd == "mute":
                    self.room["muted"] = not self.room["muted"]
                elif vcmd == "up":
                    self.room["muted"] = False
                    self.room["volume"] = min(100, int(self.room["volume"]) + 2)
                elif vcmd == "down":
                    self.room["volume"] = max(0, int(self.room["volume"]) - 2)
                elif vcmd == "set" and payload.get("level") is not None:
                    self.room["muted"] = False
                    self.room["volume"] = max(0, min(100, int(round(float(payload["level"])))))
                self.room["level"] = self.room["volume"]
                rm = dict(self.room)
            self.push_patch({"room": rm, "volume": rm})
            self.push_result(req_id, True, "OK")
            return True, "OK"

        if action == "POWER":
            pcmd = str(payload.get("command") or "").lower()
            if pcmd == "restart":
                pcmd = "reboot"
            threading.Thread(target=self._handle_power_async, args=(req_id, pcmd), daemon=True).start()
            return True, "OK"

        if action == "LAUNCH":
            pid = str(payload.get("id") or "")
            name = str(payload.get("name") or pid)
            threading.Thread(target=self._launch_async, args=(req_id, pid, name), daemon=True).start()
            return True, "OK"

        if action == "REFRESH":
            scope = str(payload.get("scope") or "all")
            threading.Thread(target=self._refresh_async, args=(req_id, scope), daemon=True).start()
            return True, "OK"

        if action == "AUTH":
            subcmd = str(payload.get("command") or "")
            if subcmd == "start":
                threading.Thread(target=self._auth_start_async, args=(req_id,), daemon=True).start()
            elif subcmd == "cancel":
                self.xbl.cancel_signin()
                self.push_result(req_id, True, "Sign-in cancelled")
            elif subcmd == "signout":
                self.xbl.sign_out()
                self.push_snapshot()
                self.push_result(req_id, True, "Signed out")
            else:
                self.push_result(req_id, False, "Unknown auth command")
            return True, "OK"

        if action == "DISCOVER":
            threading.Thread(target=self._discover_async, args=(req_id,), daemon=True).start()
            return True, "OK"

        if action == "RECONNECT":
            threading.Thread(target=self._reconnect_async, args=(req_id,), daemon=True).start()
            return True, "OK"

        self.push_result(req_id, False, f"Unknown action: {action}")
        return True, "OK"

    def _cloud_media_async(self, req_id: Optional[str], mcmd: str) -> None:
        ok, msg = self.xbl.media_command(self.device["liveId"], mcmd)
        self.push_result(req_id, ok, f"Sent {mcmd} (cloud)" if ok else msg)

    def _handle_power_async(self, req_id: Optional[str], pcmd: str) -> None:
        lid = self.device["liveId"]
        if pcmd == "on":
            # Run local 0xDD02 wake (unicast + subnet broadcasts) AND cloud XCCS Power/WakeUp in parallel,
            # while _watch_power_transition("on") immediately monitors LAN 0xDD00 for the console coming online.
            local_ok = self.sg.wake(lid)
            if local_ok:
                self._start_power_watch("on")
            if self.xbl.signed_in() and lid:
                cloud_ok, cloud_msg = self.xbl.wake_up(lid)
                if cloud_ok:
                    if not local_ok:
                        self._start_power_watch("on")
                    self.push_result(req_id, True, "Console wake requested — waiting for Xbox on LAN...")
                elif self.device["powerState"] == "On":
                    self.push_result(req_id, True, "Console woke up on LAN")
                else:
                    detail_msg = cloud_msg
                    if "could not reach" in cloud_msg.lower() or "errorcallingwns" in cloud_msg.lower():
                        cloud_ps = ""
                        ok_list, devs = self.xbl.list_devices(target_live_id=lid)
                        if ok_list:
                            matched = next((d for d in devs if d["id"].upper() == lid.upper()), None)
                            if matched:
                                cloud_ps = str(matched.get("powerState") or "")
                        if cloud_ps.lower() == "off":
                            detail_msg = (
                                f"{cloud_msg} (cloud powerState=Off — check Xbox Settings > General > "
                                "Power options > Sleep; Shutdown/energy-saving disables remote wake)"
                            )
                        else:
                            extra = f"cloud powerState={cloud_ps}, " if cloud_ps else ""
                            detail_msg = (
                                f"{cloud_msg} ({extra}check Xbox Settings > General > Power options > "
                                "Sleep and Remote features, or wake it with the controller)"
                            )
                        self.log("warn", f"WakeUp diagnostic: {detail_msg}")
                    with self._lock:
                        self.device["lastError"] = detail_msg
                        dev = dict(self.device)
                    self.push_patch({"device": dev})
                    self.push_result(req_id, False, detail_msg)
            elif local_ok:
                self.push_result(req_id, True, "Local wake packet sent — waiting for Xbox...")
            else:
                self.push_result(req_id, False, "Live ID unknown — discover console or sign in first")
        elif pcmd == "off":
            # On Xbox Series X, XCCS Power/TurnOff is the verified sleep path (legacy UDP 0x0039
            # on anonymous SmartGlass is ignored). Always prefer XCCS when signed in; never
            # optimistically mark Asleep until LAN 0xDD00 stops responding.
            if self.xbl.signed_in() and lid:
                cloud_ok, cloud_msg = self.xbl.turn_off(lid)
                if cloud_ok:
                    self.push_result(req_id, True, "Sleep requested — confirming console standby...")
                    self._start_power_watch("off")
                else:
                    self.push_result(req_id, False, f"Power Off failed: {cloud_msg}")
            else:
                local_ok = self.sg.power_off(lid)
                if local_ok:
                    self.push_result(req_id, True, "Sleep requested — confirming console standby...")
                    self._start_power_watch("off")
                else:
                    self.push_result(req_id, False, "Sign in to Microsoft Account to put console to sleep")
        elif pcmd == "reboot":
            if self.xbl.signed_in() and lid:
                ok, msg = self.xbl.reboot(lid)
                self.push_result(req_id, ok, "Restarting console..." if ok else msg)
            else:
                self.push_result(req_id, False, "Sign in to Microsoft Account to restart console")
        else:
            self.push_result(req_id, False, "Invalid power command")

    def _launch_async(self, req_id: Optional[str], product_id: str, name: str) -> None:
        if not self.xbl.signed_in():
            self.push_result(req_id, False, "Sign in to Microsoft Account to launch games and apps")
            return
        lid = self.device["liveId"]
        ok, msg = self.xbl.launch_app(lid, product_id)
        if ok and (self.device["powerState"] != "On" or self.sg.state == "closed"):
            self._trigger_probe_and_open()
        self.push_result(req_id, ok, f"Launched {name}" if ok else msg)

    def _refresh_people_async(self) -> None:
        self.xbl.fetch_profile()
        self.xbl.fetch_friends()
        self.xbl.fetch_recent_achievement()
        self.push_patch({"people": self.build_snapshot()["people"]})

    def _refresh_async(self, req_id: Optional[str], scope: str) -> None:
        if not self.xbl.signed_in():
            self.push_result(req_id, False, "Not signed in")
            return
        lid = self.device["liveId"]
        if scope in ("library", "all"):
            self.push_patch({"library": {**self.build_snapshot()["library"], "loading": True}})
            ok, res = self.xbl.list_installed_apps(lid)
            if scope == "library":
                self.push_patch({"library": self.build_snapshot()["library"]})
                msg = f"Refreshed {len(res['all'])} titles" if ok and isinstance(res, dict) else str(res)
                self.push_result(req_id, ok, msg)
                return
        if scope in ("storage", "all"):
            self.xbl.poll_storage(lid)
        if scope in ("people", "all"):
            self.xbl.fetch_profile()
            self.xbl.fetch_friends()
            self.xbl.fetch_recent_achievement()
        self.push_snapshot()
        self.push_result(req_id, True, f"Refreshed {scope}")

    def _auth_start_async(self, req_id: Optional[str]) -> None:
        ok, msg = self.xbl.start_signin()
        self.push_result(req_id, ok, msg)

    def _discover_async(self, req_id: Optional[str]) -> None:
        targets = [self.device["ip"]] if self.device["ip"] else None
        consoles = discover_consoles(timeout=1.5, sg_port=self.sg.port, unicast_targets=targets)
        if consoles:
            picked = consoles[0]
            if not self.device["ip"] or self.device["ip"] == picked["ip"]:
                self.sg.set_target(picked["ip"], picked.get("port", self.sg.port), picked.get("live_id"), picked)
                self._on_discovery_info(picked)
            summary = ", ".join(f"{c['name']} ({c['ip']})" for c in consoles)
            self.push_snapshot()
            self.push_result(req_id, True, f"Found {len(consoles)} console(s): {summary}")
        else:
            self.push_result(req_id, False, "No Xbox consoles found on LAN")

    def _reconnect_async(self, req_id: Optional[str]) -> None:
        self.sg.close("reconnect requested", send_disconnect=True)
        info = self.sg.probe_now()
        if info:
            self.sg.open()
            self.push_result(req_id, True, f"Reconnecting to {info['name']}")
        else:
            self.push_result(req_id, False, "Console did not respond to discovery probe")

    def shutdown(self) -> None:
        self._stop_ev.set()
        self._cloud_wake.set()
        self.xbl.cancel_signin(notify=False)
        self.sg.stop()
        if self._monitor_thread is not None and self._monitor_thread.is_alive():
            self._monitor_thread.join(timeout=2.0)
        if self._cloud_thread is not None and self._cloud_thread.is_alive():
            self._cloud_thread.join(timeout=2.0)


# ==============================================================================
# Lightweight Socket.IO-Compatible SSE Client Shim (/socket.io/socket.io.js)
# ==============================================================================

SOCKET_IO_SHIM_JS = r"""/* Lightweight Socket.IO shim backed by Server-Sent Events (/api/v1/events) */
(function (global) {
  'use strict';

  function makeEngineId() {
    return 'sse-' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 0xffffff).toString(36);
  }

  function createSocket(origin, opts) {
    var engineId = makeEngineId();
    var handlers = {};
    var activeSub = null;
    var buffered = [];
    var closed = false;
    var base = (origin || window.location.origin || '').replace(/\/+$/, '');
    var esUrl = base + '/api/v1/events?client=' + encodeURIComponent(engineId);
    var es = null;

    function fire(evName, arg) {
      var list = handlers[evName];
      if (!list || !list.length) return;
      for (var i = 0; i < list.length; i++) {
        try {
          list[i](arg);
        } catch (e) {
          // ignore listener error
        }
      }
    }

    var sock = {
      id: engineId,
      io: { engine: { id: engineId } },
      on: function (evName, fn) {
        if (typeof fn !== 'function') return sock;
        if (!handlers[evName]) handlers[evName] = [];
        handlers[evName].push(fn);
        return sock;
      },
      off: function (evName, fn) {
        if (!handlers[evName]) return sock;
        if (!fn) {
          delete handlers[evName];
        } else {
          handlers[evName] = handlers[evName].filter(function (f) { return f !== fn; });
        }
        return sock;
      },
      emit: function (evName, arg) {
        if (evName === 'startSubscription' && arg) {
          activeSub = String(arg);
          if (buffered.length > 0) {
            var q = buffered.slice();
            buffered = [];
            for (var i = 0; i < q.length; i++) {
              fire(activeSub, q[i]);
            }
          }
        }
        return sock;
      },
      disconnect: function () {
        closed = true;
        if (es) {
          try { es.close(); } catch (e) {}
          es = null;
        }
        return sock;
      }
    };

    try {
      es = new EventSource(esUrl);
      es.onopen = function () {
        if (!closed) fire('connect');
      };
      es.addEventListener('datatoui', function (ev) {
        if (closed) return;
        var parsed;
        try {
          parsed = JSON.parse(ev.data);
        } catch (e) {
          return;
        }
        if (activeSub) {
          fire(activeSub, parsed);
        } else {
          buffered.push(parsed);
          if (buffered.length > 64) buffered.shift();
        }
      });
      es.onerror = function () {
        if (closed) return;
        if (es && es.readyState === 2) {
          fire('disconnect');
        } else {
          fire('connect_error', new Error('SSE stream error'));
        }
      };
    } catch (e) {
      setTimeout(function () {
        if (!closed) fire('connect_error', e);
      }, 0);
    }

    return sock;
  }

  function io(origin, opts) {
    return createSocket(origin, opts);
  }
  io.connect = createSocket;
  global.io = io;
})(typeof window !== 'undefined' ? window : this);
"""


# ==============================================================================
# HTTP + SSE Server
# ==============================================================================

class BridgeHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: Tuple[str, int], bridge: LocalBridge, www_remote_dir: str, www_icons_dir: str):
        self.bridge = bridge
        self.www_remote_dir = os.path.realpath(www_remote_dir)
        self.www_icons_dir = os.path.realpath(www_icons_dir)
        self.stop_event = threading.Event()
        super().__init__(server_address, BridgeRequestHandler)

    def handle_error(self, request: Any, client_address: Any) -> None:
        exc = sys.exc_info()[1]
        if isinstance(exc, (BrokenPipeError, ConnectionResetError, ConnectionAbortedError)):
            return
        if isinstance(exc, OSError) and getattr(exc, "errno", None) in (
            errno.EPIPE,
            errno.ECONNRESET,
            errno.ECONNABORTED,
        ):
            return
        super().handle_error(request, client_address)

    def shutdown(self) -> None:
        self.stop_event.set()
        # Wake any waiting SSE threads
        with self.bridge._sse_lock:
            for q in self.bridge._sse_clients.values():
                try:
                    q.put_nowait({"_close": True})
                except queue.Full:
                    pass
        super().shutdown()


class BridgeRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: BridgeHTTPServer  # type: ignore[assignment]

    def log_message(self, fmt: str, *args: Any) -> None:
        if self.server.bridge.verbose:
            self.server.bridge.log("debug", f"http: {fmt % args}")

    def _cors_headers(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")

    def _send_bytes(self, status: int, body: bytes, content_type: str, extra_headers: Optional[Dict[str, str]] = None) -> None:
        self.send_response(status)
        self._cors_headers()
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, status: int, obj: Any) -> None:
        body = json.dumps(obj).encode("utf-8")
        self._send_bytes(status, body, "application/json; charset=utf-8")

    def _serve_static(self, base_dir: str, rel_path: str) -> None:
        rel_clean = urllib.parse.unquote(rel_path).lstrip("/")
        if not rel_clean:
            rel_clean = "index.html"
        full = os.path.realpath(os.path.join(base_dir, rel_clean))
        if not (full == base_dir or full.startswith(base_dir + os.sep)):
            self._send_bytes(403, b"Forbidden", "text/plain; charset=utf-8")
            return
        if not os.path.isfile(full):
            self._send_bytes(404, b"Not Found", "text/plain; charset=utf-8")
            return
        ctype, _ = mimetypes.guess_type(full)
        if not ctype:
            ctype = "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json", "image/svg+xml"):
            ctype += "; charset=utf-8"
        with open(full, "rb") as fh:
            data = fh.read()
        self._send_bytes(200, data, ctype)

    def do_OPTIONS(self) -> None:
        self.send_response(204)
        self._cors_headers()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/":
            host = self.headers.get("Host") or f"127.0.0.1:{self.server.server_port}"
            loc = f"/index.html?preview=1&apihost={urllib.parse.quote(host, safe=':')}&driverid=local&apitoken=local"
            self.send_response(302)
            self.send_header("Location", loc)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/preview":
            host = self.headers.get("Host") or f"127.0.0.1:{self.server.server_port}"
            loc = f"/preview.html?apihost={urllib.parse.quote(host, safe=':')}&driverid=local&apitoken=local"
            self.send_response(302)
            self.send_header("Location", loc)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/socket.io/socket.io.js":
            self._send_bytes(200, SOCKET_IO_SHIM_JS.encode("utf-8"), "application/javascript; charset=utf-8")
            return

        if path == "/api/v1/health":
            snap = self.server.bridge.build_snapshot()
            self._send_json(
                200,
                {
                    "ok": True,
                    "device": snap["device"],
                    "auth": {"status": snap["auth"]["status"], "mode": snap["auth"]["mode"]},
                    "stats": dict(self.server.bridge.sg.stats),
                },
            )
            return

        if path == "/api/v1/events":
            self._handle_sse(qs)
            return

        if re.match(r"^/api/v1/items/[^/]+/datatoui$", path):
            client_id = (qs.get("SubscriptionClient") or [str(uuid.uuid4())])[0]
            sub_id = f"sub-{client_id}"
            self._send_json(200, {"subscriptionId": sub_id})
            return

        if path.startswith("/icons/"):
            self._serve_static(self.server.www_icons_dir, path[len("/icons/") :])
            return

        self._serve_static(self.server.www_remote_dir, path)

    def do_POST(self) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        if re.match(r"^/api/v1/items/[^/]+/commands$", path):
            length = int(self.headers.get("Content-Length") or "0")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8"))
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": f"bad json: {exc}"})
                return
            ok, msg = self.server.bridge.handle_command_envelope(body)
            self._send_json(200 if ok else 400, {"ok": ok, "message": msg})
            return
        self._send_json(404, {"ok": False, "error": "not found"})

    def _handle_sse(self, qs: Dict[str, List[str]]) -> None:
        client_id = (qs.get("client") or [str(uuid.uuid4())])[0]
        q = self.server.bridge.add_sse_client(client_id)
        try:
            self.send_response(200)
            self._cors_headers()
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store")
            self.send_header("Connection", "keep-alive")
            self.send_header("X-Accel-Buffering", "no")
            self.end_headers()
            self.wfile.write(b'event: ready\ndata: {"ok":true}\n\n')
            self.wfile.flush()

            while not self.server.stop_event.is_set():
                try:
                    frame = q.get(timeout=15.0)
                except queue.Empty:
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
                    continue
                if frame.get("_close"):
                    break
                payload = ("event: datatoui\ndata: " + json.dumps(frame, separators=(",", ":")) + "\n\n").encode("utf-8")
                self.wfile.write(payload)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            self.server.bridge.remove_sse_client(client_id)


# ==============================================================================
# Repo Path Resolution & CLI Entrypoint
# ==============================================================================

def find_www_dirs() -> Tuple[str, str]:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    remote_dir = os.path.join(repo_root, "src", "xbox_driver", "www", "remote")
    icons_dir = os.path.join(repo_root, "src", "xbox_driver", "www", "icons")
    return remote_dir, icons_dir


def create_bridge_server(
    host: str = "127.0.0.1",
    port: int = 8765,
    ip: Optional[str] = None,
    xbox_port: int = 5050,
    live_id: Optional[str] = None,
    client_id: Optional[str] = None,
    state_file: Optional[str] = None,
    verbose: bool = False,
    auto_discover: bool = True,
    settle_sec: Optional[float] = None,
) -> Tuple[BridgeHTTPServer, LocalBridge]:
    remote_dir, icons_dir = find_www_dirs()
    bridge = LocalBridge(
        ip=ip,
        xbox_port=xbox_port,
        live_id=live_id,
        client_id=client_id,
        state_file=state_file,
        verbose=verbose,
        settle_sec=settle_sec,
    )
    bridge.startup(auto_discover=auto_discover)
    httpd = BridgeHTTPServer((host, port), bridge, remote_dir, icons_dir)
    return httpd, bridge


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Local Control4 WebView Bridge for Xbox Series X (LAN SmartGlass + Xbox Live)"
    )
    ap.add_argument("--ip", help="Xbox console LAN IP address (auto-discovers on LAN if omitted)")
    ap.add_argument("--port", type=int, default=8765, help="Local HTTP server port (default: 8765)")
    ap.add_argument("--host", default="127.0.0.1", help="Local HTTP bind address (default: 127.0.0.1)")
    ap.add_argument("--xbox-port", type=int, default=5050, help="Xbox SmartGlass UDP port (default: 5050)")
    ap.add_argument("--live-id", help="Optional 16-hex Xbox Live ID (auto-detected from console cert)")
    ap.add_argument(
        "--client-id",
        help="Optional Azure App Registration UUID (Entra ID v2). Omit for default Xbox Live client.",
    )
    ap.add_argument(
        "--state-file",
        default="~/.xbox_c4_bridge.json",
        help="Path for persistent tokens & cache (0600 permissions, default: ~/.xbox_c4_bridge.json)",
    )
    ap.add_argument("--no-browser", action="store_true", help="Do not automatically open the WebView UI in a browser")
    ap.add_argument("-v", "--verbose", action="store_true", help="Enable verbose debug logging")
    args = ap.parse_args(argv)

    remote_dir, _ = find_www_dirs()
    if not os.path.isdir(remote_dir):
        print(f"Error: WebView UI directory not found at {remote_dir}", file=sys.stderr)
        return 1

    httpd, bridge = create_bridge_server(
        host=args.host,
        port=args.port,
        ip=args.ip,
        xbox_port=args.xbox_port,
        live_id=args.live_id,
        client_id=args.client_id,
        state_file=args.state_file,
        verbose=args.verbose,
        auto_discover=not bool(args.ip),
    )

    actual_port = httpd.server_port
    base_url = f"http://{args.host}:{actual_port}"
    preview_url = (
        f"{base_url}/preview.html?apihost={args.host}:{actual_port}&driverid=local&apitoken=local"
    )
    print("")
    print("==========================================================================")
    print(" Control4 Xbox Series X Local Bridge Running")
    print("==========================================================================")
    print(f" Controller UI : {base_url}/")
    print(f" Preview Frame : {preview_url}")
    if bridge.device["ip"]:
        print(
            f" Xbox Console  : {bridge.device['name']} ({bridge.device['ip']}) "
            f"LiveID={bridge.device['liveId'] or '--'} "
            f"accepts_anonymous={bridge.device['acceptsAnonymous']}"
        )
    else:
        print(" Xbox Console  : Not discovered yet (use Power menu -> Discover Consoles)")
    print(f" Auth Status   : {bridge.xbl.auth_view()['statusText']}")
    print(" Press Ctrl+C to stop.")
    print("==========================================================================")
    print("", flush=True)

    if not args.no_browser:
        try:
            webbrowser.open(f"{base_url}/")
        except Exception:
            pass

    def _sig_handler(_sig: int, _frame: Any) -> None:
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, _sig_handler)
    signal.signal(signal.SIGTERM, _sig_handler)

    try:
        httpd.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        bridge.shutdown()
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
