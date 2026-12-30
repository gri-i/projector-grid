import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'christie_twist_document.dart';

/// Compiled binary `C4TW` warp map for Christie TruLife 1st-generation
/// projectors (`geometry` module v4/v5: Boxer 2K30, Boxer 4K30, D4K40-RGB).
///
/// Format decoded from live Christie Twist 2.15 ↔ Boxer 2K30 & D4K40-RGB:
/// - 64-byte header (`'C4TW'`, width, height, block1 offset, block2 offset)
/// - UTF-16LE embedded `<RBFWarp>...</RBFWarp>` XML metadata
/// - Block 1 (Horizontal pass): per-row `(whole, scale, num, ((w-1)<<4)|3)`
///   followed by `w/8` MSB-first 2-bit differential `scale` words
/// - Block 2 (Vertical pass, Catmull-Smith 2-pass): `w * 6`-byte column
///   initializer table `(whole, scale, num)` followed by `h` compressed rows
///   using opcodes `1` (literal scales), `2` (RLE constant scale), and `3`
///   (horizontal 2-bit differential scale)
/// - 62-byte trailer with block lengths, vertical buffer margin, CRC-16, and
///   closing `'C4TW'` magic.
class ChristieWarpMap {
  const ChristieWarpMap._(this.bytes);

  static const maxBytes = 16 * 1024 * 1024;
  static const int _magic = 0x43345457;
  final Uint8List bytes;
  static const liveName = 'Projector Grid Live';
  static const maxLiveCornerX = 1.0;

  /// Builds the tested D4K40 geometry: the top-left knot moves along X.
  static ChristieWarpMap buildLiveCorner(double cornerX) {
    if (!cornerX.isFinite || cornerX < 0 || cornerX > maxLiveCornerX) {
      throw const FormatException(
        'Live Warp supports a 0–1 px top-left X adjustment.',
      );
    }
    final grid = ChristieTwistGrid.identity(
      columns: 3,
      rows: 3,
      width: 4096,
      height: 2160,
    ).setPoint(0, Offset(cornerX, 0));
    return fromGrid(grid);
  }

  /// Whether [width] × [height] fits within compiled 2D `C4TW` bounds.
  static bool supportsResolution(int width, int height) =>
      width >= 640 &&
      width <= 4096 &&
      width % 8 == 0 &&
      height >= 480 &&
      height <= 2400;

