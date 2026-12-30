import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:xml/xml.dart';

import 'twist_warp_preview.dart';

/// Christie electronics generation relevant to warping & Twist connectivity.
enum ChristieWarpPlatform { truLife, truLifePlus }

/// Surface interpolation and grid-line drawing mode for [ChristieTwistGrid]:
/// - [bezier]: smooth curved lines and smooth image deformation (cubic RBF /
///   bicubic Catmull-Rom on dense grids).
/// - [linear]: straight line segments between control points and piecewise
///   bilinear image deformation inside each cell (zero spline overshoot).
enum ChristieWarpInterpolation {
  bezier('Bezier'),
  linear('Linear');

  const ChristieWarpInterpolation(this.label);
  final String label;

  static ChristieWarpInterpolation fromJson(Object? raw) => switch (raw) {
    'linear' => ChristieWarpInterpolation.linear,
    _ => ChristieWarpInterpolation.bezier,
  };
}

/// Hardware warp capabilities of a Christie projector model.
class ChristieWarpProfile {
  const ChristieWarpProfile({
    required this.family,
    required this.platform,
    required this.nativeWidth,
    required this.nativeHeight,
    this.twistPort = 3003,
    this.deviceType = 'D4K',
    this.maxSlots = 4,
    this.supportsHttpC4tw = false,
  });

  final String family;
  final ChristieWarpPlatform platform;
  final int nativeWidth;
  final int nativeHeight;
  final int twistPort;
  final String deviceType;
  final int maxSlots;
  final bool supportsHttpC4tw;

  Size get resolution => Size(nativeWidth.toDouble(), nativeHeight.toDouble());

  ChristieWarpProfile withResolution(int width, int height) =>
      ChristieWarpProfile(
        family: family,
        platform: platform,
        nativeWidth: width > 0 ? width : nativeWidth,
        nativeHeight: height > 0 ? height : nativeHeight,
        twistPort: twistPort,
        deviceType: deviceType,
        maxSlots: maxSlots,
        supportsHttpC4tw: supportsHttpC4tw,
      );

  String get platformLabel => switch (platform) {
    ChristieWarpPlatform.truLife => 'TruLife',
    ChristieWarpPlatform.truLifePlus => 'TruLife+',
  };

  /// Infers the warp profile from a Christie projector's model/name string.
  static ChristieWarpProfile forModel(String? model) {
    final upper = (model ?? '').trim().toUpperCase();
    if (upper.contains('M 4K+25') || upper.contains('M4K+25')) {
      return const ChristieWarpProfile(
        family: 'M 4K+25 RGB',
        platform: ChristieWarpPlatform.truLifePlus,
        nativeWidth: 3840,
        nativeHeight: 2400,
        deviceType: 'D4K',
      );
    }
    if (upper.contains('M 4K25') ||
        upper.contains('M4K25') ||
        upper.contains('M-4K-25')) {
      return const ChristieWarpProfile(
        family: 'M 4K25 RGB',
        platform: ChristieWarpPlatform.truLifePlus,
        nativeWidth: 3840,
        nativeHeight: 2160,
        deviceType: 'D4K',
      );
    }
    if (upper.contains('GRIFFYN') && upper.contains('4K50')) {
      return const ChristieWarpProfile(
        family: 'Griffyn 4K50-RGB',
        platform: ChristieWarpPlatform.truLifePlus,
        nativeWidth: 4096,
        nativeHeight: 2160,
        deviceType: 'D4K',
      );
    }
    if (upper.contains('GRIFFYN')) {
      return const ChristieWarpProfile(
        family: 'Griffyn 4K35-RGB',
        platform: ChristieWarpPlatform.truLifePlus,
        nativeWidth: 4096,
        nativeHeight: 2160,
        deviceType: 'D4K',
      );
    }
    if (upper.contains('D4K40')) {
      return const ChristieWarpProfile(
        family: 'D4K40-RGB',
        platform: ChristieWarpPlatform.truLife,
        nativeWidth: 4096,
        nativeHeight: 2160,
        deviceType: 'D4K',
        supportsHttpC4tw: true,
      );
    }
    if (upper.contains('BOXER') && upper.contains('2K')) {
      return const ChristieWarpProfile(
        family: 'Boxer 2K',
        platform: ChristieWarpPlatform.truLife,
        nativeWidth: 2048,
        nativeHeight: 1080,
        deviceType: 'Boxer',
      );
    }
    if (upper.contains('BOXER')) {
      return const ChristieWarpProfile(
        family: 'Boxer 4K',
        platform: ChristieWarpPlatform.truLife,
        nativeWidth: 4096,
        nativeHeight: 2160,
        deviceType: 'Boxer',
      );
    }
    return const ChristieWarpProfile(
      family: 'Christie 4K',
      platform: ChristieWarpPlatform.truLifePlus,
      nativeWidth: 4096,
      nativeHeight: 2160,
      deviceType: 'D4K',
    );
  }
}

/// Immutable RBF control grid matching Christie Twist's `<RadialBasisFunction>`.
///
/// Points are stored row-major: index `row * columns + col`.
/// Nominal (unwarped) positions lie on the regular grid `[0..width] × [0..height]`.
/// Sub-pixel values and slightly out-of-bounds coordinates (e.g. `-11`, `4110`)
/// are supported identically to real Twist `.twistx` files.
class ChristieTwistGrid {
  ChristieTwistGrid({
    required this.columns,
    required this.rows,
    required this.width,
    required this.height,
    required List<Offset> points,
    this.interpolation = ChristieWarpInterpolation.bezier,
  }) : assert(columns >= 2 && columns <= maxDimension),
       assert(rows >= 2 && rows <= maxDimension),
       assert(width > 0 && height > 0),
       assert(points.length == columns * rows),
       points = List.unmodifiable(points);

  static const int minDimension = 2;
  static const int maxDimension = 33;
  static const double foldEpsilon = 1e-3;

