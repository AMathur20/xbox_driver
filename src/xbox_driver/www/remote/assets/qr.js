/**
 * Clean-room ISO/IEC 18004 QR Code SVG Generator
 * Byte mode, Error Correction Level M, Versions 1-10.
 * Zero external dependencies — works completely offline in Control4 WebViews and Node.js.
 */
(function (root) {
  'use strict';

  // ISO/IEC 18004 Table 9 — Level M block parameters for Versions 1..10
  // [totalCodewords, dataCodewords, ecPerBlock, g1Blocks, g1Data, g2Blocks, g2Data]
  var VERSION_TABLE_M = [
    null,
    [26,  16,  10, 1, 16, 0, 0],   // V1  (21x21) max 14 bytes
    [44,  28,  16, 1, 28, 0, 0],   // V2  (25x25) max 26 bytes
    [70,  44,  26, 1, 44, 0, 0],   // V3  (29x29) max 42 bytes
    [100, 64,  18, 2, 32, 0, 0],   // V4  (33x33) max 62 bytes
    [134, 86,  24, 2, 43, 0, 0],   // V5  (37x37) max 84 bytes
    [172, 108, 16, 4, 27, 0, 0],   // V6  (41x41) max 106 bytes
    [196, 124, 18, 4, 31, 0, 0],   // V7  (45x45) max 122 bytes
    [242, 154, 22, 2, 38, 2, 39],  // V8  (49x49) max 152 bytes
    [292, 182, 22, 3, 36, 2, 37],  // V9  (53x53) max 180 bytes
    [346, 216, 26, 4, 43, 1, 44]   // V10 (57x57) max 213 bytes
  ];

  // ISO/IEC 18004 Annex E Table E.1 — Alignment pattern center coordinates
  var ALIGNMENT_CENTERS = [
    null,
    [],
    [6, 18],
    [6, 22],
    [6, 26],
    [6, 30],
    [6, 34],
    [6, 22, 38],
    [6, 24, 42],
    [6, 26, 46],
    [6, 28, 50]
  ];

  // EC Level M format indicator = 0b00 (0)
  var EC_FORMAT_BITS_M = 0;

  // GF(256) with primitive polynomial 0x11D
  var GF_EXP = new Uint8Array(512);
  var GF_LOG = new Uint8Array(256);
  (function initGaloisField() {
    var x = 1;
    for (var i = 0; i < 255; i++) {
      GF_EXP[i] = x;
      GF_LOG[x] = i;
      x <<= 1;
      if (x & 0x100) {
        x ^= 0x11d;
      }
    }
    for (var j = 255; j < 512; j++) {
      GF_EXP[j] = GF_EXP[j - 255];
    }
  })();

  function gfMul(a, b) {
    if (a === 0 || b === 0) return 0;
    return GF_EXP[GF_LOG[a] + GF_LOG[b]];
  }

  function rsGeneratorPoly(degree) {
    var poly = new Uint8Array(degree + 1);
    poly[0] = 1;
    var len = 1;
    for (var i = 0; i < degree; i++) {
      var factor = GF_EXP[i];
      for (var j = len; j >= 1; j--) {
        poly[j] = poly[j - 1] ^ gfMul(poly[j], factor);
      }
      poly[0] = gfMul(poly[0], factor);
      len++;
    }
    // Reverse so poly[0] is the x^(degree-1) coeff (excluding leading x^degree = 1)
    var coeffs = new Uint8Array(degree);
    for (var k = 0; k < degree; k++) {
      coeffs[k] = poly[degree - 1 - k];
    }
    return coeffs;
  }

  function rsComputeRemainder(data, ecLen) {
    var gen = rsGeneratorPoly(ecLen);
    var rem = new Uint8Array(ecLen);
    for (var i = 0; i < data.length; i++) {
      var factor = data[i] ^ rem[0];
      for (var j = 0; j < ecLen - 1; j++) {
        rem[j] = rem[j + 1] ^ gfMul(gen[j], factor);
      }
      rem[ecLen - 1] = gfMul(gen[ecLen - 1], factor);
    }
    return rem;
  }

  function utf8Bytes(str) {
    var s = String(str);
    var out = [];
    for (var i = 0; i < s.length; i++) {
      var code = s.charCodeAt(i);
      if (code >= 0xd800 && code <= 0xdbff && i + 1 < s.length) {
        var next = s.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          code = ((code - 0xd800) << 10) + (next - 0xdc00) + 0x10000;
          i++;
        }
      }
      if (code < 0x80) {
        out.push(code);
      } else if (code < 0x800) {
        out.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
      } else if (code < 0x10000) {
        out.push(
          0xe0 | (code >> 12),
          0x80 | ((code >> 6) & 0x3f),
          0x80 | (code & 0x3f)
        );
      } else {
        out.push(
          0xf0 | (code >> 18),
          0x80 | ((code >> 12) & 0x3f),
          0x80 | ((code >> 6) & 0x3f),
          0x80 | (code & 0x3f)
        );
      }
    }
    return out;
  }

  function chooseVersion(byteLen) {
    for (var v = 1; v <= 10; v++) {
      var dataCodewords = VERSION_TABLE_M[v][1];
      var countBits = v <= 9 ? 8 : 16;
      var capacityBytes = Math.floor((dataCodewords * 8 - 4 - countBits) / 8);
      if (byteLen <= capacityBytes) {
        return v;
      }
    }
    throw new Error('QR payload too long for Versions 1-10 Level M (' + byteLen + ' bytes, max 213)');
  }

  function buildDataCodewords(bytes, version) {
    var dataCap = VERSION_TABLE_M[version][1];
    var totalBits = dataCap * 8;
    var countBits = version <= 9 ? 8 : 16;
    var bits = [];

    function pushBits(val, count) {
      for (var i = count - 1; i >= 0; i--) {
        bits.push((val >>> i) & 1);
      }
    }

    // Mode indicator: Byte mode = 0100
    pushBits(0x4, 4);
    // Character count indicator
    pushBits(bytes.length, countBits);
    // Payload bytes
    for (var i = 0; i < bytes.length; i++) {
      pushBits(bytes[i], 8);
    }
    // Terminator (up to 4 zero bits)
    var term = Math.min(4, totalBits - bits.length);
    pushBits(0, term);
    // Pad to byte boundary
    while (bits.length % 8 !== 0) {
      bits.push(0);
    }
    // Pack into bytes
    var codewords = new Uint8Array(dataCap);
    var byteIdx = 0;
    for (var b = 0; b < bits.length; b += 8) {
      var val = 0;
      for (var k = 0; k < 8; k++) {
        val = (val << 1) | bits[b + k];
      }
      codewords[byteIdx++] = val;
    }
    // Pad bytes 0xEC, 0x11 alternating
    var padToggle = 0;
    while (byteIdx < dataCap) {
      codewords[byteIdx++] = padToggle === 0 ? 0xec : 0x11;
      padToggle ^= 1;
    }
    return codewords;
  }

  function interleaveBlocks(dataCodewords, version) {
    var spec = VERSION_TABLE_M[version];
    var totalCodewords = spec[0];
    var ecPerBlock = spec[2];
    var g1Blocks = spec[3];
    var g1Data = spec[4];
    var g2Blocks = spec[5];
    var g2Data = spec[6];

    var dataBlocks = [];
    var ecBlocks = [];
    var offset = 0;
    var maxDataLen = Math.max(g1Data, g2Data);

    for (var i = 0; i < g1Blocks; i++) {
      var blk1 = dataCodewords.subarray(offset, offset + g1Data);
      dataBlocks.push(blk1);
      ecBlocks.push(rsComputeRemainder(blk1, ecPerBlock));
      offset += g1Data;
    }
    for (var j = 0; j < g2Blocks; j++) {
      var blk2 = dataCodewords.subarray(offset, offset + g2Data);
      dataBlocks.push(blk2);
      ecBlocks.push(rsComputeRemainder(blk2, ecPerBlock));
      offset += g2Data;
    }

    var out = new Uint8Array(totalCodewords);
    var pos = 0;
    var numBlocks = dataBlocks.length;

    for (var d = 0; d < maxDataLen; d++) {
      for (var b = 0; b < numBlocks; b++) {
        if (d < dataBlocks[b].length) {
          out[pos++] = dataBlocks[b][d];
        }
      }
    }
    for (var e = 0; e < ecPerBlock; e++) {
      for (var eb = 0; eb < numBlocks; eb++) {
        out[pos++] = ecBlocks[eb][e];
      }
    }
    return out;
  }

  function computeFormatBits(mask) {
    var data = (EC_FORMAT_BITS_M << 3) | (mask & 7);
    var rem = data;
    for (var i = 0; i < 10; i++) {
      rem = (rem << 1) ^ ((rem >>> 9) * 0x537);
    }
    return ((data << 10) | rem) ^ 0x5412;
  }

  function computeVersionBits(version) {
    var rem = version;
    for (var i = 0; i < 12; i++) {
      rem = (rem << 1) ^ ((rem >>> 11) * 0x1f25);
    }
    return (version << 12) | rem;
  }

  function buildMatrix(version, codewords) {
    var size = version * 4 + 17;
    var modules = new Uint8Array(size * size);
    var isFunc = new Uint8Array(size * size);

    function setFunc(r, c, dark) {
      var idx = r * size + c;
      modules[idx] = dark ? 1 : 0;
      isFunc[idx] = 1;
    }

    // 1. Finder patterns + 1-module white separators
    function drawFinder(top, left) {
      for (var dy = -1; dy <= 7; dy++) {
        for (var dx = -1; dx <= 7; dx++) {
          var r = top + dy;
          var c = left + dx;
          if (r < 0 || r >= size || c < 0 || c >= size) continue;
          var dist = Math.max(Math.abs(dy - 3), Math.abs(dx - 3));
          var dark = dist !== 2 && dist !== 4;
          setFunc(r, c, dark);
        }
      }
    }
    drawFinder(0, 0);
    drawFinder(0, size - 7);
    drawFinder(size - 7, 0);

    // 2. Timing patterns
    for (var t = 8; t < size - 8; t++) {
      var bit = t % 2 === 0;
      setFunc(6, t, bit);
      setFunc(t, 6, bit);
    }

    // 3. Alignment patterns
    var centers = ALIGNMENT_CENTERS[version];
    for (var ai = 0; ai < centers.length; ai++) {
      for (var aj = 0; aj < centers.length; aj++) {
        // Skip corners overlapping the 3 finder patterns
        if (
          (ai === 0 && aj === 0) ||
          (ai === 0 && aj === centers.length - 1) ||
          (ai === centers.length - 1 && aj === 0)
        ) {
          continue;
        }
        var cr = centers[ai];
        var cc = centers[aj];
        for (var dy = -2; dy <= 2; dy++) {
          for (var dx = -2; dx <= 2; dx++) {
            var adist = Math.max(Math.abs(dy), Math.abs(dx));
            setFunc(cr + dy, cc + dx, adist !== 1);
          }
        }
      }
    }

    // 4. Reserve format information modules + dark module
    function drawFormat(mask) {
      var bits = computeFormatBits(mask);
      for (var i = 0; i <= 5; i++) {
        setFunc(i, 8, ((bits >>> i) & 1) !== 0);
      }
      setFunc(7, 8, ((bits >>> 6) & 1) !== 0);
      setFunc(8, 8, ((bits >>> 7) & 1) !== 0);
      setFunc(8, 7, ((bits >>> 8) & 1) !== 0);
      for (var j = 9; j < 15; j++) {
        setFunc(8, 14 - j, ((bits >>> j) & 1) !== 0);
      }
      for (var k = 0; k < 8; k++) {
        setFunc(8, size - 1 - k, ((bits >>> k) & 1) !== 0);
      }
      for (var m = 8; m < 15; m++) {
        setFunc(size - 15 + m, 8, ((bits >>> m) & 1) !== 0);
      }
      // Fixed dark module at (4*version + 9, 8) === (size - 8, 8)
      setFunc(size - 8, 8, true);
    }
    drawFormat(0);

    // 5. Version information (versions 7..10)
    if (version >= 7) {
      var vbits = computeVersionBits(version);
      for (var vi = 0; vi < 18; vi++) {
        var vdark = ((vbits >>> vi) & 1) !== 0;
        var a = size - 11 + (vi % 3);
        var b = Math.floor(vi / 3);
        setFunc(a, b, vdark);
        setFunc(b, a, vdark);
      }
    }

    // 6. Place data + EC bits in zig-zag order
    var bitIndex = 0;
    var totalBits = codewords.length * 8;
    var upward = true;
    for (var right = size - 1; right >= 1; right -= 2) {
      if (right === 6) right = 5; // Skip vertical timing column
      for (var step = 0; step < size; step++) {
        var row = upward ? size - 1 - step : step;
        for (var colOff = 0; colOff < 2; colOff++) {
          var col = right - colOff;
          var idx = row * size + col;
          if (!isFunc[idx]) {
            var isDark = 0;
            if (bitIndex < totalBits) {
              isDark = (codewords[bitIndex >>> 3] >>> (7 - (bitIndex & 7))) & 1;
              bitIndex++;
            }
            modules[idx] = isDark;
          }
        }
      }
      upward = !upward;
    }

    // 7. Evaluate all 8 mask patterns and choose minimum penalty
    function maskMatches(pattern, r, c) {
      switch (pattern) {
        case 0: return (r + c) % 2 === 0;
        case 1: return r % 2 === 0;
        case 2: return c % 3 === 0;
        case 3: return (r + c) % 3 === 0;
        case 4: return (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0;
        case 5: return ((r * c) % 2) + ((r * c) % 3) === 0;
        case 6: return (((r * c) % 2) + ((r * c) % 3)) % 2 === 0;
        case 7: return (((r + c) % 2) + ((r * c) % 3)) % 2 === 0;
        default: return false;
      }
    }

    function applyMask(grid, pattern) {
      for (var r = 0; r < size; r++) {
        for (var c = 0; c < size; c++) {
          var idx = r * size + c;
          if (!isFunc[idx] && maskMatches(pattern, r, c)) {
            grid[idx] ^= 1;
          }
        }
      }
    }

    function evaluatePenalty(grid) {
      var penalty = 0;
      var r, c;

      // N1: 5+ consecutive same-color modules in row/col
      for (r = 0; r < size; r++) {
        var rowColor = grid[r * size];
        var rowRun = 1;
        for (c = 1; c < size; c++) {
          var v = grid[r * size + c];
          if (v === rowColor) {
            rowRun++;
          } else {
            if (rowRun >= 5) penalty += 3 + (rowRun - 5);
            rowColor = v;
            rowRun = 1;
          }
        }
        if (rowRun >= 5) penalty += 3 + (rowRun - 5);
      }

      for (c = 0; c < size; c++) {
        var colColor = grid[c];
        var colRun = 1;
        for (r = 1; r < size; r++) {
          var v2 = grid[r * size + c];
          if (v2 === colColor) {
            colRun++;
          } else {
            if (colRun >= 5) penalty += 3 + (colRun - 5);
            colColor = v2;
            colRun = 1;
          }
        }
        if (colRun >= 5) penalty += 3 + (colRun - 5);
      }

      // N2: 2x2 blocks of same color
      for (r = 0; r < size - 1; r++) {
        for (c = 0; c < size - 1; c++) {
          var p0 = grid[r * size + c];
          if (
            p0 === grid[r * size + c + 1] &&
            p0 === grid[(r + 1) * size + c] &&
            p0 === grid[(r + 1) * size + c + 1]
          ) {
            penalty += 3;
          }
        }
      }

      // N3: Finder-like 1:1:3:1:1 patterns with 4 light modules on either side
      function countFinderLike(getCell) {
        var count = 0;
        for (var i = 0; i <= size - 11; i++) {
          var a =
            getCell(i) === 1 &&
            getCell(i + 1) === 0 &&
            getCell(i + 2) === 1 &&
            getCell(i + 3) === 1 &&
            getCell(i + 4) === 1 &&
            getCell(i + 5) === 0 &&
            getCell(i + 6) === 1 &&
            getCell(i + 7) === 0 &&
            getCell(i + 8) === 0 &&
            getCell(i + 9) === 0 &&
            getCell(i + 10) === 0;
          var b =
            getCell(i) === 0 &&
            getCell(i + 1) === 0 &&
            getCell(i + 2) === 0 &&
            getCell(i + 3) === 0 &&
            getCell(i + 4) === 1 &&
            getCell(i + 5) === 0 &&
            getCell(i + 6) === 1 &&
            getCell(i + 7) === 1 &&
            getCell(i + 8) === 1 &&
            getCell(i + 9) === 0 &&
            getCell(i + 10) === 1;
          if (a || b) count += 40;
        }
        return count;
      }

      for (r = 0; r < size; r++) {
        var rowBase = r * size;
        penalty += countFinderLike(function (idx) {
          return grid[rowBase + idx];
        });
      }
      for (c = 0; c < size; c++) {
        penalty += countFinderLike(function (idx) {
          return grid[idx * size + c];
        });
      }

      // N4: Dark/light ratio balance
      var darkCount = 0;
      for (var i = 0; i < grid.length; i++) {
        if (grid[i]) darkCount++;
      }
      var pct = (darkCount * 100) / grid.length;
      var k = Math.floor(Math.abs(pct - 50) / 5);
      penalty += k * 10;

      return penalty;
    }

    var bestMask = 0;
    var bestPenalty = Infinity;
    var bestGrid = null;

    for (var mask = 0; mask < 8; mask++) {
      drawFormat(mask);
      var trial = new Uint8Array(modules);
      applyMask(trial, mask);
      var score = evaluatePenalty(trial);
      if (score < bestPenalty) {
        bestPenalty = score;
        bestMask = mask;
        bestGrid = trial;
      }
    }

    return {
      version: version,
      size: size,
      mask: bestMask,
      ecLevel: 'M',
      modules: bestGrid
    };
  }

  function encode(text) {
    var bytes = utf8Bytes(text);
    var version = chooseVersion(bytes.length);
    var dataCodewords = buildDataCodewords(bytes, version);
    var fullCodewords = interleaveBlocks(dataCodewords, version);
    return buildMatrix(version, fullCodewords);
  }

  function renderSvg(text, options) {
    var opts = options || {};
    var quiet = typeof opts.quietZone === 'number' ? opts.quietZone : 4;
    var fg = opts.fg || '#0b0e13';
    var bg = opts.bg || '#ffffff';
    var label = opts.label || 'Sign-in QR Code';

    var qr = encode(text);
    var size = qr.size;
    var total = size + quiet * 2;
    var parts = [];

    // Run-length merge horizontal dark segments per row for compact crisp SVG path
    for (var r = 0; r < size; r++) {
      var c = 0;
      while (c < size) {
        if (qr.modules[r * size + c]) {
          var start = c;
          while (c < size && qr.modules[r * size + c]) {
            c++;
          }
          var len = c - start;
          parts.push('M' + (start + quiet) + ',' + (r + quiet) + 'h' + len + 'v1h-' + len + 'z');
        } else {
          c++;
        }
      }
    }

    var safeLabel = String(label)
      .replace(/&/g, '&amp;')
      .replace(/"/g, '&quot;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;');

    return (
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ' +
      total +
      ' ' +
      total +
      '" shape-rendering="crispEdges" role="img" aria-label="' +
      safeLabel +
      '">' +
      '<rect width="' +
      total +
      '" height="' +
      total +
      '" fill="' +
      bg +
      '"/>' +
      '<path fill="' +
      fg +
      '" d="' +
      parts.join('') +
      '"/>' +
      '</svg>'
    );
  }

  var api = {
    encode: encode,
    renderSvg: renderSvg,
    _computeFormatBits: computeFormatBits,
    _computeVersionBits: computeVersionBits
  };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  }
  if (root) {
    root.XboxQR = api;
  }
})(typeof window !== 'undefined' ? window : typeof globalThis !== 'undefined' ? globalThis : this);