  /// Compiles any unfolded 2D [ChristieTwistGrid] into a hardware-valid binary
  /// `C4TW` file accepted natively by both TruLife 1st-gen (`Boxer`, `D4K40`)
  /// and TruLife+ (`M 4K25`, `M 4K+25`, `Griffyn`) projectors.
  static ChristieWarpMap fromGrid(ChristieTwistGrid grid) {
    final width = grid.width.round();
    final height = grid.height.round();
    if (!supportsResolution(width, height)) {
      throw FormatException(
        'Unsupported C4TW panel dimensions: ${width}x$height.',
      );
    }
    if (grid.hasFoldedCells) {
      throw const FormatException(
        'Cannot compile a C4TW map with folded grid cells.',
      );
    }

    final xml = _buildRbfXml(grid, width, height);
    final units = xml.codeUnits;
    final first = 64 + ((units.length + 1) & ~1) * 2;
    final stride = 12 + width ~/ 4;
    final second = first + 12 + height * stride;
    final firstLength = second - first - 2;

    // Fit smooth 2D warp evaluator: exact cubic RBF up to 13×13 (169 pts),
    // O(1) Catmull-Rom bicubic patches for dense grids up to 33×33 (1089 pts).
    final rbf = _WarpSurface2D.fit(grid);

    // Check whether any control point moves vertically (allows fast 8B/row V-pass).
    var hasVerticalWarp = false;
    var maxVertShift = 0.0;
    for (var i = 0; i < grid.count; i++) {
      final dy = grid.deltaAt(i).dy.abs();
      if (dy > 1e-4) hasVerticalWarp = true;
      if (dy > maxVertShift) maxVertShift = dy;
    }

    // Build Block 1 (Horizontal pass) AND cache row fx arrays for Pass 2 if needed.
    final block1 = Uint8List(second - first);
    final b1 = ByteData.sublistView(block1);
    b1.setUint16(0, 14, Endian.little);
    b1.setUint32(4, firstLength, Endian.little);
    b1.setUint32(8, 5, Endian.little);

    final float = Float32List(1);
    double f32(double value) => (float..[0] = value)[0];
    final hTag = ((width - 1) << 4) | 3;

    // Pre-allocate buffers for Catmull-Smith V-pass if vertical warp is active.
    final vColInit = Uint8List(width * 6);
    final vColInitBd = ByteData.sublistView(vColInit);
    final vRowWords = <int>[];

    // Rolling row buffers for V-pass: y_prev (row y-1), y_curr (row y).
    Float64List? yPrev;
    Float64List? yCurr;
    Int32List? vWhole;
    Int32List? vScale;
    Int32List? vNum;
    final fxRow = Float64List(width + 1);

    Float64List computeYcsRow(int y, Float64List fxValues) {
      final out = Float64List(width);
      final x0 = fxValues[0];
      final xw = fxValues[width];
      var u = 0;
      for (var xm = 0; xm < width; xm++) {
        double uVal;
        if (xm <= x0) {
          uVal = 0.0;
        } else if (xm >= xw) {
          uVal = width.toDouble();
        } else {
          while (u + 1 < width && fxValues[u + 1] < xm) {
            u++;
          }
          final denom = fxValues[u + 1] - fxValues[u];
          final t = denom > 1e-9
              ? ((xm - fxValues[u]) / denom).clamp(0.0, 1.0)
              : 0.0;
          uVal = u + t;
        }
        final yOut = rbf.evalY(uVal, y.toDouble());
        out[xm] = yOut;
        final delta = (yOut - y).abs();
        if (delta > maxVertShift) maxVertShift = delta;
      }
      return out;
    }

    for (var y = 0; y < height; y++) {
      // Evaluate horizontal RBF along row y once (shared by Pass 1 & Pass 2).
      final yf = y.toDouble();
      for (var x = 0; x <= width; x++) {
        fxRow[x] = rbf.evalX(x.toDouble(), yf);
      }

      // Encode Block 1 row y.
      final start = 12 + y * stride;
      final origin = fxRow[0];
      final dx0 = fxRow[1] - origin;
      var scale = (dx0 > 0 ? (256.0 / dx0).round() : 4095).clamp(128, 4095);
      final coordinate = (origin * scale - 0.5).ceil();
      var numerator = coordinate % scale;
      var whole = (coordinate - numerator) ~/ scale;
      b1.setInt16(start, whole, Endian.little);
      b1.setUint16(start + 2, scale, Endian.little);
      b1.setUint16(start + 4, numerator, Endian.little);
      b1.setUint16(start + 6, hTag, Endian.little);
      var direction = 0;
      var word = 0;
      for (var x = 1; x <= width; x++) {
        final target = fxRow[x];
        final realized = f32(whole + f32(numerator / scale));
        final distance = f32(f32(target) - realized);
        final desired = distance > 0
            ? f32(256.0 / distance).clamp(128.0, 4095.0)
            : 4095.0;
        numerator += 256;
        whole += numerator ~/ scale;
        numerator %= scale;
        final difference = f32((desired - scale).toDouble());
        var change = math.max(
          numerator - scale,
          f32(difference + (difference >= 0 ? 0.5 : -0.5)).truncate(),
        );
        change = change.clamp(
          direction == -1 ? -2 : -1,
          direction == 1 ? 2 : 1,
        );
        if (change.abs() == 1) direction = change;
        scale = (scale + change).clamp(128, 4095);
        word =
            (word << 2) |
            (change == 0 ? 0 : (change == 1 ? 1 : (change == -1 ? 2 : 3)));
        if (x % 8 == 0) {
          b1.setUint16(start + 8 + (x ~/ 8 - 1) * 2, word, Endian.little);
          word = 0;
        }
      }
      b1.setUint32(start + stride - 4, y == height - 1 ? 15 : 5, Endian.little);

      // Feed Catmull-Smith V-pass incrementally as rows are evaluated.
      if (hasVerticalWarp) {
        final yRow = computeYcsRow(y, fxRow);
        if (y == 0) {
          yPrev = yRow;
        } else if (y == 1) {
          yCurr = yRow;
          vWhole = Int32List(width);
          vScale = Int32List(width);
          vNum = Int32List(width);
          for (var x = 0; x < width; x++) {
            final dy = yCurr[x] - yPrev![x];
            final s = (dy > 0 ? (256.0 / dy).round() : 4095).clamp(128, 4095);
            final coord = (yPrev[x] * s - 0.5).ceil();
            final n = coord % s;
            final wInt = (coord - n) ~/ s;
            vWhole[x] = wInt;
            vScale[x] = s;
            vNum[x] = n;
            vColInitBd.setInt16(x * 6, wInt, Endian.little);
            vColInitBd.setUint16(x * 6 + 2, s, Endian.little);
            vColInitBd.setUint16(x * 6 + 4, n, Endian.little);
          }
        } else {
          // Encode V-row (y - 1), targeting yNext = yRow!
          _stepAndEncodeVRow(width, yRow, vWhole!, vScale!, vNum!, vRowWords);
          yPrev = yCurr;
          yCurr = yRow;
        }
      }
    }

    // Finish the final 2 rows of V-pass (y = height - 1 and y = height).
    if (hasVerticalWarp) {
      final yfH = height.toDouble();
      for (var x = 0; x <= width; x++) {
        fxRow[x] = rbf.evalX(x.toDouble(), yfH);
      }
      final yAtHeight = computeYcsRow(height, fxRow);
      // Row height - 1 targets yAtHeight.
      _stepAndEncodeVRow(width, yAtHeight, vWhole!, vScale!, vNum!, vRowWords);
      // Row height extrapolates one more step.
      final yExtra = Float64List(width);
      for (var x = 0; x < width; x++) {
        yExtra[x] = yAtHeight[x] + (yAtHeight[x] - yCurr![x]);
      }
      _stepAndEncodeVRow(width, yExtra, vWhole, vScale, vNum, vRowWords);
    } else {
      // Identity vertical pass (8 bytes / row): matches Twist byte-for-byte.
      for (var x = 0; x < width; x++) {
        vColInitBd.setUint16(x * 6 + 2, 256, Endian.little);
      }
      final rleHdr = ((width - 1) << 4) | 2; // 0x7ff2 (2048) or 0xfff2 (4096)
      for (var y = 0; y < height; y++) {
        vRowWords
          ..add(rleHdr)
          ..add(256)
          ..add(17) // (1 << 4) | 1
          ..add(256);
      }
    }

    // Assemble complete binary file.
    final vRowsBytes = vRowWords.length * 2;
    final secondLength = 10 + width * 6 + vRowsBytes + 4;
    final verticalEnd = second + secondLength + 2;
    final footer = verticalEnd + 46;
    final bytes = Uint8List(footer + 16);
    final data = ByteData.sublistView(bytes);
    void u16(int at, int value) => data.setUint16(at, value, Endian.little);
    void u32(int at, int value) => data.setUint32(at, value, Endian.little);

    // Header
    data.setUint32(0, _magic);
    u32(8, width);
    u32(12, height);
    u32(16, first);
    u32(20, second);
    for (var i = 0; i < units.length; i++) {
      u16(64 + i * 2, units[i]);
    }

    // Block 1
    bytes.setRange(first, second, block1);
    u16(first + 2, _checksum(bytes, first + 4, second - 2));

    // Block 2
    u16(second, 14);
    u32(second + 4, secondLength);
    u16(second + 8, 6);
    u16(second + 10, width);
    bytes.setRange(second + 12, second + 12 + vColInit.length, vColInit);
    var vOff = second + 12 + vColInit.length;
    for (var i = 0; i < vRowWords.length; i++) {
      u16(vOff + i * 2, vRowWords[i]);
    }
    u32(verticalEnd - 4, 15);
    u16(second + 2, _checksum(bytes, second + 4, verticalEnd - 2));

    // Trailer & file CRC
    final verticalMargin = hasVerticalWarp
        ? 4 + (maxVertShift / 8.0).ceil()
        : 4;
    u32(verticalEnd + 4, verticalMargin);
    u32(footer, firstLength);
    u32(footer + 4, secondLength);
    u16(footer + 10, _checksum(bytes, 0, footer + 10));
    data.setUint32(footer + 12, _magic);
    return ChristieWarpMap._(bytes.asUnmodifiableView());
  }