  final int columns;
  final int rows;
  final double width;
  final double height;
  final List<Offset> points;
  final ChristieWarpInterpolation interpolation;

  Size get resolution => Size(width, height);
  int get count => points.length;

  /// Creates an unwarped identity grid.
  factory ChristieTwistGrid.identity({
    required int columns,
    required int rows,
    required double width,
    required double height,
    ChristieWarpInterpolation interpolation = ChristieWarpInterpolation.bezier,
  }) {
    final pts = <Offset>[
      for (var r = 0; r < rows; r++)
        for (var c = 0; c < columns; c++)
          Offset(width * c / (columns - 1), height * r / (rows - 1)),
    ];
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: pts,
      interpolation: interpolation,
    );
  }

  /// Returns a copy with [mode] as its line-drawing and warp interpolation mode.
  ChristieTwistGrid withInterpolation(ChristieWarpInterpolation mode) =>
      mode == interpolation
      ? this
      : ChristieTwistGrid(
          columns: columns,
          rows: rows,
          width: width,
          height: height,
          points: points,
          interpolation: mode,
        );

  /// Nominal (unwarped) position of control point [index].
  Offset originAt(int index) {
    final c = index % columns;
    final r = index ~/ columns;
    return Offset(width * c / (columns - 1), height * r / (rows - 1));
  }

  /// Current displacement (`point - origin`) of control point [index].
  Offset deltaAt(int index) => points[index] - originAt(index);

  /// True when every control point sits at its nominal position (within 0.005 px).
  bool get isIdentity {
    for (var i = 0; i < points.length; i++) {
      final d = deltaAt(i);
      if (d.dx.abs() > 0.005 || d.dy.abs() > 0.005) return false;
    }
    return true;
  }

  int indexOf(int col, int row) => row * columns + col;

  ({int col, int row}) coordsOf(int index) =>
      (col: index % columns, row: index ~/ columns);

  /// Returns indices of every point in [row].
  Set<int> rowIndices(int row) => {
    for (var c = 0; c < columns; c++) indexOf(c, row),
  };

  /// Returns indices of every point in [col].
  Set<int> colIndices(int col) => {
    for (var r = 0; r < rows; r++) indexOf(col, r),
  };

  /// Returns indices of the four corner points.
  Set<int> get cornerIndices => {
    0,
    columns - 1,
    (rows - 1) * columns,
    rows * columns - 1,
  };

  /// Moves every point in [indices] by [delta] (rounded to 0.01 px to prevent
  /// floating-point drift).
  ChristieTwistGrid movePoints(Iterable<int> indices, Offset delta) {
    if (delta == Offset.zero) return this;
    final set = indices.toSet();
    if (set.isEmpty) return this;
    final next = List<Offset>.of(points);
    for (final i in set) {
      if (i < 0 || i >= next.length) continue;
      next[i] = _roundOffset(next[i] + delta);
    }
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Sets [index] to an exact position [position].
  ChristieTwistGrid setPoint(int index, Offset position) {
    if (index < 0 || index >= points.length) return this;
    final rounded = _roundOffset(position);
    if (points[index] == rounded) return this;
    final next = List<Offset>.of(points);
    next[index] = rounded;
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Resets the selected [indices] back to their nominal positions.
  ChristieTwistGrid resetPoints(Iterable<int> indices) {
    final set = indices.toSet();
    if (set.isEmpty) return this;
    final next = List<Offset>.of(points);
    var changed = false;
    for (final i in set) {
      if (i < 0 || i >= next.length) continue;
      final org = originAt(i);
      if (next[i] != org) {
        next[i] = org;
        changed = true;
      }
    }
    if (!changed) return this;
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Resets every point in the grid to nominal positions.
  ChristieTwistGrid resetAll() => ChristieTwistGrid.identity(
    columns: columns,
    rows: rows,
    width: width,
    height: height,
    interpolation: interpolation,
  );

  /// Mirrors the warp horizontally around `x = width / 2`.
  ChristieTwistGrid mirrorHorizontal() {
    final next = List<Offset>.filled(points.length, Offset.zero);
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < columns; c++) {
        final src = points[indexOf(columns - 1 - c, r)];
        next[indexOf(c, r)] = _roundOffset(Offset(width - src.dx, src.dy));
      }
    }
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Mirrors the warp vertically around `y = height / 2`.
  ChristieTwistGrid mirrorVertical() {
    final next = List<Offset>.filled(points.length, Offset.zero);
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < columns; c++) {
        final src = points[indexOf(c, rows - 1 - r)];
        next[indexOf(c, r)] = _roundOffset(Offset(src.dx, height - src.dy));
      }
    }
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Scales this grid proportionally to a new panel resolution ([newWidth] ×
  /// [newHeight]), preserving relative control-point positions and offsets.
  ChristieTwistGrid scaledToResolution(double newWidth, double newHeight) {
    if (newWidth <= 0 || newHeight <= 0) return this;
    if ((width - newWidth).abs() < 1e-6 && (height - newHeight).abs() < 1e-6) {
      return this;
    }
    final sx = newWidth / width;
    final sy = newHeight / height;
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: newWidth,
      height: newHeight,
      points: [
        for (final p in points) _roundOffset(Offset(p.dx * sx, p.dy * sy)),
      ],
      interpolation: interpolation,
    );
  }

  /// Resamples this grid to [newColumns] × [newRows] using the active
  /// [interpolation] mode (smooth Bezier RBF/Catmull-Rom or piecewise linear)
  /// so the warp shape is preserved when changing grid density.
  ChristieTwistGrid resample(int newColumns, int newRows) {
    final cols = newColumns.clamp(minDimension, maxDimension);
    final rws = newRows.clamp(minDimension, maxDimension);
    if (cols == columns && rws == rows) return this;
    if (isIdentity) {
      return ChristieTwistGrid.identity(
        columns: cols,
        rows: rws,
        width: width,
        height: height,
        interpolation: interpolation,
      );
    }
    final mapper = buildSurfaceMapper();
    final next = <Offset>[
      for (var r = 0; r < rws; r++)
        for (var c = 0; c < cols; c++)
          _roundOffset(
            mapper(Offset(width * c / (cols - 1), height * r / (rws - 1))),
          ),
    ];
    return ChristieTwistGrid(
      columns: cols,
      rows: rws,
      width: width,
      height: height,
      points: next,
      interpolation: interpolation,
    );
  }

  /// Builds the surface evaluator (`source px -> warped px`) matching the
  /// grid's active [interpolation] mode:
  /// - [ChristieWarpInterpolation.linear]: exact piecewise bilinear.
  /// - [ChristieWarpInterpolation.bezier]: cubic RBF (up to 13×13) or bicubic
  ///   Catmull-Rom on denser grids.
  Offset Function(Offset) buildSurfaceMapper() {
    if (interpolation == ChristieWarpInterpolation.linear) {
      return _bilinearMap;
    }
    return buildRbfMapper();
  }

  /// Builds the smooth Bezier/RBF warp evaluator (`source px -> warped px`).
  /// Uses cubic RBF up to 13×13 and bicubic Catmull-Rom on denser grids.
  Offset Function(Offset) buildRbfMapper() {
    if (rows * columns <= 169) {
      try {
        return TwistWarpPreview(resolution, rows, columns).fit(points);
      } catch (_) {
        // Fall back to bicubic Catmull-Rom if matrix is ill-conditioned.
      }
    }
    return _catmullRomMap;
  }

  static double _catmullRom(
    double p0,
    double p1,
    double p2,
    double p3,
    double t,
  ) {
    final t2 = t * t;
    final t3 = t2 * t;
    return 0.5 *
        ((2.0 * p1) +
            (-p0 + p2) * t +
            (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
            (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3);
  }

  Offset _catmullRomMap(Offset sample) {
    final u = (sample.dx / width * (columns - 1)).clamp(0.0, columns - 1.0);
    final v = (sample.dy / height * (rows - 1)).clamp(0.0, rows - 1.0);
    final c1 = math.min(u.floor(), columns - 2);
    final r1 = math.min(v.floor(), rows - 2);
    final tu = u - c1;
    final tv = v - r1;
    final c0 = math.max(0, c1 - 1);
    final c2 = c1 + 1;
    final c3 = math.min(columns - 1, c1 + 2);
    final r0 = math.max(0, r1 - 1);
    final r2 = r1 + 1;
    final r3 = math.min(rows - 1, r1 + 2);

    Offset rowVal(int r) {
      final p0 = points[indexOf(c0, r)];
      final p1 = points[indexOf(c1, r)];
      final p2 = points[indexOf(c2, r)];
      final p3 = points[indexOf(c3, r)];
      return Offset(
        _catmullRom(p0.dx, p1.dx, p2.dx, p3.dx, tu),
        _catmullRom(p0.dy, p1.dy, p2.dy, p3.dy, tu),
      );
    }

    final q0 = rowVal(r0);
    final q1 = rowVal(r1);
    final q2 = rowVal(r2);
    final q3 = rowVal(r3);
    return Offset(
      _catmullRom(q0.dx, q1.dx, q2.dx, q3.dx, tv),
      _catmullRom(q0.dy, q1.dy, q2.dy, q3.dy, tv),
    );
  }

  Offset _bilinearMap(Offset sample) {
    final u = (sample.dx / width * (columns - 1)).clamp(0.0, columns - 1.0);
    final v = (sample.dy / height * (rows - 1)).clamp(0.0, rows - 1.0);
    final c0 = math.min(u.floor(), columns - 2);
    final r0 = math.min(v.floor(), rows - 2);
    final tx = u - c0;
    final ty = v - r0;
    final p00 = points[indexOf(c0, r0)];
    final p10 = points[indexOf(c0 + 1, r0)];
    final p01 = points[indexOf(c0, r0 + 1)];
    final p11 = points[indexOf(c0 + 1, r0 + 1)];
    final top = Offset.lerp(p00, p10, tx)!;
    final bottom = Offset.lerp(p01, p11, tx)!;
    return Offset.lerp(top, bottom, ty)!;
  }

  /// Returns all grid cells `(col, row)` whose quad is folded or inverted.
  List<({int col, int row})> foldedCells() {
    final folded = <({int col, int row})>[];
    for (var r = 0; r < rows - 1; r++) {
      for (var c = 0; c < columns - 1; c++) {
        final tl = points[indexOf(c, r)];
        final tr = points[indexOf(c + 1, r)];
        final br = points[indexOf(c + 1, r + 1)];
        final bl = points[indexOf(c, r + 1)];
        // All four corner cross products must be positive in screen coords (+x right, +y down).
        final c1 = _cross(tr - tl, bl - tl);
        final c2 = _cross(br - tr, tl - tr);
        final c3 = _cross(bl - br, tr - br);
        final c4 = _cross(tl - bl, br - bl);
        if (c1 <= foldEpsilon ||
            c2 <= foldEpsilon ||
            c3 <= foldEpsilon ||
            c4 <= foldEpsilon) {
          folded.add((col: c, row: r));
        }
      }
    }
    return folded;
  }

  bool get hasFoldedCells => foldedCells().isNotEmpty;

  int? get firstFoldedPointIndex {
    final cells = foldedCells();
    if (cells.isEmpty) return null;
    return indexOf(cells.first.col, cells.first.row);
  }

  static double _cross(Offset a, Offset b) => a.dx * b.dy - a.dy * b.dx;

  static Offset _roundOffset(Offset o) => Offset(
    (o.dx * 100).roundToDouble() / 100,
    (o.dy * 100).roundToDouble() / 100,
  );

  static String formatNumber(double value) {
    final rounded = (value * 100).roundToDouble() / 100;
    if ((rounded - rounded.roundToDouble()).abs() < 1e-9) {
      return '${rounded.round()}';
    }
    return rounded
        .toStringAsFixed(2)
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
  }

  Map<String, dynamic> toJson() => {
    'columns': columns,
    'rows': rows,
    'width': width,
    'height': height,
    'interpolation': interpolation.name,
    'points': [
      for (final p in points) [p.dx, p.dy],
    ],
  };

  /// Serializes this grid in the exact TruLife+ `warp.C4TW` JSON + `<RBFWarp>`
  /// payload format captured from Christie Twist 2.15 (`geometry` module v6).
  String toTruLifePlusWarpPayload() {
    final w = formatNumber(width);
    final h = formatNumber(height);
    num cleanNum(double v) {
      final rounded = (v * 1000).roundToDouble() / 1000;
      if ((rounded - rounded.roundToDouble()).abs() < 1e-9) {
        return rounded.round();
      }
      return rounded;
    }

    final whiteWarp = {
      'whiteWarp': {
        'algorithm': 'tps',
        'width': cleanNum(width),
        'height': cleanNum(height),
        'numPoints': points.length,
        'points': [
          for (var i = 0; i < points.length; i++)
            {
              'input': {
                'x': cleanNum(originAt(i).dx),
                'y': cleanNum(originAt(i).dy),
              },
              'output': {
                'x': cleanNum(points[i].dx),
                'y': cleanNum(points[i].dy),
              },
            },
        ],
      },
    };

    final xml = StringBuffer()
      ..writeln('<RBFWarp>')
      ..writeln('\t<Tiling enabled="false" applyWarpShift="false">')
      ..writeln('\t\t<InputWindowSize width="$w" height="$h"/>')
      ..writeln('\t\t<InputWindowPosition x="0" y="0"/>')
      ..writeln('\t\t<BlendPercent horizontal="25" vertical="25"/>')
      ..writeln('\t\t<InputResolution width="$w" height="$h"/>')
      ..writeln('\t</Tiling>')
      ..writeln(
        "\t<RadialBasisFunction rows='$rows' cols='$columns' width='$w' height='$h'"
        "${interpolation == ChristieWarpInterpolation.linear ? " interpolation='linear'" : ''}>",
      );
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final org = originAt(i);
      xml.writeln(
        "\t\t<point x='${formatNumber(p.dx)}' y='${formatNumber(p.dy)}' "
        "orgX='${formatNumber(org.dx)}' orgY='${formatNumber(org.dy)}'/>",
      );
    }
    xml
      ..writeln('\t</RadialBasisFunction>')
      ..writeln('\t<GainCorrection value="false"/>')
      ..writeln('</RBFWarp>');

    return '${jsonEncode(whiteWarp)}\x1c$xml';
  }

  /// Parses a recalled warp blob downloaded from `/downloads/twist_recall`.
  ///
  /// Supports both:
  /// - TruLife+ UTF-8 JSON + `<RBFWarp>` text payloads (`{"whiteWarp":...} <RBFWarp>...`)
  /// - Legacy TruLife binary `C4TW` files (`0x43345457` magic with embedded UTF-16LE `<RBFWarp>`)
  static ChristieTwistGrid parseRecallBytes(Uint8List bytes) {
    if (bytes.length >= 68) {
      final data = ByteData.sublistView(bytes);
      if (data.getUint32(0) == 0x43345457) {
        final first = data.getUint32(16, Endian.little);
        if (first > 64 && first <= bytes.length) {
          final codeUnits = <int>[];
          for (var off = 64; off + 1 < first; off += 2) {
            final unit = data.getUint16(off, Endian.little);
            if (unit == 0) break;
            codeUnits.add(unit);
          }
          final xml = String.fromCharCodes(codeUnits);
          return parseTruLifePlusWarpPayload(xml);
        }
      }
    }
    return parseTruLifePlusWarpPayload(
      utf8.decode(bytes, allowMalformed: true),
    );
  }

  /// Parses a TruLife+ JSON + `<RBFWarp>` payload (or bare `<RBFWarp>` XML).
  static ChristieTwistGrid parseTruLifePlusWarpPayload(String raw) {
    final xmlStart = raw.indexOf('<RBFWarp');
    if (xmlStart >= 0) {
      final xmlEnd = raw.indexOf('</RBFWarp>', xmlStart);
      final xmlSnippet = xmlEnd >= 0
          ? raw.substring(xmlStart, xmlEnd + '</RBFWarp>'.length)
          : raw.substring(xmlStart);
      final doc = XmlDocument.parse(xmlSnippet);
      final rbf = doc.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'RadialBasisFunction')
          .firstOrNull;
      if (rbf != null) {
        return ChristieTwistDocument._parseRbfElement(rbf);
      }
    }

    // Fallback: parse bare JSON `{"whiteWarp":{"width":...,"height":...,"points":[...]}}`
    final trimmed = raw.trim();
    if (trimmed.startsWith('{')) {
      final end = trimmed.lastIndexOf('}');
      final jsonStr = end > 0 ? trimmed.substring(0, end + 1) : trimmed;
      final decoded = jsonDecode(jsonStr);
      final ww = decoded is Map ? decoded['whiteWarp'] : null;
      if (ww is Map) {
        final w = (ww['width'] as num?)?.toDouble();
        final h = (ww['height'] as num?)?.toDouble();
        final pts = ww['points'];
        if (w != null &&
            h != null &&
            w > 0 &&
            h > 0 &&
            pts is List &&
            pts.length >= 4) {
          final xs = <double>{};
          final ys = <double>{};
          final outPts = <Offset>[];
          for (final p in pts) {
            if (p is! Map) continue;
            final inp = p['input'];
            final out = p['output'];
            if (inp is! Map || out is! Map) continue;
            final ix = (inp['x'] as num?)?.toDouble();
            final iy = (inp['y'] as num?)?.toDouble();
            final ox = (out['x'] as num?)?.toDouble();
            final oy = (out['y'] as num?)?.toDouble();
            if (ix == null || iy == null || ox == null || oy == null) continue;
            xs.add((ix * 100).roundToDouble() / 100);
            ys.add((iy * 100).roundToDouble() / 100);
            outPts.add(Offset(ox, oy));
          }
          if (xs.length >= 2 &&
              ys.length >= 2 &&
              xs.length * ys.length == outPts.length) {
            return ChristieTwistGrid(
              columns: xs.length,
              rows: ys.length,
              width: w,
              height: h,
              points: outPts,
            );
          }
        }
      }
    }
    throw const FormatException(
      'Unrecognized Christie Twist warp payload from projector.',
    );
  }

  static ChristieTwistGrid fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Expected a Christie warp map object');
    }
    final columns = raw['columns'];
    final rows = raw['rows'];
    final width = raw['width'];
    final height = raw['height'];
    final ptsRaw = raw['points'];
    if (columns is! int ||
        rows is! int ||
        columns < minDimension ||
        columns > maxDimension ||
        rows < minDimension ||
        rows > maxDimension ||
        width is! num ||
        height is! num ||
        width <= 0 ||
        height <= 0 ||
        ptsRaw is! List ||
        ptsRaw.length != columns * rows) {
      throw const FormatException('Invalid Christie warp grid in project file');
    }
    final points = <Offset>[];
    for (final entry in ptsRaw) {
      if (entry is! List ||
          entry.length != 2 ||
          entry[0] is! num ||
          entry[1] is! num) {
        throw const FormatException('Invalid Christie warp point');
      }
      final x = (entry[0] as num).toDouble();
      final y = (entry[1] as num).toDouble();
      if (!x.isFinite || !y.isFinite) {
        throw const FormatException('Non-finite Christie warp point');
      }
      points.add(Offset(x, y));
    }
    return ChristieTwistGrid(
      columns: columns,
      rows: rows,
      width: width.toDouble(),
      height: height.toDouble(),
      points: points,
      interpolation: ChristieWarpInterpolation.fromJson(raw['interpolation']),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! ChristieTwistGrid) return false;
    if (columns != other.columns ||
        rows != other.rows ||
        width != other.width ||
        height != other.height ||
        interpolation != other.interpolation ||
        points.length != other.points.length) {
      return false;
    }
    for (var i = 0; i < points.length; i++) {
      if (points[i] != other.points[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    columns,
    rows,
    width,
    height,
    interpolation,
    Object.hashAll(points),
  );
}

/// Projector connection metadata parsed from `<Projector>` in a `.twistx` file.
class ChristieTwistProjectorMeta {
  const ChristieTwistProjectorMeta({
    required this.uid,
    required this.id,
    required this.deviceType,
    required this.address,
    required this.port,
    required this.width,
    required this.height,
  });

  final String uid;
  final String id;
  final String deviceType;
  final String address;
  final int port;
  final double width;
  final double height;
}

/// One projector `<Set>` inside a Christie Twist `.twistx` file.
class ChristieTwistSet {
  const ChristieTwistSet({
    required this.index,
    required this.uid,
    required this.name,
    required this.grid,
    this.projector,
    this.canvasPosX = 0,
    this.canvasPosY = 0,
  });

  final int index;
  final String uid;
  final String name;
  final ChristieTwistGrid grid;
  final ChristieTwistProjectorMeta? projector;
  final int canvasPosX;
  final int canvasPosY;

  String get displayLabel {
    final ip = projector?.address;
    if (ip != null && ip.isNotEmpty) return '$name ($ip)';
    return name.isNotEmpty ? name : 'Projector ${index + 1}';
  }

  ChristieTwistSet withGrid(ChristieTwistGrid nextGrid) => ChristieTwistSet(
    index: index,
    uid: uid,
    name: name,
    grid: nextGrid,
    projector: projector,
    canvasPosX: canvasPosX,
    canvasPosY: canvasPosY,
  );
}

/// Full lossless parser and writer for Christie Twist `.twistx` files
/// (both single-projector and multi-projector configurations like Twist 2.x).
///
/// Editing one `<Set>` preserves every other projector's `<Set>`, masks,
/// blend info, and brightness uniformity sections untouched when saving.
class ChristieTwistDocument {
  ChristieTwistDocument._(
    this._sourceXml, {
    required this.sets,
    required this.configurationName,
    required this.warpLocation,
    this.planarHOverlap = 10.0,
    this.planarVOverlap = 10.0,
  });

  final XmlDocument? _sourceXml;
  final List<ChristieTwistSet> sets;
  final String configurationName;
  final int warpLocation;
  final double planarHOverlap;
  final double planarVOverlap;

  /// Creates a standalone `.twistx` document for one or more wall projectors.
  factory ChristieTwistDocument.multi({
    required List<ChristieTwistSet> sets,
    String configurationName = 'Twist',
    int warpLocation = 1,
    double planarHOverlap = 10.0,
    double planarVOverlap = 10.0,
  }) => ChristieTwistDocument._(
    null,
    sets: List.unmodifiable(sets),
    configurationName: configurationName,
    warpLocation: warpLocation,
    planarHOverlap: planarHOverlap,
    planarVOverlap: planarVOverlap,
  );

  /// Infers integer wall `(col, row)` coordinates from workspace card positions
  /// by clustering nearby Y coordinates into rows and sorting left-to-right.
  static List<({int col, int row})> inferWallPositions(
    List<({double x, double y})> positions,
  ) {
    if (positions.isEmpty) return const [];
    if (positions.length == 1) return const [(col: 0, row: 0)];
    final indexed = [
      for (var i = 0; i < positions.length; i++)
        (index: i, x: positions[i].x, y: positions[i].y),
    ]..sort((a, b) => a.y.compareTo(b.y));

    // Cluster into rows whenever vertical gap exceeds 120 workspace units.
    final rows = <List<({int index, double x, double y})>>[];
    for (final item in indexed) {
      if (rows.isEmpty || (item.y - rows.last.first.y).abs() > 120) {
        rows.add([item]);
      } else {
        rows.last.add(item);
      }
    }
    final result = List<({int col, int row})>.filled(positions.length, (
      col: 0,
      row: 0,
    ));
    for (var r = 0; r < rows.length; r++) {
      final row = rows[r]..sort((a, b) => a.x.compareTo(b.x));
      for (var c = 0; c < row.length; c++) {
        result[row[c].index] = (col: c, row: r);
      }
    }
    return result;
  }

  /// Creates a fresh standalone `.twistx` document for a single projector.
  factory ChristieTwistDocument.single({
    required String name,
    required String ipAddress,
    required ChristieWarpProfile profile,
    required ChristieTwistGrid grid,
    int warpLocation = 1,
    String uid = '',
  }) {
    final resolvedUid = uid.isNotEmpty
        ? uid
        : '${profile.deviceType}***00:00:00:00:00:00';
    final meta = ChristieTwistProjectorMeta(
      uid: resolvedUid,
      id: name,
      deviceType: profile.deviceType,
      address: ipAddress,
      port: profile.twistPort,
      width: grid.width,
      height: grid.height,
    );
    return ChristieTwistDocument._(
      null,
      sets: [
        ChristieTwistSet(
          index: 0,
          uid: resolvedUid,
          name: name,
          grid: grid,
          projector: meta,
        ),
      ],
      configurationName: 'Twist',
      warpLocation: warpLocation,
    );
  }

  /// Parses any valid Christie Twist `.twistx` XML (single or multi-projector).
  static ChristieTwistDocument parse(String xmlText) {
    final document = XmlDocument.parse(xmlText);
    final root = document.rootElement;
    if (root.name.local != 'TwistConfiguration') {
      throw const FormatException(
        'Expected a Christie Twist (.twistx) configuration file.',
      );
    }

    final projectorsByUid = <String, ChristieTwistProjectorMeta>{};
    for (final proj in root.childElements.where(
      (e) => e.name.local == 'Projector',
    )) {
      final device = proj.childElements
          .where((e) => e.name.local == 'device')
          .firstOrNull;
      if (device == null) continue;
      final uid = device.getAttribute('UID') ?? '';
      if (uid.isEmpty) continue;
      final id =
          device.childElements
              .where((e) => e.name.local == 'id')
              .firstOrNull
              ?.innerText
              .trim() ??
          '';
      final conn = device.childElements
          .where((e) => e.name.local == 'connection')
          .firstOrNull;
      final address =
          conn?.childElements
              .where((e) => e.name.local == 'address')
              .firstOrNull
              ?.innerText
              .trim() ??
          '';
      final portText =
          conn?.childElements
              .where((e) => e.name.local == 'port')
              .firstOrNull
              ?.innerText
              .trim() ??
          '3003';
      projectorsByUid[uid] = ChristieTwistProjectorMeta(
        uid: uid,
        id: id,
        deviceType: device.getAttribute('type') ?? 'D4K',
        address: address,
        port: int.tryParse(portText) ?? 3003,
        width: double.tryParse(proj.getAttribute('Width') ?? '') ?? 4096,
        height: double.tryParse(proj.getAttribute('Height') ?? '') ?? 2160,
      );
    }

    final config = root.childElements
        .where((e) => e.name.local == 'Configuration')
        .firstOrNull;
    final configName = config?.getAttribute('Name') ?? 'Twist';
    final warpLoc =
        int.tryParse(config?.getAttribute('WarpLocation') ?? '') ?? 1;
    final blendEl = config?.childElements
        .where((e) => e.name.local == 'Blend')
        .firstOrNull;
    final planarH =
        double.tryParse(
          blendEl?.childElements
                  .where((e) => e.name.local == 'PlanarHOverlap')
                  .firstOrNull
                  ?.innerText
                  .trim() ??
              '',
        ) ??
        10.0;
    final planarV =
        double.tryParse(
          blendEl?.childElements
                  .where((e) => e.name.local == 'PlanarVOverlap')
                  .firstOrNull
                  ?.innerText
                  .trim() ??
              '',
        ) ??
        10.0;

    final setElements = config != null
        ? config.childElements.where((e) => e.name.local == 'Set').toList()
        : root.descendants
              .whereType<XmlElement>()
              .where((e) => e.name.local == 'Set')
              .toList();

    final sets = <ChristieTwistSet>[];
    if (setElements.isNotEmpty) {
      for (var idx = 0; idx < setElements.length; idx++) {
        final setEl = setElements[idx];
        final rbf = setEl.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'RadialBasisFunction')
            .firstOrNull;
        if (rbf == null) continue;
        final grid = _parseRbfElement(rbf);
        final uid = setEl.getAttribute('ProjectorUID') ?? '';
        final name = setEl.getAttribute('Name') ?? 'Projector ${idx + 1}';
        sets.add(
          ChristieTwistSet(
            index: sets.length,
            uid: uid,
            name: name,
            grid: grid,
            projector: projectorsByUid[uid],
            canvasPosX:
                int.tryParse(setEl.getAttribute('CanvasPosX') ?? '') ?? 0,
            canvasPosY:
                int.tryParse(setEl.getAttribute('CanvasPosY') ?? '') ?? 0,
          ),
        );
      }
    } else {
      // Minimal `.twistx` containing a bare `<RadialBasisFunction>` without `<Set>`.
      final rbfs = root.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'RadialBasisFunction')
          .toList();
      for (var idx = 0; idx < rbfs.length; idx++) {
        sets.add(
          ChristieTwistSet(
            index: idx,
            uid: '',
            name: 'Projector ${idx + 1}',
            grid: _parseRbfElement(rbfs[idx]),
          ),
        );
      }
    }

    if (sets.isEmpty) {
      throw const FormatException(
        'No warp grid (<RadialBasisFunction>) found in this .twistx file.',
      );
    }

    return ChristieTwistDocument._(
      document,
      sets: List.unmodifiable(sets),
      configurationName: configName,
      warpLocation: warpLoc,
      planarHOverlap: planarH,
      planarVOverlap: planarV,
    );
  }

  /// Finds the best matching set index for a workspace projector by IP address,
  /// serial number, or name; returns `0` if none match directly.
  int bestSetIndexFor({
    required String ipAddress,
    String? serialNumber,
    String? name,
  }) {
    for (var i = 0; i < sets.length; i++) {
      if (sets[i].projector?.address == ipAddress) return i;
    }
    if (serialNumber != null &&
        serialNumber.isNotEmpty &&
        serialNumber != '-') {
      final needle = serialNumber.toUpperCase();
      for (var i = 0; i < sets.length; i++) {
        if ((sets[i].projector?.id ?? '').toUpperCase().contains(needle)) {
          return i;
        }
      }
    }
    if (name != null && name.isNotEmpty) {
      final needle = name.toUpperCase();
      for (var i = 0; i < sets.length; i++) {
        if (sets[i].name.toUpperCase().contains(needle)) return i;
      }
    }
    return 0;
  }

  /// Returns a new document with set [setIndex] updated to [grid].
  ChristieTwistDocument withSetGrid(int setIndex, ChristieTwistGrid grid) {
    final nextSets = List<ChristieTwistSet>.of(sets);
    nextSets[setIndex] = nextSets[setIndex].withGrid(grid);
    return ChristieTwistDocument._(
      _sourceXml,
      sets: List.unmodifiable(nextSets),
      configurationName: configurationName,
      warpLocation: warpLocation,
      planarHOverlap: planarHOverlap,
      planarVOverlap: planarVOverlap,
    );
  }

  /// Serializes this document back to valid Christie Twist `.twistx` XML.
  ///
  /// When opened from an existing `.twistx`, preserves all untouched XML
  /// sections (other projectors, masks, blend info, brightness uniformity).
  String toXmlString() {
    if (_sourceXml != null) {
      final copy = _sourceXml.copy();
      final root = copy.rootElement;
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      root.setAttribute(
        'lastModifiedTime',
        '${now.year}-${two(now.month)}-${two(now.day)}_'
            '${two(now.hour)}-${two(now.minute)}-${two(now.second)}',
      );
      root.setAttribute('lastModifiedBy', 'Projector Grid');

      final rbfs = root.descendants
          .whereType<XmlElement>()
          .where((e) => e.name.local == 'RadialBasisFunction')
          .toList();
      for (var i = 0; i < sets.length && i < rbfs.length; i++) {
        _writeRbfElement(rbfs[i], sets[i].grid);
      }
      return copy.toXmlString();
    }

    // Standalone generation for newly created single- or multi-projector walls.
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}-${two(now.minute)}-${two(now.second)}';

    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
        '<TwistConfiguration version="2.12.0" build="ProjectorGrid" '
        'licenseInfo="3" lowestLicenseTier="0" '
        'xmlns="http://www.christiedigital.com/warping" '
        'lastModifiedTime="$stamp" lastModifiedBy="Projector Grid">',
      );

    for (var idx = 0; idx < sets.length; idx++) {
      final set = sets[idx];
      final grid = set.grid;
      final meta = set.projector;
      final w = ChristieTwistGrid.formatNumber(grid.width);
      final h = ChristieTwistGrid.formatNumber(grid.height);
      final uid = _escapeAttr(
        set.uid.isNotEmpty
            ? set.uid
            : (meta?.uid ??
                  'D4K***00:00:00:00:00:${(idx + 1).toRadixString(16).padLeft(2, '0')}'),
      );
      final deviceType = _escapeAttr(meta?.deviceType ?? 'D4K');
      final id = _escapeText(meta?.id ?? set.name);
      final ip = _escapeText(meta?.address ?? '192.168.0.${100 + idx}');
      final port = meta?.port ?? 3003;
      buf
        ..writeln(
          '    <Projector Width="$w" Height="$h" '
          'WarpContinuityMode="false" PortraitMode="0">',
        )
        ..writeln(
          "        <device type='$deviceType' name='$deviceType' "
          "UID='$uid' password='' version='1.0'>",
        )
        ..writeln('            <id>$id</id>')
        ..writeln("            <connection type='ETHERNET'>")
        ..writeln('                <address>$ip</address>')
        ..writeln('                <port>$port</port>')
        ..writeln('            </connection>')
        ..writeln('        </device>')
        ..writeln('        <GlobalIntensity>1.000000</GlobalIntensity>')
        ..writeln('    </Projector>');
    }

    buf
      ..writeln(
        '    <Configuration Name="${_escapeAttr(configurationName)}" '
        'WarpLocation="$warpLocation" BlendLocation="1" '
        'BlackLevelLocation="-2">',
      )
      ..writeln('        <Blend>')
      ..writeln('            <Mode>none</Mode>')
      ..writeln(
        '            <PlanarHOverlap>${planarHOverlap.toStringAsFixed(6)}</PlanarHOverlap>',
      )
      ..writeln(
        '            <PlanarVOverlap>${planarVOverlap.toStringAsFixed(6)}</PlanarVOverlap>',
      )
      ..writeln('        </Blend>');

    for (var idx = 0; idx < sets.length; idx++) {
      final set = sets[idx];
      final grid = set.grid;
      final meta = set.projector;
      final w = ChristieTwistGrid.formatNumber(grid.width);
      final h = ChristieTwistGrid.formatNumber(grid.height);
      final halfW = ChristieTwistGrid.formatNumber(grid.width / 2);
      final halfH = ChristieTwistGrid.formatNumber(grid.height / 2);
      final uid = _escapeAttr(
        set.uid.isNotEmpty
            ? set.uid
            : (meta?.uid ??
                  'D4K***00:00:00:00:00:${(idx + 1).toRadixString(16).padLeft(2, '0')}'),
      );
      final setName = _escapeAttr(set.name);

      buf
        ..writeln(
          '        <Set ProjectorUID="$uid" Width="$w" Height="$h" '
          'Name="$setName" CanvasPosX="${set.canvasPosX}" CanvasPosY="${set.canvasPosY}">',
        )
        ..writeln('            <WarpBackgroundImage Name=""/>')
        ..writeln('            <RBFWarp>')
        ..writeln(
          '                <Tiling enabled="false" applyWarpShift="false">',
        )
        ..writeln(
          '                    <InputWindowSize width="$w" height="$h"/>',
        )
        ..writeln('                    <InputWindowPosition x="0" y="0"/>')
        ..writeln(
          '                    <BlendPercent horizontal="25" vertical="25"/>',
        )
        ..writeln(
          '                    <InputResolution width="$w" height="$h"/>',
        )
        ..writeln('                </Tiling>')
        ..writeln(
          "                <RadialBasisFunction rows='${grid.rows}' "
          "cols='${grid.columns}' width='$w' height='$h'"
          "${grid.interpolation == ChristieWarpInterpolation.linear ? " interpolation='linear'" : ''}>",
        );

      for (var i = 0; i < grid.points.length; i++) {
        final p = grid.points[i];
        final org = grid.originAt(i);
        buf.writeln(
          "                    <point "
          "x='${ChristieTwistGrid.formatNumber(p.dx)}' "
          "y='${ChristieTwistGrid.formatNumber(p.dy)}' "
          "orgX='${ChristieTwistGrid.formatNumber(org.dx)}' "
          "orgY='${ChristieTwistGrid.formatNumber(org.dy)}'/>",
        );
      }

      buf
        ..writeln('                </RadialBasisFunction>')
        ..writeln('                <GainCorrection value="false"/>')
        ..writeln('            </RBFWarp>');

      for (final maskTag in ['Mask', 'BlendMask', 'MapperMask', 'ScreenMask']) {
        buf
          ..writeln('            <$maskTag>')
          ..writeln(
            '                <Curve name="">\n'
            '                    0 0 0\n'
            '                    0.5 $halfW 0\n'
            '                </Curve>',
          )
          ..writeln(
            '                <Curve name="">\n'
            '                    0 $w 0\n'
            '                    0.5 $w $halfH\n'
            '                </Curve>',
          )
          ..writeln(
            '                <Curve name="">\n'
            '                    0 $w $h\n'
            '                    0.5 $halfW $h\n'
            '                </Curve>',
          )
          ..writeln(
            '                <Curve name="">\n'
            '                    0 0 $h\n'
            '                    0.5 0 $halfH\n'
            '                </Curve>',
          )
          ..writeln('            </$maskTag>');
      }

      buf.writeln('        </Set>');
    }

    buf
      ..writeln('    </Configuration>')
      ..writeln('</TwistConfiguration>');
    return buf.toString();
  }

  static ChristieTwistGrid _parseRbfElement(XmlElement rbf) {
    final rows = int.tryParse(rbf.getAttribute('rows') ?? '');
    final cols = int.tryParse(rbf.getAttribute('cols') ?? '');
    final width = double.tryParse(rbf.getAttribute('width') ?? '');
    final height = double.tryParse(rbf.getAttribute('height') ?? '');
    final pointEls = rbf.childElements
        .where((e) => e.name.local == 'point')
        .toList();
    if (rows == null ||
        cols == null ||
        rows < ChristieTwistGrid.minDimension ||
        rows > ChristieTwistGrid.maxDimension ||
        cols < ChristieTwistGrid.minDimension ||
        cols > ChristieTwistGrid.maxDimension ||
        width == null ||
        height == null ||
        !width.isFinite ||
        !height.isFinite ||
        width <= 0 ||
        height <= 0 ||
        pointEls.length != rows * cols) {
      throw const FormatException('Invalid RadialBasisFunction grid.');
    }
    final points = <Offset>[];
    for (var i = 0; i < pointEls.length; i++) {
      final el = pointEls[i];
      final x = double.tryParse(el.getAttribute('x') ?? '');
      final y = double.tryParse(el.getAttribute('y') ?? '');
      if (x == null || y == null || !x.isFinite || !y.isFinite) {
        throw const FormatException('Invalid warp point coordinates.');
      }
      points.add(Offset(x, y));
    }
    return ChristieTwistGrid(
      columns: cols,
      rows: rows,
      width: width,
      height: height,
      points: points,
      interpolation: ChristieWarpInterpolation.fromJson(
        rbf.getAttribute('interpolation'),
      ),
    );
  }

  static void _writeRbfElement(XmlElement rbf, ChristieTwistGrid grid) {
    final w = ChristieTwistGrid.formatNumber(grid.width);
    final h = ChristieTwistGrid.formatNumber(grid.height);
    rbf.setAttribute('rows', '${grid.rows}');
    rbf.setAttribute('cols', '${grid.columns}');
    rbf.setAttribute('width', w);
    rbf.setAttribute('height', h);
    if (grid.interpolation == ChristieWarpInterpolation.linear) {
      rbf.setAttribute('interpolation', 'linear');
    } else {
      rbf.removeAttribute('interpolation');
    }
    rbf.children.clear();
    for (var i = 0; i < grid.points.length; i++) {
      final p = grid.points[i];
      final org = grid.originAt(i);
      rbf.children.add(XmlText('\n            \t\t'));
      rbf.children.add(
        XmlElement(XmlName.parts('point'), [
          XmlAttribute(
            XmlName.parts('x'),
            ChristieTwistGrid.formatNumber(p.dx),
          ),
          XmlAttribute(
            XmlName.parts('y'),
            ChristieTwistGrid.formatNumber(p.dy),
          ),
          XmlAttribute(
            XmlName.parts('orgX'),
            ChristieTwistGrid.formatNumber(org.dx),
          ),
          XmlAttribute(
            XmlName.parts('orgY'),
            ChristieTwistGrid.formatNumber(org.dy),
          ),
        ]),
      );
    }
    rbf.children.add(XmlText('\n            \t'));
  }

  static String _escapeAttr(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  static String _escapeText(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
