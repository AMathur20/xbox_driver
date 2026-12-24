/**
 * Clean-Room Control4 Xbox Controller SPA
 * Vanilla ES2017 — Zero external dependencies.
 * Supports:
 *  1. Control4 Navigator WebView (window.C4.sendCommand + subscribeToDataToUi + window.onDataToUi)
 *  2. Composer Pro Preview (?preview=1 — Director REST POST /commands + Socket.IO /datatoui)
 *  3. Standalone Local Mock Mode (?mock=1)
 */
(function (root) {
  'use strict';

  /* ========================================================================
   * 1. UTF-8 Base64 JSON Codec & Defensive Envelope Helpers
   * ======================================================================== */

  function utf8ToBytes(str) {
    if (typeof TextEncoder === 'function') {
      return new TextEncoder().encode(str);
    }
    var out = [];
    for (var i = 0; i < str.length; i++) {
      var c = str.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff && i + 1 < str.length) {
        var n = str.charCodeAt(i + 1);
        if (n >= 0xdc00 && n <= 0xdfff) {
          c = ((c - 0xd800) << 10) + (n - 0xdc00) + 0x10000;
          i++;
        }
      }
      if (c < 0x80) {
        out.push(c);
      } else if (c < 0x800) {
        out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      } else if (c < 0x10000) {
        out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      } else {
        out.push(
          0xf0 | (c >> 18),
          0x80 | ((c >> 12) & 0x3f),
          0x80 | ((c >> 6) & 0x3f),
          0x80 | (c & 0x3f)
        );
      }
    }
    return new Uint8Array(out);
  }

  function bytesToUtf8(bytes) {
    if (typeof TextDecoder === 'function') {
      return new TextDecoder('utf-8').decode(bytes);
    }
    var out = '';
    var i = 0;
    while (i < bytes.length) {
      var b0 = bytes[i++];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
      } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
        var b1 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
      } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
        var c1 = bytes[i++];
        var c2 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x0f) << 12) | ((c1 & 0x3f) << 6) | (c2 & 0x3f));
      } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
        var d1 = bytes[i++];
        var d2 = bytes[i++];
        var d3 = bytes[i++];
        var cp =
          (((b0 & 0x07) << 18) | ((d1 & 0x3f) << 12) | ((d2 & 0x3f) << 6) | (d3 & 0x3f)) -
          0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
      }
    }
    return out;
  }

  function encodeBase64Json(obj) {
    var json = JSON.stringify(obj);
    if (typeof Buffer !== 'undefined' && typeof btoa !== 'function') {
      return Buffer.from(json, 'utf8').toString('base64');
    }
    var bytes = utf8ToBytes(json);
    var binary = '';
    var chunk = 0x8000;
    for (var i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  }

  function decodeBase64Json(b64) {
    if (typeof b64 !== 'string' || !b64) return null;
    var cleaned = b64.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
    while (cleaned.length % 4 !== 0) cleaned += '=';
    var jsonStr;
    if (typeof Buffer !== 'undefined' && typeof atob !== 'function') {
      jsonStr = Buffer.from(cleaned, 'base64').toString('utf8');
    } else {
      var binary = atob(cleaned);
      var bytes = new Uint8Array(binary.length);
      for (var i = 0; i < binary.length; i++) {
        bytes[i] = binary.charCodeAt(i);
      }
      jsonStr = bytesToUtf8(bytes);
    }
    return JSON.parse(jsonStr);
  }

  /**
   * Normalize incoming DataToUI messages across OS 3.4, OS 4, Mobile, and Director Socket.IO.
   * Returns a map of { SNAPSHOT?: string, PATCH?: string, RESULT?: string } or null.
   */
  function normalizeDataToUiEnvelope(raw) {
    var msg = raw;
    if (typeof msg === 'string') {
      try {
        msg = JSON.parse(msg);
      } catch (e) {
        return null;
      }
    }
    if (!msg || typeof msg !== 'object') return null;

    if (msg.data && typeof msg.data === 'object' && msg.data.devicecommand) {
      msg = msg.data;
    }

    var dc = msg.devicecommand || msg;
    if (!dc || typeof dc !== 'object') return null;

    if (dc.command && dc.command !== 'XBOX_UI') {
      return null;
    }

    var paramsContainer = dc.params;
    if (!paramsContainer || typeof paramsContainer !== 'object') {
      return null;
    }

    var rawParam = paramsContainer.param !== undefined ? paramsContainer.param : paramsContainer;
    var out = {};

    function unwrapVal(v) {
      if (v && typeof v === 'object' && typeof v.static === 'string') {
        return v.static;
      }
      return typeof v === 'string' ? v : null;
    }

    if (Array.isArray(rawParam)) {
      for (var i = 0; i < rawParam.length; i++) {
        var item = rawParam[i];
        if (item && typeof item.name === 'string') {
          var v = unwrapVal(item.value);
          if (v !== null) out[item.name] = v;
        }
      }
    } else if (rawParam && typeof rawParam === 'object') {
      if (typeof rawParam.name === 'string' && 'value' in rawParam) {
        var single = unwrapVal(rawParam.value);
        if (single !== null) out[rawParam.name] = single;
      } else {
        var keys = Object.keys(rawParam);
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          var entry = rawParam[key];
          if (entry && typeof entry === 'object' && typeof entry.name === 'string' && 'value' in entry) {
            var nested = unwrapVal(entry.value);
            if (nested !== null) out[entry.name] = nested;
          } else {
            var direct = unwrapVal(entry);
            if (direct !== null) out[key] = direct;
          }
        }
      }
    }

    return Object.keys(out).length > 0 ? out : null;
  }

  function escapeHtml(str) {
    return String(str === null || str === undefined ? '' : str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function formatDuration(sec) {
    var s = Math.max(0, Math.floor(Number(sec) || 0));
    var h = Math.floor(s / 3600);
    var m = Math.floor((s % 3600) / 60);
    var r = s % 60;
    var pad = function (n) { return n < 10 ? '0' + n : String(n); };
    return h > 0 ? h + ':' + pad(m) + ':' + pad(r) : m + ':' + pad(r);
  }

  function formatNumber(n) {
    var num = Number(n);
    if (!isFinite(num)) return '0';
    try {
      return num.toLocaleString();
    } catch (e) {
      return String(num);
    }
  }

  function makeId(prefix) {
    return (
      prefix +
      '-' +
      Date.now().toString(36) +
      '-' +
      Math.floor(Math.random() * 0xffffff).toString(36)
    );
  }

  /* ========================================================================
   * 2. Inline Clean-Room SVG Icons
   * ======================================================================== */

  var ICONS = {
    xbox:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="12" cy="12" r="9.5"/>' +
      '<path d="M6.5 6.8c3.2 2 6.8 6.4 10.6 11"/>' +
      '<path d="M17.5 6.8c-3.2 2-6.8 6.4-10.6 11"/>' +
      '</svg>',
    power:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round">' +
      '<path d="M12 3v8"/>' +
      '<path d="M6.3 6.7a8 8 0 1 0 11.4 0"/>' +
      '</svg>',
    restart:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M3 12a9 9 0 1 0 3-6.7L3 8"/>' +
      '<path d="M3 3v5h5"/>' +
      '</svg>',
    moon:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>' +
      '</svg>',
    keyboard:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<rect x="2" y="5" width="20" height="14" rx="2"/>' +
      '<path d="M6 9h.01M10 9h.01M14 9h.01M18 9h.01M6 13h.01M10 13h.01M14 13h.01M18 13h.01M8 16h8"/>' +
      '</svg>',
    user:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="12" cy="8" r="4"/>' +
      '<path d="M4 20c1.6-3.8 5-5.5 8-5.5s6.4 1.7 8 5.5"/>' +
      '</svg>',
    gamepad:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M6 11h4M8 9v4M15 12h.01M18 10h.01"/>' +
      '<path d="M17.3 5H6.7A4.7 4.7 0 0 0 2 9.7v4.6A3.7 3.7 0 0 0 8.2 17l1.5-1.5h4.6L15.8 17A3.7 3.7 0 0 0 22 14.3V9.7A4.7 4.7 0 0 0 17.3 5z"/>' +
      '</svg>',
    grid:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<rect x="3" y="3" width="7" height="7" rx="1.5"/>' +
      '<rect x="14" y="3" width="7" height="7" rx="1.5"/>' +
      '<rect x="3" y="14" width="7" height="7" rx="1.5"/>' +
      '<rect x="14" y="14" width="7" height="7" rx="1.5"/>' +
      '</svg>',
    people:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="9" cy="8" r="3.5"/>' +
      '<path d="M2.5 19.5c1.2-3 3.8-4.5 6.5-4.5s5.3 1.5 6.5 4.5"/>' +
      '<circle cx="17.5" cy="9.5" r="2.5"/>' +
      '<path d="M17.5 14.5c1.8 0 3.5.9 4.5 3"/>' +
      '</svg>',
    viewBtn:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round">' +
      '<rect x="3.5" y="4.5" width="11" height="10" rx="1.5"/>' +
      '<path d="M9.5 14.5v4a1.5 1.5 0 0 0 1.5 1.5h8a1.5 1.5 0 0 0 1.5-1.5v-8A1.5 1.5 0 0 0 19 9h-4.5"/>' +
      '</svg>',
    menuBtn:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round">' +
      '<path d="M4 7h16M4 12h16M4 17h16"/>' +
      '</svg>',
    chevronUp: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6 15l6-6 6 6"/></svg>',
    chevronDown: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6 9l6 6 6-6"/></svg>',
    chevronLeft: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M15 6l-6 6 6 6"/></svg>',
    chevronRight: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M9 6l6 6-6 6"/></svg>',
    prev: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M6 6h2v12H6V6zm3.5 6 8.5 6V6l-8.5 6z"/></svg>',
    next: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M16 6h2v12h-2V6zM6 18l8.5-6L6 6v12z"/></svg>',
    rewind: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M11 18V6l-8.5 6L11 18zm.5-6 8.5 6V6l-8.5 6z"/></svg>',
    ff: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M4 18l8.5-6L4 6v12zm9-12v12l8.5-6L13 6z"/></svg>',
    playPause: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M4 6l8 6-8 6V6zm10 0h2.5v12H14V6zm4.5 0H21v12h-2.5V6z"/></svg>',
    stop: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="6" width="12" height="12" rx="1.5"/></svg>',
    volOn:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M11 5L6 9H2v6h4l5 4V5z"/>' +
      '<path d="M15.5 8.5a5 5 0 0 1 0 7"/>' +
      '<path d="M19 5a10 10 0 0 1 0 14"/>' +
      '</svg>',
    volMute:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M11 5L6 9H2v6h4l5 4V5z"/>' +
      '<path d="M22 9l-6 6M16 9l6 6"/>' +
      '</svg>',
    search:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="11" cy="11" r="7"/>' +
      '<path d="M20 20l-3.5-3.5"/>' +
      '</svg>',
    refresh:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M21 12a9 9 0 1 1-2.6-6.4L21 8"/>' +
      '<path d="M21 3v5h-5"/>' +
      '</svg>',
    trophy:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M6 9H4a2 2 0 0 1-2-2V5h4"/>' +
      '<path d="M18 9h2a2 2 0 0 0 2-2V5h-4"/>' +
      '<path d="M6 4h12v6a6 6 0 0 1-12 0V4z"/>' +
      '<path d="M12 16v4M8 20h8"/>' +
      '</svg>',
    radar:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="12" cy="12" r="9"/>' +
      '<circle cx="12" cy="12" r="4"/>' +
      '<path d="M12 12l6.3-6.3"/>' +
      '</svg>',
    home:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<path d="M3 10.5L12 3l9 7.5"/>' +
      '<path d="M5 9.5V20h14V9.5"/>' +
      '</svg>',
    disc:
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' +
      '<circle cx="12" cy="12" r="9"/>' +
      '<circle cx="12" cy="12" r="2.5"/>' +
      '</svg>'
  };

  /* ========================================================================
   * 3. Default State & Interactive Local Mock Backend (?mock=1)
   * ======================================================================== */

  function createEmptyState() {
    return {
      version: '2.0.0',
      ts: 0,
      device: {
        name: 'Xbox',
        model: 'Xbox Series X',
        modelKey: 'xbox_series_x',
        osVersion: '',
        ip: '',
        liveId: '',
        powerState: 'Unknown',
        connection: 'Disconnected',
        acceptsAnonymous: true,
        lastError: ''
      },
      nowPlaying: {
        appName: '',
        titleId: 0,
        isGame: false,
        art: '',
        playbackStatus: 'stopped',
        mediaType: 'none',
        title: '',
        subtitle: '',
        positionSec: 0,
        durationSec: 0,
        rate: 1.0,
        updatedAt: 0
      },
      keyboard: {
        active: false,
        prompt: '',
        maxLength: 256
      },
      room: {
        roomId: 0,
        name: '',
        roomName: '',
        volume: 0,
        level: 0,
        muted: false,
        powerOn: false,
        enabled: false,
        xboxSelected: false,
        hasVolumeControl: true,
        disabledReason: 'No room selected'
      },
      volume: null,
      storage: {
        freeGb: 0,
        totalGb: 0,
        freePct: 0,
        low: false,
        text: '',
        drives: []
      },
      library: {
        loading: false,
        updatedAt: 0,
        games: [],
        apps: []
      },
      people: {
        profile: { xuid: '', gamertag: '', gamerpic: '', gamerscore: 0 },
        lastAchievement: null,
        gamers: [],
        friends: { online: [], offline: [], offlineMoreCount: 0 }
      },
      auth: {
        status: 'none',
        statusText: 'Not signed in',
        reason: '',
        userCode: '',
        verificationUri: '',
        qrUrl: '',
        expiresAt: 0,
        mode: 'live'
      }
    };
  }

  function createMockState() {
    var nowSec = Math.floor(Date.now() / 1000);
    return {
      version: '2.0.0',
      ts: nowSec,
      device: {
        name: 'Living Room Xbox',
        model: 'Xbox Series X',
        modelKey: 'xbox_series_x',
        osVersion: '10.0.26100',
        ip: '192.168.1.50',
        liveId: 'FD00112233445566',
        powerState: 'On',
        connection: 'Connected',
        acceptsAnonymous: true,
        lastError: ''
      },
      nowPlaying: {
        appName: 'Halo Infinite',
        titleId: 2043073184,
        isGame: true,
        art: '',
        playbackStatus: 'playing',
        mediaType: 'game',
        title: 'Halo Infinite',
        subtitle: 'Big Team Battle — Fragmentation',
        positionSec: 0,
        durationSec: 0,
        rate: 1.0,
        updatedAt: nowSec
      },
      keyboard: {
        active: false,
        prompt: '',
        maxLength: 256
      },
      room: {
        roomId: 12,
        name: 'Media Room',
        roomName: 'Media Room',
        volume: 42,
        level: 42,
        muted: false,
        powerOn: true,
        enabled: true,
        xboxSelected: true,
        hasVolumeControl: true,
        disabledReason: ''
      },
      volume: {
        roomId: 12,
        roomName: 'Media Room',
        level: 42,
        muted: false,
        enabled: true,
        xboxSelected: true,
        hasVolumeControl: true,
        disabledReason: ''
      },
      storage: {
        freeGb: 184.2,
        totalGb: 802.0,
        freePct: 23,
        low: false,
        text: 'Internal: 184.2 GB free (23%)',
        drives: [
          {
            id: 'internal',
            name: 'Internal SSD',
            isDefault: true,
            freeGb: 184.2,
            totalGb: 802.0,
            freePct: 23
          },
          {
            id: 'expansion',
            name: 'Expansion Card',
            isDefault: false,
            freeGb: 312.5,
            totalGb: 920.0,
            freePct: 34
          }
        ]
      },
      library: {
        loading: false,
        updatedAt: nowSec,
        games: [
          { id: '9PP5G1F0C2B6', name: 'Halo Infinite', art: '', isGame: true, sizeGb: 68.4 },
          { id: '9NNX1VVR3KNQ', name: 'Forza Horizon 5', art: '', isGame: true, sizeGb: 132.8 },
          { id: '9P3J32CTXLRZ', name: 'Starfield', art: '', isGame: true, sizeGb: 118.2 },
          { id: '9NBLGGH5FV99', name: 'Rocket League', art: '', isGame: true, sizeGb: 26.5 },
          { id: '9N6X2N5S4G7H', name: 'Elden Ring', art: '', isGame: true, sizeGb: 64.1 },
          { id: '9N0G1234ABCD', name: 'Sea of Thieves', art: '', isGame: true, sizeGb: 94.0 }
        ],
        apps: [
          { id: '9WZDNCRFJ3TJ', name: 'Netflix', art: '', isGame: false, sizeGb: 0.2 },
          { id: '9NBLGGGZ3M6X', name: 'YouTube', art: '', isGame: false, sizeGb: 0.1 },
          { id: '9NXQXXLFST89', name: 'Disney+', art: '', isGame: false, sizeGb: 0.2 },
          { id: '9NBLGGH4Z1JC', name: 'Plex', art: '', isGame: false, sizeGb: 0.3 },
          { id: '9NCBCSZSJRSB', name: 'Spotify', art: '', isGame: false, sizeGb: 0.1 }
        ]
      },
      people: {
        profile: {
          xuid: '2533274790000001',
          gamertag: 'SpartanChief',
          gamerpic: '',
          gamerscore: 42580
        },
        lastAchievement: {
          name: 'First Victory',
          game: 'Halo Infinite',
          description: 'Win your first matchmade multiplayer game',
          gamerscore: 25,
          rarity: '12.4%',
          iconUrl: ''
        },
        gamers: [
          {
            slot: 1,
            enabled: true,
            gamertag: 'SpartanChief',
            online: true,
            gaming: true,
            playing: 'Halo Infinite',
            device: 'Xbox Series X',
            statusText: 'Playing Halo Infinite on Xbox Series X'
          },
          {
            slot: 2,
            enabled: true,
            gamertag: 'NovaRacer',
            online: true,
            gaming: true,
            playing: 'Forza Horizon 5',
            device: 'Xbox Series S',
            statusText: 'Playing Forza Horizon 5 on Xbox Series S'
          },
          {
            slot: 3,
            enabled: true,
            gamertag: 'PixelScout',
            online: true,
            gaming: false,
            playing: '',
            device: 'PC',
            statusText: 'Online on PC'
          },
          {
            slot: 4,
            enabled: true,
            gamertag: 'OrbitalNine',
            online: false,
            gaming: false,
            playing: '',
            device: '',
            statusText: 'Offline'
          }
        ],
        friends: {
          online: [
            {
              xuid: '2533274790000002',
              gamertag: 'NovaRacer',
              gamerpic: '',
              state: 'Online',
              statusText: 'Playing Forza Horizon 5',
              device: 'Xbox Series S'
            },
            {
              xuid: '2533274790000003',
              gamertag: 'PixelScout',
              gamerpic: '',
              state: 'Online',
              statusText: 'Xbox App — Browsing Store',
              device: 'PC'
            },
            {
              xuid: '2533274790000004',
              gamertag: 'CloudRunner',
              gamerpic: '',
              state: 'Away',
              statusText: 'Away — Xbox Cloud Gaming',
              device: 'Mobile'
            }
          ],
          offline: [
            {
              xuid: '2533274790000005',
              gamertag: 'OrbitalNine',
              gamerpic: '',
              state: 'Offline',
              lastSeenText: 'Last seen 2h ago',
              presenceText: 'Last seen 2h ago',
              statusText: 'Last seen 2h ago',
              device: ''
            },
            {
              xuid: '2533274790000006',
              gamertag: 'KestrelWing',
              gamerpic: '',
              state: 'Offline',
              lastSeenText: 'Last seen 1d ago',
              presenceText: 'Last seen 1d ago',
              statusText: 'Last seen 1d ago',
              device: ''
            }
          ],
          offlineMoreCount: 14
        }
      },
      auth: {
        status: 'ok',
        statusText: 'Signed in as SpartanChief',
        reason: '',
        userCode: '',
        verificationUri: '',
        qrUrl: '',
        expiresAt: 0,
        mode: 'live'
      }
    };
  }

  function createMockServer(deliver) {
    var mock = createMockState();

    function push(type, obj) {
      var b64 = encodeBase64Json(obj);
      deliver({
        devicecommand: {
          command: 'XBOX_UI',
          params: {
            param: [{ name: type, value: { static: b64 } }]
          }
        }
      });
    }

    function reply(req, ok, message) {
      if (req) {
        push('RESULT', { req: req, ok: !!ok, message: message || '' });
      }
    }

    return {
      handle: function (cmd) {
        var action = cmd.action;
        var payload = cmd.payload || {};
        var req = cmd.req;
        var nowSec = Math.floor(Date.now() / 1000);

        if (action === 'OPEN') {
          mock.ts = nowSec;
          push('SNAPSHOT', mock);
          return;
        }
        if (action === 'PING' || action === 'CLOSE' || action === 'SELECT_TAB') {
          return;
        }
        if (action === 'BUTTON') {
          if (payload.button === 'Xbox') {
            mock.nowPlaying = {
              appName: 'Home',
              titleId: 714681658,
              isGame: false,
              art: '',
              playbackStatus: 'stopped',
              mediaType: 'none',
              title: 'Xbox Home',
              subtitle: 'Dashboard',
              positionSec: 0,
              durationSec: 0,
              rate: 1.0,
              updatedAt: nowSec
            };
            push('PATCH', { nowPlaying: mock.nowPlaying });
          }
          return;
        }
        if (action === 'MEDIA') {
          var mc = payload.command;
          if (mc === 'Play/Pause') {
            mock.nowPlaying.playbackStatus =
              mock.nowPlaying.playbackStatus === 'playing' ? 'paused' : 'playing';
          } else if (mc === 'Play') {
            mock.nowPlaying.playbackStatus = 'playing';
          } else if (mc === 'Pause') {
            mock.nowPlaying.playbackStatus = 'paused';
          } else if (mc === 'Stop') {
            mock.nowPlaying.playbackStatus = 'stopped';
            mock.nowPlaying.positionSec = 0;
          } else if (mc === 'Seek' && typeof payload.seek_s === 'number') {
            mock.nowPlaying.positionSec = Math.max(
              0,
              Math.min(mock.nowPlaying.durationSec || 0, Math.round(payload.seek_s))
            );
          } else if (mc === 'Fast Forward') {
            mock.nowPlaying.positionSec = Math.min(
              mock.nowPlaying.durationSec || 0,
              (mock.nowPlaying.positionSec || 0) + 30
            );
          } else if (mc === 'Rewind') {
            mock.nowPlaying.positionSec = Math.max(0, (mock.nowPlaying.positionSec || 0) - 15);
          }
          mock.nowPlaying.updatedAt = nowSec;
          push('PATCH', { nowPlaying: mock.nowPlaying });
          reply(req, true, 'Media: ' + mc);
          return;
        }
        if (action === 'TEXT') {
          mock.keyboard.active = false;
          mock.keyboard.prompt = '';
          push('PATCH', { keyboard: mock.keyboard });
          reply(req, true, payload.submit ? 'Text submitted to Xbox' : 'Text sent to Xbox');
          return;
        }
        if (action === 'TEXT_CANCEL') {
          mock.keyboard.active = false;
          mock.keyboard.prompt = '';
          push('PATCH', { keyboard: mock.keyboard });
          reply(req, true, 'Keyboard cancelled');
          return;
        }
        if (action === 'POWER') {
          var pcmd = payload.command;
          if (pcmd === 'on') {
            mock.device.powerState = 'On';
            mock.device.connection = 'Connected';
            mock.room.powerOn = true;
            mock.room.enabled = true;
            mock.room.xboxSelected = true;
            mock.room.disabledReason = '';
            mock.volume.enabled = true;
            mock.volume.xboxSelected = true;
            mock.volume.disabledReason = '';
            push('PATCH', { device: mock.device, room: mock.room, volume: mock.volume });
            reply(req, true, 'Console waking up');
          } else if (pcmd === 'off') {
            mock.device.powerState = 'Asleep';
            mock.device.connection = 'Asleep';
            mock.nowPlaying.playbackStatus = 'stopped';
            push('PATCH', { device: mock.device, nowPlaying: mock.nowPlaying });
            reply(req, true, 'Console entering standby');
          } else if (pcmd === 'restart') {
            mock.device.connection = 'Connecting';
            push('PATCH', { device: mock.device });
            reply(req, true, 'Restarting console...');
            setTimeout(function () {
              mock.device.powerState = 'On';
              mock.device.connection = 'Connected';
              push('PATCH', { device: mock.device });
            }, 1500);
          }
          return;
        }
        if (action === 'VOLUME') {
          if (payload.command === 'mute') {
            mock.room.muted = !mock.room.muted;
          } else if (payload.command === 'up') {
            mock.room.muted = false;
            mock.room.volume = Math.min(100, mock.room.volume + 2);
          } else if (payload.command === 'down') {
            mock.room.volume = Math.max(0, mock.room.volume - 2);
          } else if (payload.command === 'set' && typeof payload.level === 'number') {
            mock.room.muted = false;
            mock.room.volume = Math.max(0, Math.min(100, Math.round(payload.level)));
          }
          mock.room.level = mock.room.volume;
          mock.volume.level = mock.room.volume;
          mock.volume.muted = mock.room.muted;
          push('PATCH', { room: mock.room, volume: mock.volume });
          return;
        }
        if (action === 'LAUNCH') {
          var allItems = mock.library.games.concat(mock.library.apps);
          var found = null;
          for (var i = 0; i < allItems.length; i++) {
            if (allItems[i].id === payload.id) {
              found = allItems[i];
              break;
            }
          }
          var name = (found && found.name) || payload.name || 'App';
          var isGame = found ? found.isGame : true;
          mock.nowPlaying = {
            appName: name,
            titleId: isGame ? 2043073184 : 181132920,
            isGame: isGame,
            art: '',
            playbackStatus: 'playing',
            mediaType: isGame ? 'game' : 'video',
            title: isGame ? name : name + ' — Featured Stream',
            subtitle: isGame ? 'Playing on Xbox Series X' : 'Season 1 · Episode 4',
            positionSec: isGame ? 0 : 742,
            durationSec: isGame ? 0 : 2840,
            rate: 1.0,
            updatedAt: nowSec
          };
          mock.device.powerState = 'On';
          mock.device.connection = 'Connected';
          push('PATCH', { device: mock.device, nowPlaying: mock.nowPlaying });
          reply(req, true, 'Launched ' + name);
          return;
        }
        if (action === 'REFRESH') {
          mock.library.updatedAt = nowSec;
          push('PATCH', { library: mock.library, people: mock.people, storage: mock.storage });
          reply(req, true, 'Refreshed ' + (payload.scope || 'all'));
          return;
        }
        if (action === 'AUTH') {
          if (payload.command === 'start') {
            var demoCode = 'WXYZ-4829';
            mock.auth = {
              status: 'code',
              statusText: 'Enter code ' + demoCode + ' at microsoft.com/link',
              reason: '',
              userCode: demoCode,
              verificationUri: 'https://www.microsoft.com/link',
              qrUrl: 'https://www.microsoft.com/link?otc=' + demoCode,
              expiresAt: nowSec + 900,
              mode: 'live'
            };
            push('PATCH', { auth: mock.auth });
            reply(req, true, 'Device code generated');
          } else if (payload.command === 'cancel') {
            mock.auth = {
              status: mock.people.profile.gamertag ? 'ok' : 'none',
              statusText: mock.people.profile.gamertag
                ? 'Signed in as ' + mock.people.profile.gamertag
                : 'Not signed in',
              reason: '',
              userCode: '',
              verificationUri: '',
              qrUrl: '',
              expiresAt: 0,
              mode: 'live'
            };
            push('PATCH', { auth: mock.auth });
            reply(req, true, 'Sign-in cancelled');
          } else if (payload.command === 'signout') {
            mock.auth = {
              status: 'none',
              statusText: 'Not signed in',
              reason: '',
              userCode: '',
              verificationUri: '',
              qrUrl: '',
              expiresAt: 0,
              mode: 'live'
            };
            mock.people.profile = { xuid: '', gamertag: '', gamerpic: '', gamerscore: 0 };
            push('PATCH', { auth: mock.auth, people: mock.people });
            reply(req, true, 'Signed out');
          }
          return;
        }
        if (action === 'DISCOVER') {
          reply(req, true, 'Found 1 console: Living Room Xbox (192.168.1.50)');
          return;
        }
        if (action === 'RECONNECT') {
          mock.device.connection = 'Connected';
          push('PATCH', { device: mock.device });
          reply(req, true, 'Reconnected to Living Room Xbox');
        }
      },
      // Demo helper exposed in mock mode so users can test keyboard active & sign-in completion
      completeDemoSignIn: function () {
        var fresh = createMockState();
        mock.auth = fresh.auth;
        mock.people = fresh.people;
        push('PATCH', { auth: mock.auth, people: mock.people });
      },
      toggleDemoKeyboard: function () {
        mock.keyboard.active = !mock.keyboard.active;
        mock.keyboard.prompt = mock.keyboard.active ? 'Search Xbox Store or enter message' : '';
        push('PATCH', { keyboard: mock.keyboard });
      }
    };
  }

  /* ========================================================================
   * 4. Unified Transport Layer (Navigator / Composer Preview / Mock)
   * ======================================================================== */

  function readParentOrSelfParams() {
    var selfParams = new URLSearchParams(window.location.search || '');
    var parentParams = null;
    try {
      if (window.parent && window.parent !== window && window.parent.location) {
        parentParams = new URLSearchParams(window.parent.location.search || '');
      }
    } catch (e) {
      parentParams = null;
    }

    function getParam(name) {
      if (parentParams && parentParams.get(name)) return parentParams.get(name);
      return selfParams.get(name) || '';
    }

    return {
      isPreview: selfParams.get('preview') === '1',
      isMock: selfParams.get('mock') === '1' || (parentParams && parentParams.get('mock') === '1'),
      initialTab: selfParams.get('tab') || 'remote',
      apitoken: getParam('apitoken'),
      apihost: getParam('apihost') || window.location.host || '',
      driverid: getParam('driverid')
    };
  }

  function resolveVolumeState(state) {
    var rawVol = state && state.volume && typeof state.volume === 'object' ? state.volume : null;
    var rawRoom = state && state.room && typeof state.room === 'object' ? state.room : null;
    var src = rawVol || rawRoom || {};
    var roomId = src.roomId || (rawRoom && rawRoom.roomId) || 0;
    var roomName =
      src.roomName ||
      src.name ||
      (rawRoom && (rawRoom.roomName || rawRoom.name)) ||
      '';
    var level =
      src.level !== undefined && src.level !== null
        ? src.level
        : src.volume !== undefined && src.volume !== null
          ? src.volume
          : 0;
    var muted = !!src.muted;
    var xboxSelected =
      typeof src.xboxSelected === 'boolean'
        ? src.xboxSelected
        : !!roomId && src.powerOn !== false;
    var hasVolumeControl =
      typeof src.hasVolumeControl === 'boolean' ? src.hasVolumeControl : true;
    var enabled;
    if (typeof src.enabled === 'boolean') {
      enabled = src.enabled;
    } else if (
      typeof src.xboxSelected === 'boolean' ||
      typeof src.hasVolumeControl === 'boolean'
    ) {
      enabled = xboxSelected && hasVolumeControl;
    } else {
      enabled = !!roomId && src.powerOn !== false;
    }

    var disabledReason = '';
    if (!enabled) {
      if (typeof src.disabledReason === 'string' && src.disabledReason.trim()) {
        disabledReason = src.disabledReason.trim();
      } else if (src.xboxSelected === false) {
        disabledReason = "The Xbox isn't selected in this room";
      } else if (src.hasVolumeControl === false) {
        disabledReason = 'No Volume Control';
      } else if (!roomId) {
        disabledReason = 'No room selected';
      } else if (src.powerOn === false) {
        disabledReason = "The Xbox isn't selected in this room";
      } else {
        disabledReason = 'No room selected';
      }
    }

    return {
      roomId: roomId,
      roomName: roomName,
      level: Math.max(0, Math.min(100, Math.round(Number(level) || 0))),
      muted: muted,
      enabled: enabled,
      xboxSelected: xboxSelected,
      hasVolumeControl: hasVolumeControl,
      disabledReason: disabledReason
    };
  }

  function formatFriendStatus(fr, isOnline) {
    if (!fr || typeof fr !== 'object') return isOnline ? 'Online' : 'Offline';
    var stateLow = String(fr.state || '').toLowerCase();
    var isOnlineState = stateLow === 'online';
    if (!isOnline || !isOnlineState) {
      if (fr.lastSeenText) return String(fr.lastSeenText);
      if (isOnline && stateLow === 'away') {
        return String(fr.presenceText || fr.statusText || 'Away');
      }
      return String(fr.presenceText || fr.statusText || 'Offline');
    }
    return String(fr.presenceText || fr.statusText || fr.state || 'Online');
  }

  function resolveApiOrigin(apihost, loc) {
    var host = String(apihost || '').trim();
    if (!host) return '';
    if (/^https?:\/\//i.test(host)) {
      return host.replace(/\/+$/, '');
    }
    var curLoc = loc || (typeof window !== 'undefined' && window.location) || null;
    var isHttpPage = !!(curLoc && curLoc.protocol === 'http:');
    var hostOnly = host.split(':')[0].toLowerCase();
    var isLocalHost =
      hostOnly === 'localhost' ||
      hostOnly === '127.0.0.1' ||
      hostOnly === '[::1]' ||
      hostOnly === '::1';
    var matchesPageHost = !!(
      curLoc &&
      curLoc.host &&
      curLoc.host.toLowerCase() === host.toLowerCase()
    );
    var scheme = isHttpPage && (isLocalHost || matchesPageHost) ? 'http://' : 'https://';
    return scheme + host;
  }

  function createTransport(options) {
    var cfg = options.config;
    var onEnvelope = options.onEnvelope;
    var onStatusChange = options.onStatusChange;
    var sessionId = makeId('ui');
    var mode = 'disconnected';
    var mockServer = null;
    var socket = null;
    var subscriptionId = null;
    var socketReady = false;
    var preSubQueue = [];
    var postChain = Promise.resolve();
    var pollFallbackTimer = null;
    var reconnectTimer = null;
    var reconnectAttempt = 0;
    var authExpired = false;
    var destroyed = false;

    function getApiOrigin() {
      return resolveApiOrigin(cfg.apihost);
    }

    function setTransportStatus(newMode, message, isError) {
      mode = newMode;
      if (typeof onStatusChange === 'function') {
        onStatusChange({
          mode: newMode,
          message: message || '',
          isError: !!isError,
          authExpired: authExpired,
          socketReady: socketReady
        });
      }
    }

    function makeEnvelope(action, payload, reqId) {
      var env = {
        action: action,
        session: sessionId,
        preview: !!cfg.isPreview,
        payload: payload || {}
      };
      if (reqId) env.req = reqId;
      return env;
    }

    /* --- Composer Pro Director REST + Socket.IO --- */

    function restPostCommand(envelope, isClose) {
      if (!cfg.apihost || !cfg.driverid || !cfg.apitoken) {
        return Promise.resolve();
      }
      var b64 = encodeBase64Json(envelope);
      var url =
        getApiOrigin() +
        '/api/v1/items/' +
        encodeURIComponent(cfg.driverid) +
        '/commands';
      var body = JSON.stringify({
        command: 'XBOX_CMD',
        tParams: { DATA: b64 },
        async: true
      });

      var fetchOpts = {
        method: 'POST',
        headers: {
          Authorization: 'Bearer ' + cfg.apitoken,
          'Content-Type': 'application/json'
        },
        body: body
      };
      if (isClose) {
        fetchOpts.keepalive = true;
      }

      var controller = null;
      var timeoutId = null;
      if (!isClose && typeof AbortController === 'function') {
        controller = new AbortController();
        fetchOpts.signal = controller.signal;
        timeoutId = setTimeout(function () {
          try {
            controller.abort();
          } catch (e) {
            // ignore
          }
        }, 8000);
      }

      return fetch(url, fetchOpts)
        .then(function (res) {
          if (timeoutId) clearTimeout(timeoutId);
          if (res.status === 401) {
            authExpired = true;
            setTransportStatus(
              'composer',
              'Composer session expired (HTTP 401). Reopen the driver Preview tab.',
              true
            );
          }
        })
        .catch(function (err) {
          if (timeoutId) clearTimeout(timeoutId);
          if (!isClose && !destroyed) {
            setTransportStatus(
              'composer',
              'Director command error: ' + (err && err.message ? err.message : 'network failure'),
              true
            );
          }
        });
    }

    function enqueueRestCommand(envelope, isClose) {
      if (isClose) {
        restPostCommand(envelope, true);
        return;
      }
      postChain = postChain.then(function () {
        return restPostCommand(envelope, false);
      });
    }

    function flushPreSubQueue() {
      var queued = preSubQueue.slice();
      preSubQueue = [];
      for (var i = 0; i < queued.length; i++) {
        enqueueRestCommand(queued[i], false);
      }
    }

    function startPollingFallback() {
      if (pollFallbackTimer || destroyed) return;
      pollFallbackTimer = setInterval(function () {
        if (destroyed || socketReady || authExpired) return;
        enqueueRestCommand(makeEnvelope('OPEN', { tab: options.getTab() }), false);
      }, 12000);
    }

    function stopPollingFallback() {
      if (pollFallbackTimer) {
        clearInterval(pollFallbackTimer);
        pollFallbackTimer = null;
      }
    }

    function loadSocketIoScript(callback) {
      if (typeof window.io === 'function') {
        callback(null);
        return;
      }
      var script = document.createElement('script');
      script.async = true;
      script.src =
        getApiOrigin() +
        '/socket.io/socket.io.js?JWT=' +
        encodeURIComponent(cfg.apitoken);
      script.onload = function () {
        callback(null);
      };
      script.onerror = function () {
        callback(new Error('Unable to load Director socket.io.js'));
      };
      document.head.appendChild(script);
    }

    function subscribeDirectorDataToUi(engineId) {
      var filter = JSON.stringify({ 'data.devicecommand.command': 'XBOX_UI' });
      var url =
        getApiOrigin() +
        '/api/v1/items/' +
        encodeURIComponent(cfg.driverid) +
        '/datatoui?messagefilterq=' +
        encodeURIComponent(filter) +
        '&SubscriptionClient=' +
        encodeURIComponent(engineId);

      fetch(url, {
        method: 'GET',
        headers: {
          Authorization: 'Bearer ' + cfg.apitoken
        }
      })
        .then(function (res) {
          if (res.status === 401) {
            authExpired = true;
            setTransportStatus(
              'composer',
              'Composer session expired (HTTP 401). Reopen the driver Preview tab.',
              true
            );
            throw new Error('401');
          }
          if (!res.ok) {
            throw new Error('HTTP ' + res.status);
          }
          return res.json();
        })
        .then(function (data) {
          if (destroyed || !socket) return;
          subscriptionId = data && data.subscriptionId;
          if (!subscriptionId) {
            throw new Error('Missing subscriptionId');
          }
          socket.on(subscriptionId, function (payload) {
            var frames = Array.isArray(payload) ? payload : [payload];
            for (var i = 0; i < frames.length; i++) {
              var frame = frames[i];
              if (frame) {
                onEnvelope(frame.data !== undefined ? frame.data : frame);
              }
            }
          });
          socket.emit('startSubscription', subscriptionId);
          socketReady = true;
          reconnectAttempt = 0;
          stopPollingFallback();
          setTransportStatus('composer', 'Connected to Director (Preview)', false);
          flushPreSubQueue();
        })
        .catch(function (err) {
          if (destroyed || authExpired) return;
          setTransportStatus(
            'composer',
            'Live subscription fallback active (' + (err && err.message ? err.message : 'retry') + ')',
            false
          );
          flushPreSubQueue();
          startPollingFallback();
        });
    }

    function connectComposerSocket() {
      if (destroyed || authExpired) return;
      loadSocketIoScript(function (err) {
        if (destroyed) return;
        if (err || typeof window.io !== 'function') {
          setTransportStatus('composer', 'Director live stream unavailable; using REST polling.', false);
          flushPreSubQueue();
          startPollingFallback();
          return;
        }
        try {
          if (socket) {
            try {
              socket.disconnect();
            } catch (e) {
              // ignore
            }
            socket = null;
          }
          socket = window.io.connect(getApiOrigin(), {
            forceNew: true,
            query: 'JWT=' + cfg.apitoken,
            transports: ['polling', 'websocket']
          });

          socket.on('connect', function () {
            var engineId =
              socket && socket.io && socket.io.engine && socket.io.engine.id
                ? socket.io.engine.id
                : socket.id;
            if (engineId) {
              subscribeDirectorDataToUi(engineId);
            } else {
              flushPreSubQueue();
            }
          });

          socket.on('disconnect', function () {
            socketReady = false;
            if (destroyed || authExpired) return;
            setTransportStatus('composer', 'Director stream disconnected — reconnecting...', false);
            startPollingFallback();
            scheduleReconnect();
          });

          socket.on('connect_error', function () {
            socketReady = false;
            if (destroyed || authExpired) return;
            setTransportStatus('composer', 'Waiting for Director stream...', false);
            flushPreSubQueue();
            startPollingFallback();
            scheduleReconnect();
          });
        } catch (e) {
          flushPreSubQueue();
          startPollingFallback();
        }
      });

      // Never leave initial OPEN queued forever if socket handshake stalls
      setTimeout(function () {
        if (!socketReady && preSubQueue.length > 0 && !destroyed) {
          flushPreSubQueue();
        }
      }, 2500);
    }

    function scheduleReconnect() {
      if (reconnectTimer || destroyed || authExpired) return;
      var delay = Math.min(15000, 1500 * Math.pow(1.6, reconnectAttempt));
      reconnectAttempt++;
      reconnectTimer = setTimeout(function () {
        reconnectTimer = null;
        if (!socketReady && !destroyed && !authExpired) {
          connectComposerSocket();
        }
      }, delay);
    }

    /* --- Public Transport API --- */

    function start() {
      if (cfg.isMock) {
        enableMock();
        return;
      }

      if (window.C4 && typeof window.C4.sendCommand === 'function') {
        mode = 'navigator';
        window.onDataToUi = function (msg) {
          onEnvelope(msg);
        };
        try {
          if (typeof window.C4.subscribeToDataToUi === 'function') {
            window.C4.subscribeToDataToUi(true);
          }
        } catch (e) {
          // ignore
        }
        setTransportStatus('navigator', 'Control4 Navigator', false);
        return;
      }

      if (cfg.isPreview) {
        if (!cfg.apitoken || !cfg.driverid || !cfg.apihost) {
          setTransportStatus(
            'disconnected',
            'Composer Pro API token or driver ID not found in URL.',
            true
          );
          return;
        }
        mode = 'composer';
        setTransportStatus('composer', 'Connecting to Director...', false);
        connectComposerSocket();
        return;
      }

      setTransportStatus(
        'disconnected',
        'Control4 bridge not detected (opened outside Navigator/Composer).',
        false
      );
    }

    function enableMock() {
      mode = 'mock';
      mockServer = createMockServer(onEnvelope);
      setTransportStatus('mock', 'Interactive Demo Mode', false);
      send('OPEN', { tab: options.getTab() });
    }

    function send(action, payload, reqId) {
      var env = makeEnvelope(action, payload, reqId);
      if (mode === 'mock' && mockServer) {
        mockServer.handle(env);
        return;
      }
      if (mode === 'navigator' && window.C4 && typeof window.C4.sendCommand === 'function') {
        var b64 = encodeBase64Json(env);
        try {
          window.C4.sendCommand('XBOX_CMD', JSON.stringify({ DATA: b64 }), false, false);
        } catch (e) {
          setTransportStatus('navigator', 'Command send error: ' + e.message, true);
        }
        return;
      }
      if (mode === 'composer') {
        if (action === 'CLOSE') {
          enqueueRestCommand(env, true);
        } else if (!socketReady && action === 'OPEN' && preSubQueue.length < 4) {
          preSubQueue.push(env);
        } else {
          enqueueRestCommand(env, false);
        }
      }
    }

    function destroy() {
      destroyed = true;
      stopPollingFallback();
      if (reconnectTimer) clearTimeout(reconnectTimer);
      if (socket) {
        try {
          socket.disconnect();
        } catch (e) {
          // ignore
        }
      }
    }

    return {
      start: start,
      send: send,
      enableMock: enableMock,
      destroy: destroy,
      getMode: function () { return mode; },
      getSessionId: function () { return sessionId; },
      getMockServer: function () { return mockServer; }
    };
  }

  /* ========================================================================
   * 5. Application Store & UI Renderer
   * ======================================================================== */

  function bootApp() {
    var rootEl = document.getElementById('app');
    if (!rootEl) return;

    // Viewport height fix for embedded T3/T4/T5 WebViews
    function syncViewportHeight() {
      var h = document.documentElement.clientHeight;
      if (!h || h < 120) {
        h = window.innerHeight || (window.screen && window.screen.availHeight) || 720;
      }
      document.documentElement.style.setProperty('--app-h', h + 'px');
    }
    syncViewportHeight();
    window.addEventListener('resize', syncViewportHeight);
    window.addEventListener('orientationchange', function () {
      setTimeout(syncViewportHeight, 120);
    });

    var config = readParentOrSelfParams();
    var validTabs = { remote: true, games: true, people: true };

    var ui = {
      state: createEmptyState(),
      activeTab: validTabs[config.initialTab] ? config.initialTab : 'remote',
      padMode: 'dpad', // 'dpad' | 'touchpad'
      libraryFilter: 'all', // 'all' | 'games' | 'apps'
      searchQuery: '',
      launchingId: '',
      powerMenuOpen: false,
      authModalOpen: false,
      kbdModalOpen: false,
      signOutConfirm: false,
      kbdDraft: '',
      transport: {
        mode: 'disconnected',
        message: '',
        isError: false,
        authExpired: false,
        socketReady: false
      },
      pendingReqs: {},
      toasts: [],
      lastAuthStatus: ''
    };

    var transport = createTransport({
      config: config,
      getTab: function () { return ui.activeTab; },
      onEnvelope: handleDataToUi,
      onStatusChange: function (status) {
        ui.transport = status;
        renderNoticeBanner();
        renderHeader();
        postPreviewStatus();
      }
    });

    /* --- Incoming DataToUI Dispatcher --- */

    function handleDataToUi(rawMsg) {
      var map = normalizeDataToUiEnvelope(rawMsg);
      if (!map) return;

      if (map.SNAPSHOT) {
        try {
          var snap = decodeBase64Json(map.SNAPSHOT);
          if (snap && typeof snap === 'object') {
            applySnapshot(snap);
          }
        } catch (e) {
          // ignore malformed payload
        }
      }

      if (map.PATCH) {
        try {
          var patch = decodeBase64Json(map.PATCH);
          if (patch && typeof patch === 'object') {
            applyPatch(patch);
          }
        } catch (e) {
          // ignore malformed payload
        }
      }

      if (map.RESULT) {
        try {
          var res = decodeBase64Json(map.RESULT);
          if (res && typeof res === 'object') {
            handleResult(res);
          }
        } catch (e) {
          // ignore malformed payload
        }
      }
    }

    function applySnapshot(snap) {
      var base = createEmptyState();
      var keys = Object.keys(base);
      for (var i = 0; i < keys.length; i++) {
        var k = keys[i];
        if (snap[k] !== undefined && snap[k] !== null) {
          base[k] = snap[k];
        }
      }
      var prevAuth = ui.state.auth && ui.state.auth.status;
      ui.state = base;
      checkAuthTransition(prevAuth, ui.state.auth && ui.state.auth.status);
      renderAll();
      postPreviewStatus();
    }

    function applyPatch(patch) {
      var prevAuth = ui.state.auth && ui.state.auth.status;
      var keys = Object.keys(patch);
      for (var i = 0; i < keys.length; i++) {
        var k = keys[i];
        if (patch[k] !== undefined && patch[k] !== null) {
          ui.state[k] = patch[k];
        }
      }
      if (patch.room && !patch.volume) {
        ui.state.volume = null;
      }
      checkAuthTransition(prevAuth, ui.state.auth && ui.state.auth.status);

      if (patch.device || patch.auth || patch.keyboard) {
        renderHeader();
        renderNoticeBanner();
      }
      if (patch.nowPlaying || patch.device) {
        renderNowPlaying();
      }
      if (patch.people) {
        renderTabBar();
        if (ui.activeTab === 'people') renderPeopleTab();
      }
      if (patch.volume || patch.room) {
        renderVolumeDock();
      }
      if (patch.keyboard) {
        renderKeyboardControls();
        if (ui.kbdModalOpen) renderKbdModal();
      }
      if (patch.library || patch.storage || patch.auth) {
        if (ui.activeTab === 'games') renderGamesTab();
      }
      if (patch.auth || patch.device) {
        if (ui.authModalOpen) renderAuthModal();
      }
      postPreviewStatus();
    }

    function checkAuthTransition(prevStatus, nextStatus) {
      if (prevStatus === 'code' && nextStatus === 'ok') {
        ui.signOutConfirm = false;
        showToast('Signed in to Microsoft Account', 'ok');
        if (ui.authModalOpen) {
          ui.authModalOpen = false;
          renderAuthModal();
        }
      }
      ui.lastAuthStatus = nextStatus || '';
    }

    function handleResult(res) {
      if (res.req && ui.pendingReqs[res.req]) {
        var meta = ui.pendingReqs[res.req];
        delete ui.pendingReqs[res.req];
        if (meta.action === 'LAUNCH' && ui.launchingId === meta.id) {
          ui.launchingId = '';
          if (ui.activeTab === 'games') renderGamesTab();
        }
      }
      if (res.message) {
        showToast(res.message, res.ok ? 'ok' : 'err');
      } else if (!res.ok) {
        showToast('Command failed', 'err');
      }
    }

    function sendTracked(action, payload, meta) {
      var req = makeId('req');
      ui.pendingReqs[req] = meta || { action: action };
      transport.send(action, payload, req);
      return req;
    }

    function postPreviewStatus() {
      if (!config.isPreview || !window.parent || window.parent === window) return;
      try {
        var dev = ui.state.device || {};
        var auth = ui.state.auth || {};
        var np = ui.state.nowPlaying || {};
        var st = ui.state.storage || {};
        var prof = (ui.state.people && ui.state.people.profile) || {};
        window.parent.postMessage(
          {
            type: 'XBOX_PREVIEW_STATUS',
            status: {
              tab: ui.activeTab,
              transportMode: ui.transport.mode,
              transportMessage: ui.transport.message,
              authExpired: ui.transport.authExpired,
              deviceName: dev.name || 'Xbox',
              model: dev.model || '',
              ip: dev.ip || '',
              liveId: dev.liveId || '',
              powerState: dev.powerState || 'Unknown',
              connection: dev.connection || 'Disconnected',
              nowPlaying: np.title || np.appName || '',
              authStatus: auth.status || 'none',
              authText: auth.statusText || 'Not signed in',
              gamertag: prof.gamertag || '',
              gamerscore: prof.gamerscore || 0,
              storageText: st.text || ''
            }
          },
          window.location.origin
        );
      } catch (e) {
        // ignore cross-origin restrictions
      }
    }

    /* --- Toast Notifications --- */

    function showToast(text, kind) {
      var id = makeId('toast');
      ui.toasts.push({ id: id, text: text, kind: kind || '' });
      if (ui.toasts.length > 3) ui.toasts.shift();
      renderToasts();
      setTimeout(function () {
        ui.toasts = ui.toasts.filter(function (t) { return t.id !== id; });
        renderToasts();
      }, 3000);
    }

    /* --- Shell DOM Skeleton --- */

    rootEl.innerHTML =
      '<div class="app-shell">' +
      '  <header id="hdr-bar" class="header-bar"></header>' +
      '  <div id="notice-slot"></div>' +
      '  <section id="np-slot"></section>' +
      '  <nav id="tab-bar" class="tab-bar" role="tablist"></nav>' +
      '  <main class="main-stage">' +
      '    <section id="panel-remote" class="tab-panel" role="tabpanel"></section>' +
      '    <section id="panel-games" class="tab-panel" role="tabpanel" hidden></section>' +
      '    <section id="panel-people" class="tab-panel" role="tabpanel" hidden></section>' +
      '  </main>' +
      '</div>' +
      '<div id="auth-modal-slot"></div>' +
      '<div id="kbd-modal-slot"></div>' +
      '<div id="toast-stack" class="toast-stack" aria-live="polite"></div>';

    /* --- Static Controls Skeleton (prevents re-rendering inputs/sliders) --- */

    function initControlsSkeleton() {
      var panel = document.getElementById('panel-remote');
      panel.innerHTML =
        '<div class="controls-grid">' +
        '  <div class="card-panel controller-canvas">' +
        '    <div class="shoulder-row">' +
        '      <button type="button" class="shoulder-btn is-trigger" data-xbox-btn="LT" aria-label="Left Trigger">LT</button>' +
        '      <button type="button" class="shoulder-btn" data-xbox-btn="LB" aria-label="Left Bumper">LB</button>' +
        '      <div class="pad-mode-toggle" role="group" aria-label="Navigation mode">' +
        '        <button type="button" class="pad-mode-btn is-active" data-pad-mode="dpad">D-Pad</button>' +
        '        <button type="button" class="pad-mode-btn" data-pad-mode="touchpad">Touchpad</button>' +
        '      </div>' +
        '      <button type="button" class="shoulder-btn" data-xbox-btn="RB" aria-label="Right Bumper">RB</button>' +
        '      <button type="button" class="shoulder-btn is-trigger" data-xbox-btn="RT" aria-label="Right Trigger">RT</button>' +
        '    </div>' +
        '    <div class="gamepad-main">' +
        '      <div class="dpad-wrap">' +
        '        <div id="dpad-container" class="dpad-grid">' +
        '          <button type="button" class="dpad-btn dpad-up" data-xbox-btn="Up" data-repeat="1" aria-label="D-Pad Up">' + ICONS.chevronUp + '</button>' +
        '          <button type="button" class="dpad-btn dpad-left" data-xbox-btn="Left" data-repeat="1" aria-label="D-Pad Left">' + ICONS.chevronLeft + '</button>' +
        '          <div class="dpad-center" aria-hidden="true">PAD</div>' +
        '          <button type="button" class="dpad-btn dpad-right" data-xbox-btn="Right" data-repeat="1" aria-label="D-Pad Right">' + ICONS.chevronRight + '</button>' +
        '          <button type="button" class="dpad-btn dpad-down" data-xbox-btn="Down" data-repeat="1" aria-label="D-Pad Down">' + ICONS.chevronDown + '</button>' +
        '        </div>' +
        '        <div id="touchpad-container" class="touchpad-surface" hidden>' +
        '          <span class="touchpad-hint">Swipe to Navigate</span>' +
        '          <span class="touchpad-sub">Tap = A &middot; Hold = B</span>' +
        '          <span id="touchpad-feedback" class="touchpad-feedback"></span>' +
        '        </div>' +
        '      </div>' +
        '      <div class="center-cluster">' +
        '        <button type="button" class="nexus-btn" data-xbox-btn="Xbox" aria-label="Xbox Nexus Button">' + ICONS.xbox + '</button>' +
        '        <div class="system-btn-pair">' +
        '          <button type="button" class="sys-btn" data-xbox-btn="View" title="View" aria-label="View">' + ICONS.viewBtn + '</button>' +
        '          <button type="button" class="sys-btn" data-xbox-btn="Menu" title="Menu" aria-label="Menu">' + ICONS.menuBtn + '</button>' +
        '        </div>' +
        '      </div>' +
        '      <div class="abxy-wrap">' +
        '        <div class="abxy-grid">' +
        '          <button type="button" class="face-btn face-y" data-xbox-btn="Y" aria-label="Y Button">Y</button>' +
        '          <button type="button" class="face-btn face-x" data-xbox-btn="X" aria-label="X Button">X</button>' +
        '          <button type="button" class="face-btn face-b" data-xbox-btn="B" aria-label="B Button">B</button>' +
        '          <button type="button" class="face-btn face-a" data-xbox-btn="A" aria-label="A Button">A</button>' +
        '        </div>' +
        '      </div>' +
        '    </div>' +
        '    <div class="stick-row">' +
        '      <button type="button" class="stick-btn" data-xbox-btn="LS" aria-label="Left Stick Click">LS Click</button>' +
        '      <button type="button" class="stick-btn" data-xbox-btn="RS" aria-label="Right Stick Click">RS Click</button>' +
        '    </div>' +
        '  </div>' +
        '  <div class="utility-rail">' +
        '    <div class="card-panel">' +
        '      <div class="section-label"><span>Media Playback</span></div>' +
        '      <div class="media-strip">' +
        '        <button type="button" class="media-btn" data-media-cmd="Previous" title="Previous" aria-label="Previous">' + ICONS.prev + '</button>' +
        '        <button type="button" class="media-btn" data-media-cmd="Rewind" title="Rewind" aria-label="Rewind">' + ICONS.rewind + '</button>' +
        '        <button type="button" class="media-btn is-primary" data-media-cmd="Play/Pause" title="Play / Pause" aria-label="Play or Pause">' + ICONS.playPause + '</button>' +
        '        <button type="button" class="media-btn" data-media-cmd="Stop" title="Stop" aria-label="Stop">' + ICONS.stop + '</button>' +
        '        <button type="button" class="media-btn" data-media-cmd="Fast Forward" title="Fast Forward" aria-label="Fast Forward">' + ICONS.ff + '</button>' +
        '        <button type="button" class="media-btn" data-media-cmd="Next" title="Next" aria-label="Next">' + ICONS.next + '</button>' +
        '      </div>' +
        '    </div>' +
        '    <div id="inline-kbd-card" class="card-panel kbd-card">' +
        '      <div class="section-label"><span>Xbox Keyboard</span><span id="inline-kbd-badge"></span></div>' +
        '      <div id="inline-kbd-prompt" class="kbd-prompt" hidden></div>' +
        '      <div class="kbd-input-row">' +
        '        <input id="inline-kbd-input" type="text" class="text-input" placeholder="Type text for Xbox..." autocomplete="off" />' +
        '        <button type="button" id="inline-kbd-enter" class="btn-primary">Enter</button>' +
        '      </div>' +
        '      <div class="kbd-actions-row">' +
        '        <button type="button" id="inline-kbd-send" class="btn-secondary">Send Text</button>' +
        '        <button type="button" id="inline-kbd-bksp" class="btn-secondary">Backspace</button>' +
        '        <button type="button" id="inline-kbd-cancel" class="btn-secondary">Cancel</button>' +
        '      </div>' +
        '    </div>' +
        '    <div id="volume-dock-card" class="card-panel volume-dock">' +
        '      <div class="section-label"><span id="vol-room-name">Room Volume</span><span id="vol-readout" class="vol-readout">--</span></div>' +
        '      <div class="volume-row">' +
        '        <button type="button" id="vol-mute-btn" class="vol-btn" aria-label="Toggle Mute">' + ICONS.volOn + '</button>' +
        '        <button type="button" id="vol-down-btn" class="vol-btn" data-vol-repeat="down" aria-label="Volume Down">&minus;</button>' +
        '        <div class="vol-slider-wrap">' +
        '          <input id="vol-slider" type="range" min="0" max="100" value="0" class="vol-slider" aria-label="Room volume level" />' +
        '        </div>' +
        '        <button type="button" id="vol-up-btn" class="vol-btn" data-vol-repeat="up" aria-label="Volume Up">+</button>' +
        '      </div>' +
        '      <div id="vol-disabled-note" class="vol-disabled-note" hidden></div>' +
        '    </div>' +
        '  </div>' +
        '</div>';

      bindControlsEvents(panel);
    }

    function bindControlsEvents(panel) {
      // Press-and-hold helper for buttons & volume
      var holdTimeout = null;
      var holdInterval = null;
      var activePressedEl = null;

      function clearHold() {
        if (holdTimeout) { clearTimeout(holdTimeout); holdTimeout = null; }
        if (holdInterval) { clearInterval(holdInterval); holdInterval = null; }
        if (activePressedEl) {
          activePressedEl.classList.remove('is-pressed');
          activePressedEl = null;
        }
      }

      window.addEventListener('pointerup', clearHold);
      window.addEventListener('pointercancel', clearHold);

      panel.addEventListener('pointerdown', function (ev) {
        var btn = ev.target.closest('[data-xbox-btn]');
        if (btn) {
          ev.preventDefault();
          var bName = btn.getAttribute('data-xbox-btn');
          clearHold();
          activePressedEl = btn;
          btn.classList.add('is-pressed');
          transport.send('BUTTON', { button: bName });
          if (btn.getAttribute('data-repeat') === '1') {
            holdTimeout = setTimeout(function () {
              holdInterval = setInterval(function () {
                transport.send('BUTTON', { button: bName });
              }, 145);
            }, 380);
          }
          return;
        }

        var mBtn = ev.target.closest('[data-media-cmd]');
        if (mBtn) {
          ev.preventDefault();
          var mCmd = mBtn.getAttribute('data-media-cmd');
          mBtn.classList.add('is-pressed');
          setTimeout(function () { mBtn.classList.remove('is-pressed'); }, 140);
          transport.send('MEDIA', { command: mCmd });
          return;
        }

        var vBtn = ev.target.closest('[data-vol-repeat]');
        if (vBtn && !vBtn.disabled) {
          ev.preventDefault();
          var dir = vBtn.getAttribute('data-vol-repeat');
          clearHold();
          activePressedEl = vBtn;
          vBtn.classList.add('is-pressed');
          sendVolume(dir);
          holdTimeout = setTimeout(function () {
            holdInterval = setInterval(function () {
              sendVolume(dir);
            }, 160);
          }, 380);
        }
      });

      // Pad mode switch (D-Pad vs Touchpad)
      panel.addEventListener('click', function (ev) {
        var modeBtn = ev.target.closest('[data-pad-mode]');
        if (!modeBtn) return;
        ui.padMode = modeBtn.getAttribute('data-pad-mode');
        var all = panel.querySelectorAll('[data-pad-mode]');
        for (var i = 0; i < all.length; i++) {
          all[i].classList.toggle('is-active', all[i].getAttribute('data-pad-mode') === ui.padMode);
        }
        document.getElementById('dpad-container').hidden = ui.padMode !== 'dpad';
        document.getElementById('touchpad-container').hidden = ui.padMode !== 'touchpad';
      });

      // Touchpad gesture surface
      var pad = document.getElementById('touchpad-container');
      var padFeedback = document.getElementById('touchpad-feedback');
      var padState = { active: false, x: 0, y: 0, moved: false, holdTimer: null, held: false };
      var fbTimer = null;

      function flashPad(label) {
        padFeedback.textContent = label;
        padFeedback.classList.add('is-visible');
        if (fbTimer) clearTimeout(fbTimer);
        fbTimer = setTimeout(function () {
          padFeedback.classList.remove('is-visible');
        }, 550);
      }

      pad.addEventListener('pointerdown', function (ev) {
        ev.preventDefault();
        if (pad.setPointerCapture) {
          try { pad.setPointerCapture(ev.pointerId); } catch (e) { /* ignore */ }
        }
        padState.active = true;
        padState.x = ev.clientX;
        padState.y = ev.clientY;
        padState.moved = false;
        padState.held = false;
        padState.holdTimer = setTimeout(function () {
          if (padState.active && !padState.moved) {
            padState.held = true;
            transport.send('BUTTON', { button: 'B' });
            flashPad('Back (B)');
          }
        }, 520);
      });

      pad.addEventListener('pointermove', function (ev) {
        if (!padState.active) return;
        var dx = ev.clientX - padState.x;
        var dy = ev.clientY - padState.y;
        var threshold = 34;
        if (Math.abs(dx) >= threshold || Math.abs(dy) >= threshold) {
          padState.moved = true;
          if (padState.holdTimer) { clearTimeout(padState.holdTimer); padState.holdTimer = null; }
          var dir;
          if (Math.abs(dx) > Math.abs(dy)) {
            dir = dx > 0 ? 'Right' : 'Left';
          } else {
            dir = dy > 0 ? 'Down' : 'Up';
          }
          padState.x = ev.clientX;
          padState.y = ev.clientY;
          transport.send('BUTTON', { button: dir });
          flashPad(dir);
        }
      });

      function endPad(ev) {
        if (!padState.active) return;
        if (padState.holdTimer) { clearTimeout(padState.holdTimer); padState.holdTimer = null; }
        var wasTap = !padState.moved && !padState.held && ev.type === 'pointerup';
        padState.active = false;
        if (wasTap) {
          transport.send('BUTTON', { button: 'A' });
          flashPad('Select (A)');
        }
      }
      pad.addEventListener('pointerup', endPad);
      pad.addEventListener('pointercancel', endPad);

      // Inline Keyboard controls
      var kbdInput = document.getElementById('inline-kbd-input');
      kbdInput.addEventListener('input', function () {
        ui.kbdDraft = kbdInput.value;
      });
      kbdInput.addEventListener('keydown', function (ev) {
        if (ev.key === 'Enter') {
          ev.preventDefault();
          submitKeyboardText(true);
        }
      });
      document.getElementById('inline-kbd-enter').addEventListener('click', function () {
        submitKeyboardText(true);
      });
      document.getElementById('inline-kbd-send').addEventListener('click', function () {
        submitKeyboardText(false);
      });
      document.getElementById('inline-kbd-bksp').addEventListener('click', function () {
        handleKeyboardBackspace();
      });
      document.getElementById('inline-kbd-cancel').addEventListener('click', function () {
        ui.kbdDraft = '';
        kbdInput.value = '';
        sendTracked('TEXT_CANCEL', {});
      });

      // Volume controls
      var muteBtn = document.getElementById('vol-mute-btn');
      var slider = document.getElementById('vol-slider');
      var sliderDebounce = null;

      muteBtn.addEventListener('click', function () {
        if (!muteBtn.disabled) sendVolume('mute');
      });

      slider.addEventListener('input', function () {
        var val = parseInt(slider.value, 10) || 0;
        document.getElementById('vol-readout').textContent = val + '%';
        if (sliderDebounce) clearTimeout(sliderDebounce);
        sliderDebounce = setTimeout(function () {
          sendVolume('set', val);
        }, 120);
      });

      slider.addEventListener('change', function () {
        if (sliderDebounce) { clearTimeout(sliderDebounce); sliderDebounce = null; }
        sendVolume('set', parseInt(slider.value, 10) || 0);
      });
    }

    function sendVolume(cmd, level) {
      var volState = resolveVolumeState(ui.state);
      if (!volState.enabled) return;
      var payload = { command: cmd };
      if (volState.roomId) payload.roomId = volState.roomId;
      if (cmd === 'set') payload.level = level;
      transport.send('VOLUME', payload);
    }

    function submitKeyboardText(submit) {
      var text = ui.kbdDraft;
      sendTracked('TEXT', { text: text, submit: !!submit });
      if (submit) {
        ui.kbdDraft = '';
        var inlineInput = document.getElementById('inline-kbd-input');
        if (inlineInput) inlineInput.value = '';
        var modalInput = document.getElementById('modal-kbd-input');
        if (modalInput) modalInput.value = '';
      }
    }

    function handleKeyboardBackspace() {
      if (ui.kbdDraft.length > 0) {
        ui.kbdDraft = ui.kbdDraft.slice(0, -1);
        var inlineInput = document.getElementById('inline-kbd-input');
        if (inlineInput) inlineInput.value = ui.kbdDraft;
        var modalInput = document.getElementById('modal-kbd-input');
        if (modalInput) modalInput.value = ui.kbdDraft;
        transport.send('TEXT', { text: ui.kbdDraft, submit: false });
      } else {
        // On Xbox on-screen keyboard, X acts as Backspace
        transport.send('BUTTON', { button: 'X' });
      }
    }

    /* --- Render Functions --- */

    function renderHeader() {
      var el = document.getElementById('hdr-bar');
      var dev = ui.state.device || {};
      var auth = ui.state.auth || {};
      var kbd = ui.state.keyboard || {};
      var prof = (ui.state.people && ui.state.people.profile) || {};

      var pState = String(dev.powerState || 'Unknown');
      var pLower = pState.toLowerCase();
      var pillClass = 'is-offline';
      var pillLabel = pState;
      if (pLower === 'on' || pLower === 'awake') {
        pillClass = 'is-on';
        pillLabel = 'On';
      } else if (pLower === 'asleep' || pLower === 'standby') {
        pillClass = 'is-asleep';
        pillLabel = 'Asleep';
      } else if (pLower === 'unknown' || !pState) {
        pillClass = 'is-offline';
        pillLabel = dev.connection === 'Connected' ? 'On' : 'Offline';
      }

      var modeTag = '';
      if (ui.transport.mode === 'mock') {
        modeTag = '<span class="mode-badge">Demo</span>';
      } else if (config.isPreview) {
        modeTag = '<span class="mode-badge">Preview</span>';
      }

      var signedIn = auth.status === 'ok';
      var needsAuth = auth.status === 'needed' || auth.status === 'code';
      var acctText = signedIn
        ? prof.gamertag || (auth.statusText || '').replace(/^Signed in as\s*/i, '') || 'Signed In'
        : auth.status === 'code'
          ? 'Enter Code'
          : 'Sign In';

      el.innerHTML =
        '<div class="header-left">' +
        '  <div class="brand-mark">' + ICONS.xbox + '</div>' +
        '  <div class="console-meta">' +
        '    <div class="console-title-row">' +
        '      <span class="console-name">' + escapeHtml(dev.name || 'Xbox') + '</span>' +
        '      <span class="status-pill ' + pillClass + '"><span class="status-dot"></span>' + escapeHtml(pillLabel) + '</span>' +
        modeTag +
        '    </div>' +
        '    <div class="console-sub">' +
        '      <span>' + escapeHtml(dev.model || 'Xbox Console') + '</span>' +
        (dev.connection ? '<span class="hide-xs">&middot; ' + escapeHtml(dev.connection) + '</span>' : '') +
        '    </div>' +
        '  </div>' +
        '</div>' +
        '<div class="header-actions">' +
        '  <button type="button" id="hdr-kbd-btn" class="hdr-btn icon-only ' + (kbd.active ? 'kbd-active' : '') + '" title="Xbox Keyboard" aria-label="Open Xbox Keyboard">' + ICONS.keyboard + '</button>' +
        '  <div class="popover-anchor">' +
        '    <button type="button" id="hdr-power-btn" class="hdr-btn icon-only ' + (pillClass === 'is-on' ? 'power-on-state' : '') + '" title="Power Controls" aria-label="Power Menu">' + ICONS.power + '</button>' +
        '    <div id="power-popover" class="popover-menu" ' + (ui.powerMenuOpen ? '' : 'hidden') + '>' +
        '      <button type="button" class="popover-item item-green" data-power-act="on">' + ICONS.power + '<span>Power On</span></button>' +
        '      <button type="button" class="popover-item item-amber" data-power-act="off">' + ICONS.moon + '<span>Sleep / Turn Off</span></button>' +
        '      <button type="button" class="popover-item item-red" data-power-act="restart">' + ICONS.restart + '<span>Restart Console</span></button>' +
        '      <div class="popover-divider"></div>' +
        '      <button type="button" class="popover-item item-blue" data-sys-act="reconnect">' + ICONS.refresh + '<span>Reconnect Local</span></button>' +
        '      <button type="button" class="popover-item item-blue" data-sys-act="discover">' + ICONS.radar + '<span>Discover Consoles</span></button>' +
        (ui.transport.mode === 'mock'
          ? '<div class="popover-divider"></div><button type="button" class="popover-item item-green" data-sys-act="demo-kbd">' + ICONS.keyboard + '<span>Demo: Toggle Keyboard</span></button>'
          : '') +
        '    </div>' +
        '  </div>' +
        '  <button type="button" id="hdr-acct-btn" class="hdr-btn ' + (needsAuth ? 'account-needed' : '') + '" title="Microsoft Account">' +
        ICONS.user +
        '    <span class="account-label">' + escapeHtml(acctText) + '</span>' +
        '  </button>' +
        '</div>';

      document.getElementById('hdr-kbd-btn').addEventListener('click', function () {
        ui.kbdModalOpen = true;
        renderKbdModal();
      });

      document.getElementById('hdr-power-btn').addEventListener('click', function (ev) {
        ev.stopPropagation();
        ui.powerMenuOpen = !ui.powerMenuOpen;
        renderHeader();
      });

      document.getElementById('hdr-acct-btn').addEventListener('click', function () {
        ui.powerMenuOpen = false;
        ui.signOutConfirm = false;
        ui.authModalOpen = true;
        renderAuthModal();
      });

      var pop = document.getElementById('power-popover');
      if (pop) {
        pop.addEventListener('click', function (ev) {
          ev.stopPropagation();
          var pBtn = ev.target.closest('[data-power-act]');
          if (pBtn) {
            var pcmd = pBtn.getAttribute('data-power-act');
            ui.powerMenuOpen = false;
            renderHeader();
            sendTracked('POWER', { command: pcmd });
            return;
          }
          var sBtn = ev.target.closest('[data-sys-act]');
          if (sBtn) {
            var sact = sBtn.getAttribute('data-sys-act');
            ui.powerMenuOpen = false;
            renderHeader();
            if (sact === 'reconnect') sendTracked('RECONNECT', {});
            else if (sact === 'discover') sendTracked('DISCOVER', {});
            else if (sact === 'demo-kbd' && transport.getMockServer()) {
              transport.getMockServer().toggleDemoKeyboard();
            }
          }
        });
      }
    }

    function renderNoticeBanner() {
      var slot = document.getElementById('notice-slot');
      var dev = ui.state.device || {};
      var msg = '';
      var isErr = false;
      var showDemoBtn = false;

      if (ui.transport.authExpired) {
        msg = ui.transport.message;
        isErr = true;
      } else if (ui.transport.mode === 'disconnected') {
        msg = ui.transport.message || 'Not connected to Control4 Director.';
        showDemoBtn = !config.isPreview;
      } else if (ui.transport.isError && ui.transport.message) {
        msg = ui.transport.message;
        isErr = true;
      } else if (dev.lastError) {
        msg = dev.lastError;
        isErr = true;
      }

      if (!msg) {
        slot.innerHTML = '';
        return;
      }

      slot.innerHTML =
        '<div class="notice-banner ' + (isErr ? 'is-error' : '') + '">' +
        '  <span>' + escapeHtml(msg) + '</span>' +
        '  <div class="notice-actions">' +
        (showDemoBtn ? '<button type="button" id="enter-demo-btn" class="btn-xs">Try Demo Mode</button>' : '') +
        (ui.transport.mode !== 'disconnected'
          ? '<button type="button" id="banner-reconn-btn" class="btn-xs">Reconnect</button>'
          : '') +
        '  </div>' +
        '</div>';

      var demoBtn = document.getElementById('enter-demo-btn');
      if (demoBtn) {
        demoBtn.addEventListener('click', function () {
          transport.enableMock();
        });
      }
      var reconnBtn = document.getElementById('banner-reconn-btn');
      if (reconnBtn) {
        reconnBtn.addEventListener('click', function () {
          sendTracked('RECONNECT', {});
        });
      }
    }

    function computeInterpolatedPosition(np) {
      var pos = Number(np.positionSec) || 0;
      var dur = Number(np.durationSec) || 0;
      if (dur <= 0) return { pos: 0, dur: 0, pct: 0 };
      if (np.playbackStatus === 'playing' && np.updatedAt) {
        var elapsed = Math.max(0, Math.floor(Date.now() / 1000) - Number(np.updatedAt));
        var rate = Number(np.rate) || 1;
        pos = Math.min(dur, pos + elapsed * rate);
      }
      var pct = Math.max(0, Math.min(100, (pos / dur) * 100));
      return { pos: pos, dur: dur, pct: pct };
    }

    function renderNowPlaying() {
      var slot = document.getElementById('np-slot');
      var np = ui.state.nowPlaying || {};
      var dev = ui.state.device || {};
      var title = np.title || np.appName || (dev.powerState === 'Asleep' ? 'Console Asleep' : 'Xbox Home');
      var subtitle =
        np.subtitle ||
        (np.appName && np.title && np.appName !== np.title
          ? np.appName
          : dev.powerState === 'Asleep'
            ? 'Tap Power to wake console'
            : 'Ready');
      var prog = computeInterpolatedPosition(np);
      var showProgress = prog.dur > 0;
      var badgeLabel = np.isGame
        ? 'Game'
        : np.playbackStatus === 'playing'
          ? 'Playing'
          : np.playbackStatus === 'paused'
            ? 'Paused'
            : '';

      slot.innerHTML =
        '<div class="now-playing-bar">' +
        '  <div class="np-art">' +
        (np.art
          ? '<img src="' + escapeHtml(np.art) + '" alt="" onerror="this.style.display=\'none\';this.nextElementSibling.style.display=\'flex\'" />' +
            '<div class="np-art-fallback" style="display:none">' + (np.isGame ? ICONS.gamepad : ICONS.disc) + '</div>'
          : '<div class="np-art-fallback">' + (np.isGame ? ICONS.gamepad : ICONS.disc) + '</div>') +
        '  </div>' +
        '  <div class="np-info">' +
        '    <div class="np-title-row">' +
        '      <span class="np-title">' + escapeHtml(title) + '</span>' +
        (badgeLabel
          ? '<span class="np-badge ' + (np.isGame ? '' : 'is-media') + '">' + escapeHtml(badgeLabel) + '</span>'
          : '') +
        '    </div>' +
        '    <div class="np-subtitle">' + escapeHtml(subtitle) + '</div>' +
        (showProgress
          ? '<div class="np-progress-row">' +
            '  <span id="np-pos-time" class="np-time">' + formatDuration(prog.pos) + '</span>' +
            '  <div id="np-progress-track" class="np-progress-track" role="slider" aria-label="Seek media" aria-valuemin="0" aria-valuemax="' + Math.round(prog.dur) + '" aria-valuenow="' + Math.round(prog.pos) + '">' +
            '    <div id="np-progress-fill" class="np-progress-fill" style="width:' + prog.pct.toFixed(2) + '%"></div>' +
            '  </div>' +
            '  <span class="np-time">' + formatDuration(prog.dur) + '</span>' +
            '</div>'
          : '') +
        '  </div>' +
        '  <div class="np-quick-controls">' +
        '    <button type="button" id="np-pp-btn" class="np-ctrl-btn" title="Play / Pause" aria-label="Play or Pause">' + ICONS.playPause + '</button>' +
        '    <button type="button" id="np-home-btn" class="np-ctrl-btn" title="Xbox Home" aria-label="Xbox Button">' + ICONS.home + '</button>' +
        '  </div>' +
        '</div>';

      document.getElementById('np-pp-btn').addEventListener('click', function () {
        transport.send('MEDIA', { command: 'Play/Pause' });
      });
      document.getElementById('np-home-btn').addEventListener('click', function () {
        transport.send('BUTTON', { button: 'Xbox' });
      });

      var track = document.getElementById('np-progress-track');
      if (track && prog.dur > 0) {
        track.addEventListener('click', function (ev) {
          var rect = track.getBoundingClientRect();
          if (rect.width <= 0) return;
          var ratio = Math.max(0, Math.min(1, (ev.clientX - rect.left) / rect.width));
          var targetSec = Math.round(ratio * prog.dur);
          transport.send('MEDIA', { command: 'Seek', seek_s: targetSec });
        });
      }
    }

    function renderTabBar() {
      var bar = document.getElementById('tab-bar');
      var onlineFriends =
        ui.state.people && ui.state.people.friends && Array.isArray(ui.state.people.friends.online)
          ? ui.state.people.friends.online.length
          : 0;

      bar.innerHTML =
        '<button type="button" class="tab-btn ' + (ui.activeTab === 'remote' ? 'is-active' : '') + '" data-tab="remote" role="tab" aria-selected="' + (ui.activeTab === 'remote') + '">' +
        ICONS.gamepad + '<span>Controls</span>' +
        '</button>' +
        '<button type="button" class="tab-btn ' + (ui.activeTab === 'games' ? 'is-active' : '') + '" data-tab="games" role="tab" aria-selected="' + (ui.activeTab === 'games') + '">' +
        ICONS.grid + '<span>Games &amp; Apps</span>' +
        '</button>' +
        '<button type="button" class="tab-btn ' + (ui.activeTab === 'people' ? 'is-active' : '') + '" data-tab="people" role="tab" aria-selected="' + (ui.activeTab === 'people') + '">' +
        ICONS.people + '<span>People</span>' +
        (onlineFriends > 0 ? '<span class="tab-count">' + onlineFriends + '</span>' : '') +
        '</button>';

      var btns = bar.querySelectorAll('[data-tab]');
      for (var i = 0; i < btns.length; i++) {
        btns[i].addEventListener('click', function () {
          switchTab(this.getAttribute('data-tab'));
        });
      }
    }

    function switchTab(tab) {
      if (!validTabs[tab]) return;
      if (ui.activeTab === tab) return;
      ui.activeTab = tab;
      transport.send('SELECT_TAB', { tab: tab });
      renderTabBar();
      syncVisiblePanels();
      if (tab === 'games') renderGamesTab();
      if (tab === 'people') renderPeopleTab();
      postPreviewStatus();
    }

    function syncVisiblePanels() {
      document.getElementById('panel-remote').hidden = ui.activeTab !== 'remote';
      document.getElementById('panel-games').hidden = ui.activeTab !== 'games';
      document.getElementById('panel-people').hidden = ui.activeTab !== 'people';
    }

    function renderKeyboardControls() {
      var kbd = ui.state.keyboard || {};
      var card = document.getElementById('inline-kbd-card');
      var badge = document.getElementById('inline-kbd-badge');
      var promptEl = document.getElementById('inline-kbd-prompt');
      if (!card) return;

      card.classList.toggle('is-active', !!kbd.active);
      badge.textContent = kbd.active ? 'ACTIVE ON XBOX' : '';
      badge.style.color = kbd.active ? '#86efac' : '';

      if (kbd.active && kbd.prompt) {
        promptEl.textContent = kbd.prompt;
        promptEl.hidden = false;
      } else if (kbd.active) {
        promptEl.textContent = 'Xbox is waiting for text input';
        promptEl.hidden = false;
      } else {
        promptEl.hidden = true;
      }
    }

    function renderVolumeDock() {
      var volState = resolveVolumeState(ui.state);
      var card = document.getElementById('volume-dock-card');
      var nameEl = document.getElementById('vol-room-name');
      var readoutEl = document.getElementById('vol-readout');
      var muteBtn = document.getElementById('vol-mute-btn');
      var downBtn = document.getElementById('vol-down-btn');
      var upBtn = document.getElementById('vol-up-btn');
      var slider = document.getElementById('vol-slider');
      var note = document.getElementById('vol-disabled-note');
      if (!nameEl) return;

      var active = volState.enabled;
      var vol = volState.level;

      if (card) {
        card.classList.toggle('is-disabled', !active);
      }

      nameEl.textContent = volState.roomName ? volState.roomName + ' Volume' : 'Room Volume';
      readoutEl.textContent = !active ? '--' : volState.muted ? 'Muted (' + vol + '%)' : vol + '%';

      muteBtn.disabled = !active;
      downBtn.disabled = !active;
      upBtn.disabled = !active;
      slider.disabled = !active;

      muteBtn.classList.toggle('is-muted', active && volState.muted);
      muteBtn.innerHTML = active && volState.muted ? ICONS.volMute : ICONS.volOn;

      if (document.activeElement !== slider) {
        slider.value = String(vol);
      }

      if (!active) {
        note.textContent = volState.disabledReason || 'No room selected';
        note.hidden = false;
      } else {
        note.textContent = '';
        note.hidden = true;
      }
    }

    /* --- Tab 2: Games & Apps --- */

    function renderGamesTab() {
      var panel = document.getElementById('panel-games');
      var lib = ui.state.library || { games: [], apps: [], loading: false };
      var storage = ui.state.storage || {};
      var auth = ui.state.auth || {};
      var games = Array.isArray(lib.games) ? lib.games : [];
      var apps = Array.isArray(lib.apps) ? lib.apps : [];

      var list =
        ui.libraryFilter === 'games'
          ? games
          : ui.libraryFilter === 'apps'
            ? apps
            : games.concat(apps);

      var q = ui.searchQuery.trim().toLowerCase();
      if (q) {
        list = list.filter(function (item) {
          return String(item.name || '').toLowerCase().indexOf(q) !== -1;
        });
      }

      // Preserve search input focus if already mounted
      var existingInput = document.getElementById('lib-search-input');
      var hadSearchFocus = existingInput && document.activeElement === existingInput;
      var selStart = hadSearchFocus ? existingInput.selectionStart : null;

      var hasStorage = Number(storage.totalGb) > 0;
      var usedPct = hasStorage
        ? Math.max(0, Math.min(100, 100 - (Number(storage.freePct) || 0)))
        : 0;

      var storageHtml = hasStorage
        ? '<div class="storage-card ' + (storage.low ? 'is-low' : '') + '">' +
          '  <div class="storage-header">' +
          '    <span class="storage-title">' +
          '      <span>Console Storage</span>' +
          (storage.low ? '<span class="low-badge">Low Storage</span>' : '') +
          '    </span>' +
          '    <span>' +
          escapeHtml(
            storage.text ||
              Number(storage.freeGb).toFixed(1) +
                ' GB free of ' +
                Number(storage.totalGb).toFixed(0) +
                ' GB (' +
                Math.round(Number(storage.freePct) || 0) +
                '%)'
          ) +
          '    </span>' +
          '  </div>' +
          '  <div class="storage-bar-track"><div class="storage-bar-fill" style="width:' + usedPct + '%"></div></div>' +
          '</div>'
        : '';

      var bodyHtml = '';
      if (auth.status !== 'ok' && games.length === 0 && apps.length === 0) {
        bodyHtml =
          '<div class="empty-state">' +
          '  <h3>Sign in to browse Games &amp; Apps</h3>' +
          '  <p>Connect your Microsoft Account to view installed titles, check console storage, and launch games or streaming apps with one tap.</p>' +
          '  <button type="button" id="lib-signin-btn" class="btn-primary">Sign In with Microsoft</button>' +
          '</div>';
      } else if (list.length === 0) {
        bodyHtml =
          '<div class="empty-state">' +
          '  <h3>' + (q ? 'No matches for "' + escapeHtml(ui.searchQuery) + '"' : 'No installed titles found') + '</h3>' +
          '  <p>' + (q ? 'Try clearing your search or switching the category filter.' : 'Tap Refresh to fetch your installed games and apps from Xbox Cloud.') + '</p>' +
          '</div>';
      } else {
        var tiles = [];
        for (var i = 0; i < list.length; i++) {
          var item = list[i];
          var isLaunching = ui.launchingId && ui.launchingId === item.id;
          var sizeTxt = Number(item.sizeGb) > 0 ? Number(item.sizeGb).toFixed(1) + ' GB' : '';
          tiles.push(
            '<button type="button" class="app-tile ' + (isLaunching ? 'is-launching' : '') + '" data-launch-id="' + escapeHtml(item.id) + '" data-launch-name="' + escapeHtml(item.name) + '">' +
            '  <div class="tile-art">' +
            (item.art
              ? '<img src="' + escapeHtml(item.art) + '" loading="lazy" alt="' + escapeHtml(item.name) + '" onerror="this.style.display=\'none\';this.nextElementSibling.style.display=\'flex\'" />' +
                '<div class="tile-fallback" style="display:none">' + (item.isGame ? ICONS.gamepad : ICONS.grid) + '</div>'
              : '<div class="tile-fallback">' + (item.isGame ? ICONS.gamepad : ICONS.grid) + '</div>') +
            '    <span class="tile-type-chip">' + (item.isGame ? 'Game' : 'App') + '</span>' +
            '  </div>' +
            '  <div class="tile-body">' +
            '    <span class="tile-name">' + escapeHtml(item.name) + '</span>' +
            '    <span class="tile-meta">' + (isLaunching ? 'Launching...' : escapeHtml(sizeTxt || 'Tap to launch')) + '</span>' +
            '  </div>' +
            '</button>'
          );
        }
        bodyHtml = '<div class="tile-grid">' + tiles.join('') + '</div>';
      }

      panel.innerHTML =
        '<div class="library-toolbar">' +
        '  <div class="filter-pills" role="group" aria-label="Filter library">' +
        '    <button type="button" class="filter-pill ' + (ui.libraryFilter === 'all' ? 'is-active' : '') + '" data-lib-filter="all">All (' + (games.length + apps.length) + ')</button>' +
        '    <button type="button" class="filter-pill ' + (ui.libraryFilter === 'games' ? 'is-active' : '') + '" data-lib-filter="games">Games (' + games.length + ')</button>' +
        '    <button type="button" class="filter-pill ' + (ui.libraryFilter === 'apps' ? 'is-active' : '') + '" data-lib-filter="apps">Apps (' + apps.length + ')</button>' +
        '  </div>' +
        '  <div class="search-wrap">' +
        '    <span class="search-icon">' + ICONS.search + '</span>' +
        '    <input id="lib-search-input" type="text" class="text-input" placeholder="Search games &amp; apps..." value="' + escapeHtml(ui.searchQuery) + '" />' +
        (ui.searchQuery ? '<button type="button" id="lib-search-clear" class="search-clear" aria-label="Clear search">&times;</button>' : '') +
        '  </div>' +
        '  <button type="button" id="lib-refresh-btn" class="btn-secondary">' +
        '    <span class="' + (lib.loading ? 'spin' : '') + '" style="display:inline-flex;width:15px;height:15px">' + ICONS.refresh + '</span>' +
        '    <span>Refresh</span>' +
        '  </button>' +
        '</div>' +
        storageHtml +
        bodyHtml;

      var filterBtns = panel.querySelectorAll('[data-lib-filter]');
      for (var f = 0; f < filterBtns.length; f++) {
        filterBtns[f].addEventListener('click', function () {
          ui.libraryFilter = this.getAttribute('data-lib-filter');
          renderGamesTab();
        });
      }

      var searchEl = document.getElementById('lib-search-input');
      searchEl.addEventListener('input', function () {
        ui.searchQuery = searchEl.value;
        renderGamesTab();
      });
      if (hadSearchFocus) {
        searchEl.focus();
        if (selStart !== null && searchEl.setSelectionRange) {
          searchEl.setSelectionRange(selStart, selStart);
        }
      }

      var clearBtn = document.getElementById('lib-search-clear');
      if (clearBtn) {
        clearBtn.addEventListener('click', function () {
          ui.searchQuery = '';
          renderGamesTab();
        });
      }

      document.getElementById('lib-refresh-btn').addEventListener('click', function () {
        sendTracked('REFRESH', { scope: 'library' });
      });

      var signInBtn = document.getElementById('lib-signin-btn');
      if (signInBtn) {
        signInBtn.addEventListener('click', function () {
          ui.authModalOpen = true;
          renderAuthModal();
        });
      }

      var launchBtns = panel.querySelectorAll('[data-launch-id]');
      for (var t = 0; t < launchBtns.length; t++) {
        launchBtns[t].addEventListener('click', function () {
          var id = this.getAttribute('data-launch-id');
          var name = this.getAttribute('data-launch-name');
          ui.launchingId = id;
          renderGamesTab();
          sendTracked('LAUNCH', { id: id, name: name }, { action: 'LAUNCH', id: id });
        });
      }
    }

    /* --- Tab 3: People --- */

    function deviceBadgeClass(dev) {
      var d = String(dev || '').toLowerCase();
      if (d.indexOf('xbox') !== -1) return 'is-xbox';
      if (d.indexOf('pc') !== -1 || d.indexOf('windows') !== -1) return 'is-pc';
      if (d.indexOf('mobile') !== -1 || d.indexOf('ios') !== -1 || d.indexOf('android') !== -1) return 'is-mobile';
      return '';
    }

    function initials(name) {
      var s = String(name || '?').trim();
      return s ? s.slice(0, 2).toUpperCase() : '?';
    }

    function renderPeopleTab() {
      var panel = document.getElementById('panel-people');
      var auth = ui.state.auth || {};
      var people = ui.state.people || {};
      var prof = people.profile || {};
      var ach = people.lastAchievement || null;
      var gamers = Array.isArray(people.gamers) ? people.gamers.filter(function (g) { return g && g.enabled; }) : [];
      var friends = people.friends || { online: [], offline: [], offlineMoreCount: 0 };
      var onlineList = Array.isArray(friends.online) ? friends.online : [];
      var offlineList = Array.isArray(friends.offline) ? friends.offline : [];

      if (auth.status !== 'ok' && !prof.gamertag) {
        panel.innerHTML =
          '<div class="empty-state">' +
          '  <h3>Sign in to view Xbox Profile &amp; Friends</h3>' +
          '  <p>See your gamerscore, latest unlocked achievement, monitored Gamer 1–4 slots, and live Xbox friends presence.</p>' +
          '  <button type="button" id="ppl-signin-btn" class="btn-primary">Sign In with Microsoft</button>' +
          '</div>';
        document.getElementById('ppl-signin-btn').addEventListener('click', function () {
          ui.authModalOpen = true;
          renderAuthModal();
        });
        return;
      }

      var achHtml = ach && ach.name
        ? '<div class="achievement-callout">' +
          '  <div class="ach-icon">' +
          (ach.iconUrl
            ? '<img src="' + escapeHtml(ach.iconUrl) + '" alt="" onerror="this.style.display=\'none\'" />'
            : ICONS.trophy) +
          '  </div>' +
          '  <div class="ach-text">' +
          '    <div class="ach-kicker">Last Achievement &middot; ' + escapeHtml(ach.gamerscore || 0) + 'G' + (ach.rarity ? ' (' + escapeHtml(ach.rarity) + ')' : '') + '</div>' +
          '    <div class="ach-name">' + escapeHtml(ach.name) + '</div>' +
          '    <div class="ach-sub">' + escapeHtml(ach.game || ach.description || '') + '</div>' +
          '  </div>' +
          '</div>'
        : '';

      var profileHtml =
        '<div class="profile-card">' +
        '  <div class="profile-main">' +
        '    <div class="avatar-lg">' +
        (prof.gamerpic
          ? '<img src="' + escapeHtml(prof.gamerpic) + '" alt="' + escapeHtml(prof.gamertag) + '" onerror="this.parentNode.textContent=\'' + escapeHtml(initials(prof.gamertag)) + '\'" />'
          : escapeHtml(initials(prof.gamertag))) +
        '    </div>' +
        '    <div>' +
        '      <div class="profile-gamertag">' + escapeHtml(prof.gamertag || 'Xbox Gamer') + '</div>' +
        '      <div class="gamerscore-row"><span class="gs-icon">G</span><span>' + escapeHtml(formatNumber(prof.gamerscore || 0)) + '</span></div>' +
        '    </div>' +
        '  </div>' +
        achHtml +
        '</div>';

      var gamersHtml = '';
      if (gamers.length > 0) {
        var gCards = [];
        for (var g = 0; g < gamers.length; g++) {
          var gm = gamers[g];
          gCards.push(
            '<div class="gamer-slot-card ' + (gm.gaming ? 'is-gaming' : '') + '">' +
            '  <div class="gamer-slot-top">' +
            '    <span class="slot-tag">Gamer ' + escapeHtml(gm.slot) + '</span>' +
            (gm.device
              ? '<span class="device-badge ' + deviceBadgeClass(gm.device) + '">' + escapeHtml(gm.device) + '</span>'
              : '<span class="device-badge">' + (gm.online ? 'Online' : 'Offline') + '</span>') +
            '  </div>' +
            '  <div class="friend-name">' + escapeHtml(gm.gamertag || 'Unassigned') + '</div>' +
            '  <div class="friend-status">' + escapeHtml(gm.statusText || gm.presenceText || (gm.playing ? 'Playing ' + gm.playing : gm.online ? 'Online' : 'Offline')) + '</div>' +
            '</div>'
          );
        }
        gamersHtml =
          '<div>' +
          '  <div class="section-label"><span>Monitored Gamers (1&ndash;4)</span></div>' +
          '  <div class="gamers-grid">' + gCards.join('') + '</div>' +
          '</div>';
      }

      // Build map of monitored slot badges by gamertag
      var slotByTag = {};
      for (var s = 0; s < gamers.length; s++) {
        if (gamers[s].gamertag) {
          slotByTag[String(gamers[s].gamertag).toLowerCase()] = gamers[s].slot;
        }
      }

      function renderFriendRow(fr, isOnline) {
        var stateLow = String(fr.state || '').toLowerCase();
        var dotClass = stateLow === 'away' ? 'is-away' : isOnline ? 'is-online' : '';
        var slotNum = slotByTag[String(fr.gamertag || '').toLowerCase()];
        return (
          '<div class="friend-row">' +
          '  <div class="avatar-wrap">' +
          '    <div class="avatar-sm">' +
          (fr.gamerpic
            ? '<img src="' + escapeHtml(fr.gamerpic) + '" loading="lazy" alt="" onerror="this.parentNode.textContent=\'' + escapeHtml(initials(fr.gamertag)) + '\'" />'
            : escapeHtml(initials(fr.gamertag))) +
          '    </div>' +
          '    <span class="presence-dot ' + dotClass + '"></span>' +
          '  </div>' +
          '  <div class="friend-info">' +
          '    <div class="friend-name-row">' +
          '      <span class="friend-name">' + escapeHtml(fr.gamertag || 'Friend') + '</span>' +
          (slotNum ? '<span class="slot-tag">G' + slotNum + '</span>' : '') +
          '    </div>' +
          '    <div class="friend-status">' + escapeHtml(formatFriendStatus(fr, isOnline)) + '</div>' +
          '  </div>' +
          (fr.device
            ? '<span class="device-badge ' + deviceBadgeClass(fr.device) + '">' + escapeHtml(fr.device) + '</span>'
            : '') +
          '</div>'
        );
      }

      var onlineHtml = onlineList.length > 0
        ? onlineList.map(function (fr) { return renderFriendRow(fr, true); }).join('')
        : '<div class="offline-more-pill">No friends currently online</div>';

      var offlineRows = offlineList.map(function (fr) { return renderFriendRow(fr, false); }).join('');
      var moreCount = Number(friends.offlineMoreCount) || 0;
      var morePill = moreCount > 0
        ? '<div class="offline-more-pill">+' + moreCount + ' more offline</div>'
        : '';

      panel.innerHTML =
        '<div class="people-layout">' +
        profileHtml +
        gamersHtml +
        '  <div>' +
        '    <div class="section-label">' +
        '      <span>Online Friends (' + onlineList.length + ')</span>' +
        '      <button type="button" id="ppl-refresh-btn" class="btn-xs">Refresh</button>' +
        '    </div>' +
        '    <div class="friends-list">' + onlineHtml + '</div>' +
        '  </div>' +
        (offlineList.length > 0 || moreCount > 0
          ? '<div>' +
            '  <div class="section-label"><span>Offline (' + (offlineList.length + moreCount) + ')</span></div>' +
            '  <div class="friends-list">' + offlineRows + morePill + '</div>' +
            '</div>'
          : '') +
        '</div>';

      document.getElementById('ppl-refresh-btn').addEventListener('click', function () {
        sendTracked('REFRESH', { scope: 'people' });
      });
    }

    /* --- Auth QR Modal --- */

    function renderAuthModal() {
      var slot = document.getElementById('auth-modal-slot');
      if (!ui.authModalOpen) {
        slot.innerHTML = '';
        return;
      }

      var auth = ui.state.auth || {};
      var dev = ui.state.device || {};
      var prof = (ui.state.people && ui.state.people.profile) || {};
      var body = '';

      if (auth.status === 'code' || auth.userCode) {
        var qrTarget =
          auth.qrUrl ||
          (auth.userCode
            ? 'https://www.microsoft.com/link?otc=' + encodeURIComponent(auth.userCode)
            : auth.verificationUri || 'https://microsoft.com/link');
        var qrSvg = '';
        if (root.XboxQR && typeof root.XboxQR.renderSvg === 'function') {
          try {
            qrSvg = root.XboxQR.renderSvg(qrTarget, { quietZone: 4 });
          } catch (e) {
            qrSvg = '<div style="color:#111;padding:16px">QR Error</div>';
          }
        }
        var remain = Math.max(0, (Number(auth.expiresAt) || 0) - Math.floor(Date.now() / 1000));
        body =
          '<div class="qr-stage">' +
          '  <p style="margin:0;color:var(--text-secondary);font-size:13px">Scan this QR code with your phone camera, or open the link below and enter the code:</p>' +
          '  <div class="qr-box">' + qrSvg + '</div>' +
          '  <div class="auth-url-text">' + escapeHtml(auth.verificationUri || 'https://microsoft.com/link') + '</div>' +
          '  <div class="code-display-row">' +
          '    <span id="auth-user-code" class="device-code-text">' + escapeHtml(auth.userCode || '') + '</span>' +
          '    <button type="button" id="auth-copy-btn" class="btn-secondary">Copy</button>' +
          '  </div>' +
          '  <div id="auth-countdown" class="auth-countdown">' +
          (auth.expiresAt ? 'Code expires in ' + formatDuration(remain) : 'Waiting for sign-in approval...') +
          '  </div>' +
          '  <div class="modal-footer" style="width:100%;justify-content:center">' +
          (ui.transport.mode === 'mock'
            ? '<button type="button" id="auth-demo-ok-btn" class="btn-primary">Demo: Complete Sign-In</button>'
            : '') +
          '    <button type="button" id="auth-cancel-btn" class="btn-secondary">Cancel Sign-In</button>' +
          '  </div>' +
          '</div>';
      } else if (auth.status === 'ok') {
        body =
          '<dl class="auth-meta-grid">' +
          '  <dt>Account</dt><dd>' + escapeHtml(prof.gamertag || auth.statusText || 'Signed In') + '</dd>' +
          '  <dt>Auth Mode</dt><dd>' + escapeHtml(auth.mode === 'entra' ? 'Custom Entra ID App' : 'Default Xbox Live') + '</dd>' +
          '  <dt>Console</dt><dd>' + escapeHtml(dev.model || dev.name || 'Xbox') + '</dd>' +
          '  <dt>IP Address</dt><dd>' + escapeHtml(dev.ip || 'Auto') + '</dd>' +
          '  <dt>Live ID</dt><dd>' + escapeHtml(dev.liveId || '—') + '</dd>' +
          '  <dt>OS Version</dt><dd>' + escapeHtml(dev.osVersion || '—') + '</dd>' +
          '</dl>' +
          '<div class="modal-footer">' +
          '  <button type="button" id="auth-close-btn" class="btn-secondary">Close</button>' +
          (ui.signOutConfirm
            ? '<button type="button" id="auth-signout-confirm" class="btn-danger">Confirm Sign Out</button>'
            : '<button type="button" id="auth-signout-btn" class="btn-danger">Sign Out</button>') +
          '</div>';
      } else {
        body =
          '<p style="margin:0 0 12px;color:var(--text-secondary);font-size:13px">' +
          'Sign in with your Microsoft Account to enable cloud wake/sleep, Games &amp; Apps launching, storage alerts, achievements, and Xbox friends presence.' +
          '</p>' +
          (auth.reason
            ? '<div class="notice-banner is-error" style="border-radius:8px;margin-bottom:12px">' + escapeHtml(auth.reason) + '</div>'
            : '') +
          '<div class="modal-footer">' +
          '  <button type="button" id="auth-close-btn" class="btn-secondary">Close</button>' +
          '  <button type="button" id="auth-start-btn" class="btn-primary">Sign In with QR Code</button>' +
          '</div>';
      }

      slot.innerHTML =
        '<div class="modal-backdrop" id="auth-backdrop">' +
        '  <div class="modal-card" role="dialog" aria-modal="true" aria-labelledby="auth-modal-title">' +
        '    <div class="modal-header">' +
        '      <h2 id="auth-modal-title" class="modal-title">Microsoft Account</h2>' +
        '      <button type="button" id="auth-x-btn" class="modal-close" aria-label="Close">&times;</button>' +
        '    </div>' +
        body +
        '  </div>' +
        '</div>';

      function closeAuth() {
        ui.authModalOpen = false;
        ui.signOutConfirm = false;
        renderAuthModal();
      }

      document.getElementById('auth-x-btn').addEventListener('click', closeAuth);
      document.getElementById('auth-backdrop').addEventListener('click', function (ev) {
        if (ev.target.id === 'auth-backdrop') closeAuth();
      });

      var closeBtn = document.getElementById('auth-close-btn');
      if (closeBtn) closeBtn.addEventListener('click', closeAuth);

      var startBtn = document.getElementById('auth-start-btn');
      if (startBtn) {
        startBtn.addEventListener('click', function () {
          sendTracked('AUTH', { command: 'start' });
        });
      }

      var cancelBtn = document.getElementById('auth-cancel-btn');
      if (cancelBtn) {
        cancelBtn.addEventListener('click', function () {
          sendTracked('AUTH', { command: 'cancel' });
        });
      }

      var copyBtn = document.getElementById('auth-copy-btn');
      if (copyBtn) {
        copyBtn.addEventListener('click', function () {
          copyToClipboard(auth.userCode || '');
        });
      }

      var demoOk = document.getElementById('auth-demo-ok-btn');
      if (demoOk && transport.getMockServer()) {
        demoOk.addEventListener('click', function () {
          transport.getMockServer().completeDemoSignIn();
        });
      }

      var signOutBtn = document.getElementById('auth-signout-btn');
      if (signOutBtn) {
        signOutBtn.addEventListener('click', function () {
          ui.signOutConfirm = true;
          renderAuthModal();
        });
      }

      var signOutConfirm = document.getElementById('auth-signout-confirm');
      if (signOutConfirm) {
        signOutConfirm.addEventListener('click', function () {
          ui.signOutConfirm = false;
          sendTracked('AUTH', { command: 'signout' });
        });
      }
    }

    function copyToClipboard(text) {
      if (!text) return;
      if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
        navigator.clipboard.writeText(text).then(
          function () { showToast('Code copied: ' + text, 'ok'); },
          function () { fallbackCopy(text); }
        );
      } else {
        fallbackCopy(text);
      }
    }

    function fallbackCopy(text) {
      try {
        var ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        document.execCommand('copy');
        document.body.removeChild(ta);
        showToast('Code copied: ' + text, 'ok');
      } catch (e) {
        showToast('Select code to copy', '');
      }
    }

    /* --- Keyboard Modal --- */

    function renderKbdModal() {
      var slot = document.getElementById('kbd-modal-slot');
      if (!ui.kbdModalOpen) {
        slot.innerHTML = '';
        return;
      }

      var kbd = ui.state.keyboard || {};
      slot.innerHTML =
        '<div class="modal-backdrop" id="kbd-backdrop">' +
        '  <div class="modal-card" role="dialog" aria-modal="true" aria-labelledby="kbd-modal-title">' +
        '    <div class="modal-header">' +
        '      <h2 id="kbd-modal-title" class="modal-title">Xbox Keyboard</h2>' +
        '      <button type="button" id="kbd-x-btn" class="modal-close" aria-label="Close">&times;</button>' +
        '    </div>' +
        (kbd.active
          ? '<div class="kbd-prompt">' + escapeHtml(kbd.prompt || 'Xbox text input is active') + '</div>'
          : '<p style="margin:0 0 10px;font-size:12px;color:var(--text-secondary)">Open a text box on your Xbox, then type below to send text directly via SmartGlass.</p>') +
        '    <input id="modal-kbd-input" type="text" class="text-input" style="width:100%" placeholder="Enter text..." value="' + escapeHtml(ui.kbdDraft) + '" maxlength="' + (Number(kbd.maxLength) || 256) + '" />' +
        '    <div class="kbd-actions-row" style="margin-top:12px">' +
        '      <button type="button" id="modal-kbd-bksp" class="btn-secondary">Backspace</button>' +
        '      <button type="button" id="modal-kbd-send" class="btn-secondary">Send Text</button>' +
        '      <button type="button" id="modal-kbd-enter" class="btn-primary">Enter / Submit</button>' +
        '    </div>' +
        '    <div class="modal-footer">' +
        '      <button type="button" id="modal-kbd-cancel" class="btn-secondary">Cancel Xbox Input</button>' +
        '      <button type="button" id="modal-kbd-close" class="btn-secondary">Close</button>' +
        '    </div>' +
        '  </div>' +
        '</div>';

      function closeKbd() {
        ui.kbdModalOpen = false;
        renderKbdModal();
      }

      document.getElementById('kbd-x-btn').addEventListener('click', closeKbd);
      document.getElementById('modal-kbd-close').addEventListener('click', closeKbd);
      document.getElementById('kbd-backdrop').addEventListener('click', function (ev) {
        if (ev.target.id === 'kbd-backdrop') closeKbd();
      });

      var input = document.getElementById('modal-kbd-input');
      input.focus();
      input.addEventListener('input', function () {
        ui.kbdDraft = input.value;
        var inline = document.getElementById('inline-kbd-input');
        if (inline) inline.value = ui.kbdDraft;
      });
      input.addEventListener('keydown', function (ev) {
        if (ev.key === 'Enter') {
          ev.preventDefault();
          submitKeyboardText(true);
          closeKbd();
        }
      });

      document.getElementById('modal-kbd-enter').addEventListener('click', function () {
        submitKeyboardText(true);
        closeKbd();
      });
      document.getElementById('modal-kbd-send').addEventListener('click', function () {
        submitKeyboardText(false);
      });
      document.getElementById('modal-kbd-bksp').addEventListener('click', function () {
        handleKeyboardBackspace();
      });
      document.getElementById('modal-kbd-cancel').addEventListener('click', function () {
        ui.kbdDraft = '';
        var inline = document.getElementById('inline-kbd-input');
        if (inline) inline.value = '';
        sendTracked('TEXT_CANCEL', {});
        closeKbd();
      });
    }

    function renderToasts() {
      var stack = document.getElementById('toast-stack');
      stack.innerHTML = ui.toasts
        .map(function (t) {
          var cls = t.kind === 'ok' ? 'is-ok' : t.kind === 'err' ? 'is-err' : '';
          return '<div class="toast-item ' + cls + '">' + escapeHtml(t.text) + '</div>';
        })
        .join('');
    }

    function renderAll() {
      renderHeader();
      renderNoticeBanner();
      renderNowPlaying();
      renderTabBar();
      syncVisiblePanels();
      renderKeyboardControls();
      renderVolumeDock();
      if (ui.activeTab === 'games') renderGamesTab();
      if (ui.activeTab === 'people') renderPeopleTab();
      if (ui.authModalOpen) renderAuthModal();
      if (ui.kbdModalOpen) renderKbdModal();
    }

    /* --- Global Click Dismiss, Parent Tab Bridge, Timers & Lifecycle --- */

    document.addEventListener('click', function () {
      if (ui.powerMenuOpen) {
        ui.powerMenuOpen = false;
        renderHeader();
      }
    });

    window.addEventListener('message', function (ev) {
      if (ev.origin !== window.location.origin) return;
      if (ev.data && ev.data.type === 'XBOX_PREVIEW_TAB' && validTabs[ev.data.tab]) {
        switchTab(ev.data.tab);
      }
    });

    // 1-second live media progress & auth countdown ticker
    var tickTimer = setInterval(function () {
      var np = ui.state.nowPlaying;
      if (np && np.playbackStatus === 'playing' && Number(np.durationSec) > 0) {
        var prog = computeInterpolatedPosition(np);
        var posEl = document.getElementById('np-pos-time');
        var fillEl = document.getElementById('np-progress-fill');
        if (posEl) posEl.textContent = formatDuration(prog.pos);
        if (fillEl) fillEl.style.width = prog.pct.toFixed(2) + '%';
      }

      if (ui.authModalOpen && ui.state.auth && ui.state.auth.expiresAt) {
        var cdEl = document.getElementById('auth-countdown');
        if (cdEl) {
          var rem = Math.max(0, Number(ui.state.auth.expiresAt) - Math.floor(Date.now() / 1000));
          cdEl.textContent = rem > 0 ? 'Code expires in ' + formatDuration(rem) : 'Code expired — start again';
        }
      }
    }, 1000);

    // 30-second UI session keepalive PING
    var pingTimer = setInterval(function () {
      if (document.visibilityState !== 'hidden') {
        transport.send('PING', {});
      }
    }, 30000);

    function handleUnload() {
      clearInterval(tickTimer);
      clearInterval(pingTimer);
      transport.send('CLOSE', {});
      transport.destroy();
    }
    window.addEventListener('pagehide', handleUnload);
    window.addEventListener('beforeunload', handleUnload);

    // Mount initial DOM and boot transport
    initControlsSkeleton();
    renderAll();
    transport.start();
    if (transport.getMode() !== 'mock') {
      transport.send('OPEN', { tab: ui.activeTab });
    }

    // Signal ES5 Boot Watchdog in index.html that app mounted cleanly
    if (typeof window.__XBOX_BOOT_OK__ === 'function') {
      window.__XBOX_BOOT_OK__();
    }
  }

  /* ========================================================================
   * 6. Exports & Auto-Boot
   * ======================================================================== */

  var exportsObj = {
    encodeBase64Json: encodeBase64Json,
    decodeBase64Json: decodeBase64Json,
    normalizeDataToUiEnvelope: normalizeDataToUiEnvelope,
    resolveApiOrigin: resolveApiOrigin,
    resolveVolumeState: resolveVolumeState,
    formatFriendStatus: formatFriendStatus,
    formatDuration: formatDuration,
    createEmptyState: createEmptyState,
    createMockState: createMockState,
    createMockServer: createMockServer,
    bootApp: bootApp
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = exportsObj;
  }
  if (root) {
    root.XboxApp = exportsObj;
  }

  if (typeof document !== 'undefined') {
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', bootApp);
    } else {
      bootApp();
    }
  }
})(typeof window !== 'undefined' ? window : typeof globalThis !== 'undefined' ? globalThis : this);