  static void _stepAndEncodeVRow(
    int width,
    Float64List yNext,
    Int32List vWhole,
    Int32List vScale,
    Int32List vNum,
    List<int> outWords,
  ) {
    final nextScales = Int32List(width);
    for (var x = 0; x < width; x++) {
      var n = vNum[x] + 256;
      final s = vScale[x];
      final wInt = vWhole[x] + n ~/ s;
      n %= s;
      vWhole[x] = wInt;
      vNum[x] = n;
      final dist = yNext[x] - wInt;
      var desired = (dist > 0 ? ((n + 256.0) / dist).round() : 4095).clamp(
        128,
        4095,
      );
      if (desired < n) desired = n.clamp(128, 4095);
      vScale[x] = desired;
      nextScales[x] = desired;
    }
    _encodeVRowScales(nextScales, outWords);
  }

  /// Encodes one row of [scales] across `x = 0..width-1` using Christie's 3
  /// vertical stream opcodes: `1` (literal), `2` (RLE constant), `3` (2-bit diff).
  static void _encodeVRowScales(Int32List scales, List<int> outWords) {
    final w = scales.length;
    var i = 0;
    int? runSc;
    var runDir = 0;

    while (i < w) {
      final val = scales[i];
      var j = i + 1;
      while (j < w && scales[j] == val && (j - i) < 4095) {
        j++;
      }
      final rleLen = j - i;
      if (rleLen >= 3 && (runSc == null || rleLen >= 10)) {
        outWords
          ..add((rleLen << 4) | 2)
          ..add(val);
        runSc = val;
        runDir = 0;
        i = j;
        continue;
      }

      if (runSc != null) {
        final codes = <int>[];
        var simSc = runSc;
        var simDir = runDir;
        var k = i;
        while (k < w && codes.length < 4095) {
          if (k + 12 <= w &&
              scales[k] == scales[k + 1] &&
              scales[k] == scales[k + 11]) {
            var allSame = true;
            for (var t = k + 2; t < k + 11; t++) {
              if (scales[t] != scales[k]) {
                allSame = false;
                break;
              }
            }
            if (allSame) break;
          }
          final diff = scales[k] - simSc;
          if (diff == 0) {
            codes.add(0);
          } else if (diff == 1) {
            codes.add(1);
            simDir = 1;
          } else if (diff == -1) {
            codes.add(2);
            simDir = -1;
          } else if ((diff == 2 && simDir == 1) ||
              (diff == -2 && simDir == -1)) {
            codes.add(3);
          } else {
            break;
          }
          simSc = scales[k];
          k++;
        }
        if (codes.length >= 4) {
          outWords.add((codes.length << 4) | 3);
          var word = 0;
          for (var idx = 0; idx < codes.length; idx++) {
            word = (word << 2) | codes[idx];
            if (idx % 8 == 7) {
              outWords.add(word);
              word = 0;
            }
          }
          final rem = codes.length % 8;
          if (rem != 0) {
            outWords.add(word << (2 * (8 - rem)));
          }
          runSc = simSc;
          runDir = simDir;
          i = k;
          continue;
        }
      }

      if (rleLen >= 3) {
        outWords
          ..add((rleLen << 4) | 2)
          ..add(val);
        runSc = val;
        runDir = 0;
        i = j;
        continue;
      }

      final lits = <int>[];
      while (i < w && lits.length < 4095) {
        if (lits.isNotEmpty &&
            i + 2 < w &&
            scales[i] == scales[i + 1] &&
            scales[i] == scales[i + 2]) {
          break;
        }
        if (runSc != null && lits.isNotEmpty) {
          var simSc = runSc;
          var simDir = runDir;
          var ok = 0;
          final lim = math.min(w, i + 4);
          for (var t = i; t < lim; t++) {
            final d = scales[t] - simSc;
            if (d == 0) {
              ok++;
            } else if (d == 1) {
              ok++;
              simDir = 1;
            } else if (d == -1) {
              ok++;
              simDir = -1;
            } else if ((d == 2 && simDir == 1) || (d == -2 && simDir == -1)) {
              ok++;
            } else {
              break;
            }
            simSc = scales[t];
          }
          if (ok >= 4) break;
        }
        final v = scales[i];
        if (runSc != null) {
          if (v > runSc) {
            runDir = 1;
          } else if (v < runSc) {
            runDir = -1;
          }
        }
        runSc = v;
        lits.add(v);
        i++;
      }
      outWords.add((lits.length << 4) | 1);
      outWords.addAll(lits);
    }
  }

  static String _buildRbfXml(ChristieTwistGrid grid, int width, int height) {
    final xml = StringBuffer(
      '<RBFWarp>\n\t<Tiling enabled="false" applyWarpShift="false">\n'
      '\t\t<InputWindowSize width="$width" height="$height"/>\n'
      '\t\t<InputWindowPosition x="0" y="0"/>\n'
      '\t\t<BlendPercent horizontal="25" vertical="25"/>\n'
      '\t\t<InputResolution width="$width" height="$height"/>\n\t</Tiling>\n'
      "\t<RadialBasisFunction rows='${grid.rows}' cols='${grid.columns}' "
      "width='$width' height='$height'"
      "${grid.interpolation == ChristieWarpInterpolation.linear ? " interpolation='linear'" : ''}>\n",
    );
    for (var i = 0; i < grid.points.length; i++) {
      final p = grid.points[i];
      final org = grid.originAt(i);
      xml.writeln(
        "\t\t<point x='${ChristieTwistGrid.formatNumber(p.dx)}' "
        "y='${ChristieTwistGrid.formatNumber(p.dy)}' "
        "orgX='${ChristieTwistGrid.formatNumber(org.dx)}' "
        "orgY='${ChristieTwistGrid.formatNumber(org.dy)}'/>",
      );
    }
    xml.write(
      '\t</RadialBasisFunction>\n\t<GainCorrection value="false"/>\n</RBFWarp>\n',
    );
    return xml.toString();
  }

  static ChristieWarpMap parse(Uint8List bytes) {
    final size = bytes.length;
    if (size < 104 || size > maxBytes) {
      throw const FormatException('Invalid C4TW file size.');
    }
    final data = ByteData.sublistView(bytes);
    if (data.getUint32(0) != _magic || data.getUint32(size - 4) != _magic) {
      throw const FormatException('Expected a C4TW warp map.');
    }
    int field(int offset) => data.getUint32(offset, Endian.little);
    final width = field(8);
    final height = field(12);
    if (width < 640 ||
        width > 8192 ||
        width % 8 != 0 ||
        height < 480 ||
        height > 4320) {
      throw FormatException('Unsupported C4TW panel size: ${width}x$height.');
    }
    final first = field(16);
    final second = field(20);
    final footer = size - 16;
    if (first < 64 ||
        second - first != 12 + height * (12 + width ~/ 4) ||
        second + 12 > footer) {
      throw const FormatException('Invalid C4TW block offsets.');
    }
    final firstLength = field(first + 4);
    final secondLength = field(second + 4);
    final end = second + secondLength + 2;
    if (first + firstLength + 2 != second ||
        secondLength < 10 + width * 6 ||
        end > footer ||
        field(footer) != firstLength ||
        field(footer + 4) != secondLength) {
      throw const FormatException('Invalid C4TW block lengths.');
    }
    bool valid(int offset, int start, int end) =>
        data.getUint16(offset, Endian.little) == _checksum(bytes, start, end);
    if (!valid(first + 2, first + 4, second - 2) ||
        !valid(second + 2, second + 4, end - 2) ||
        !valid(size - 6, 0, size - 6)) {
      throw const FormatException('The warp map failed its checksum checks.');
    }
    return ChristieWarpMap._(Uint8List.fromList(bytes).asUnmodifiableView());
  }

  static final _crc = List.generate(256, (byte) {
    var state = byte;
    for (var bit = 0; bit < 8; bit++) {
      state = (state >> 1) ^ (state.isOdd ? 0xa001 : 0);
    }
    return state;
  });

  static int _checksum(Uint8List bytes, int start, int end) {
    var state = 0xffff;
    for (var i = start; i < end; i++) {
      state = (state >> 8) ^ _crc[(state ^ bytes[i]) & 0xff];
    }
    var reflected = 0;
    for (var bit = 0; bit < 16; bit++) {
      reflected = (reflected << 1) | (state & 1);
      state >>= 1;
    }
    return reflected;
  }
}

/// 2D surface evaluator for C4TW encoding (Bezier smooth RBF/Catmull-Rom or
/// piecewise bilinear linear interpolation).
abstract interface class _WarpSurface2D {
  double evalX(double px, double py);
  double evalY(double px, double py);

  static _WarpSurface2D fit(ChristieTwistGrid grid) {
    if (grid.interpolation == ChristieWarpInterpolation.linear) {
      return _Bilinear2D.fromGrid(grid);
    }
    return grid.count <= 169
        ? _CubicRbf2D.fit(grid)
        : _CatmullRom2D.fromGrid(grid);
  }
}

/// Fast zero-allocation piecewise bilinear 2D evaluator for linear warp mode:
/// straight lines along every grid row and column, zero spline overshoot.
class _Bilinear2D implements _WarpSurface2D {
  _Bilinear2D._(
    this.cols,
    this.rows,
    this.invCellW,
    this.invCellH,
    this.px,
    this.py,
  );

  final int cols;
  final int rows;
  final double invCellW;
  final double invCellH;
  final Float64List px;
  final Float64List py;

  factory _Bilinear2D.fromGrid(ChristieTwistGrid grid) {
    final n = grid.count;
    final xs = Float64List(n);
    final ys = Float64List(n);
    for (var i = 0; i < n; i++) {
      xs[i] = grid.points[i].dx;
      ys[i] = grid.points[i].dy;
    }
    return _Bilinear2D._(
      grid.columns,
      grid.rows,
      (grid.columns - 1) / grid.width,
      (grid.rows - 1) / grid.height,
      xs,
      ys,
    );
  }

  double _sample(Float64List arr, double x, double y) {
    final u = (x * invCellW).clamp(0.0, cols - 1.0);
    final v = (y * invCellH).clamp(0.0, rows - 1.0);
    final c0 = math.min(u.floor(), cols - 2);
    final r0 = math.min(v.floor(), rows - 2);
    final tx = u - c0;
    final ty = v - r0;
    final topRow = r0 * cols;
    final botRow = (r0 + 1) * cols;
    final top =
        arr[topRow + c0] + (arr[topRow + c0 + 1] - arr[topRow + c0]) * tx;
    final bot =
        arr[botRow + c0] + (arr[botRow + c0 + 1] - arr[botRow + c0]) * tx;
    return top + (bot - top) * ty;
  }

  @override
  double evalX(double x, double y) => _sample(px, x, y);

  @override
  double evalY(double x, double y) => _sample(py, x, y);
}

/// Fast O(1)-per-pixel Catmull-Rom bicubic patch evaluator for dense grids
/// (`14×14` .. `33×33`) so binary C4TW compilation stays sub-second.
class _CatmullRom2D implements _WarpSurface2D {
  _CatmullRom2D._(
    this.cols,
    this.rows,
    this.invCellW,
    this.invCellH,
    this.px,
    this.py,
  );

  final int cols;
  final int rows;
  final double invCellW;
  final double invCellH;
  final Float64List px;
  final Float64List py;

  factory _CatmullRom2D.fromGrid(ChristieTwistGrid grid) {
    final n = grid.count;
    final xs = Float64List(n);
    final ys = Float64List(n);
    for (var i = 0; i < n; i++) {
      xs[i] = grid.points[i].dx;
      ys[i] = grid.points[i].dy;
    }
    return _CatmullRom2D._(
      grid.columns,
      grid.rows,
      (grid.columns - 1) / grid.width,
      (grid.rows - 1) / grid.height,
      xs,
      ys,
    );
  }

  static double _cr(double p0, double p1, double p2, double p3, double t) {
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        ((2.0 * p1) +
            (-p0 + p2) * t +
            (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
            (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
  }

  double _sample(Float64List arr, double x, double y) {
    final u = (x * invCellW).clamp(0.0, cols - 1.0);
    final v = (y * invCellH).clamp(0.0, rows - 1.0);
    final c1 = math.min(u.floor(), cols - 2);
    final r1 = math.min(v.floor(), rows - 2);
    final tu = u - c1;
    final tv = v - r1;
    final c0 = math.max(0, c1 - 1);
    final c2 = c1 + 1;
    final c3 = math.min(cols - 1, c1 + 2);
    final r0 = math.max(0, r1 - 1);
    final r2 = r1 + 1;
    final r3 = math.min(rows - 1, r1 + 2);

    double rowVal(int r) {
      final base = r * cols;
      return _cr(
        arr[base + c0],
        arr[base + c1],
        arr[base + c2],
        arr[base + c3],
        tu,
      );
    }

    return _cr(rowVal(r0), rowVal(r1), rowVal(r2), rowVal(r3), tv);
  }

  @override
  double evalX(double x, double y) => _sample(px, x, y);

  @override
  double evalY(double x, double y) => _sample(py, x, y);
}

/// Fast zero-allocation cubic RBF evaluator (`phi(r) = r^3`) for C4TW encoding.
class _CubicRbf2D implements _WarpSurface2D {
  _CubicRbf2D._(this.sx, this.sy, this.wx, this.wy);

  final Float64List sx;
  final Float64List sy;
  final Float64List wx;
  final Float64List wy;

  factory _CubicRbf2D.fit(ChristieTwistGrid grid) {
    final n = grid.count;
    final sx = Float64List(n);
    final sy = Float64List(n);
    final dx = Float64List(n);
    final dy = Float64List(n);
    for (var i = 0; i < n; i++) {
      final org = grid.originAt(i);
      sx[i] = org.dx;
      sy[i] = org.dy;
      dx[i] = grid.points[i].dx;
      dy[i] = grid.points[i].dy;
    }
    final size = n + 3;
    final matrix = List.generate(size, (_) => Float64List(size));
    for (var i = 0; i < n; i++) {
      for (var j = 0; j < n; j++) {
        final rx = sx[i] - sx[j];
        final ry = sy[i] - sy[j];
        final r2 = rx * rx + ry * ry;
        matrix[i][j] = r2 * math.sqrt(r2);
      }
      matrix[i][n] = 1.0;
      matrix[i][n + 1] = sx[i];
      matrix[i][n + 2] = sy[i];
      matrix[n][i] = 1.0;
      matrix[n + 1][i] = sx[i];
      matrix[n + 2][i] = sy[i];
    }
    final wx = _solve(matrix, dx, n);
    final wy = _solve(matrix, dy, n);
    return _CubicRbf2D._(sx, sy, wx, wy);
  }

  static Float64List _solve(List<Float64List> source, Float64List rhs, int n) {
    final size = n + 3;
    final a = [for (final row in source) Float64List.fromList(row)];
    final b = Float64List(size);
    for (var i = 0; i < n; i++) {
      b[i] = rhs[i];
    }
    for (var col = 0; col < size; col++) {
      var piv = col;
      var best = a[col][col].abs();
      for (var r = col + 1; r < size; r++) {
        final v = a[r][col].abs();
        if (v > best) {
          best = v;
          piv = r;
        }
      }
      if (best < 1e-12) {
        throw const FormatException('Singular RBF control grid.');
      }
      if (piv != col) {
        final tmp = a[col];
        a[col] = a[piv];
        a[piv] = tmp;
        final bt = b[col];
        b[col] = b[piv];
        b[piv] = bt;
      }
      final diag = a[col][col];
      for (var r = col + 1; r < size; r++) {
        final f = a[r][col] / diag;
        if (f == 0) continue;
        final ar = a[r];
        final ac = a[col];
        for (var c = col; c < size; c++) {
          ar[c] -= f * ac[c];
        }
        b[r] -= f * b[col];
      }
    }
    final x = Float64List(size);
    for (var r = size - 1; r >= 0; r--) {
      var sum = b[r];
      final ar = a[r];
      for (var c = r + 1; c < size; c++) {
        sum -= ar[c] * x[c];
      }
      x[r] = sum / ar[r];
    }
    return x;
  }

  @override
  double evalX(double px, double py) {
    final n = sx.length;
    var sum = wx[n] + wx[n + 1] * px + wx[n + 2] * py;
    for (var i = 0; i < n; i++) {
      final rx = px - sx[i];
      final ry = py - sy[i];
      final r2 = rx * rx + ry * ry;
      sum += wx[i] * r2 * math.sqrt(r2);
    }
    return sum;
  }

  @override
  double evalY(double px, double py) {
    final n = sx.length;
    var sum = wy[n] + wy[n + 1] * px + wy[n + 2] * py;
    for (var i = 0; i < n; i++) {
      final rx = px - sx[i];
      final ry = py - sy[i];
      final r2 = rx * rx + ry * ry;
      sum += wy[i] * r2 * math.sqrt(r2);
    }
    return sum;
  }
}
