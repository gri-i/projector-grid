import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'twist_warp_preview.dart';

/// A checked 4096×2160 C4TW map for Christie D4K40-RGB.
class ChristieWarpMap {
  const ChristieWarpMap._(this.bytes);

  static const maxBytes = 16 * 1024 * 1024;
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
    const width = 4096, height = 2160, stride = 1036;
    final points = [
      for (final y in [0, height ~/ 2, height])
        for (final x in [0, width ~/ 2, width])
          Offset(x == 0 && y == 0 ? cornerX : x.toDouble(), y.toDouble()),
    ];
    final xml = StringBuffer(
      '<RBFWarp>\n\t<Tiling enabled="false" applyWarpShift="false">\n'
      '\t\t<InputWindowSize width="4096" height="2160"/>\n'
      '\t\t<InputWindowPosition x="0" y="0"/>\n'
      '\t\t<BlendPercent horizontal="25" vertical="25"/>\n'
      '\t\t<InputResolution width="4096" height="2160"/>\n\t</Tiling>\n'
      "\t<RadialBasisFunction rows='3' cols='3' width='4096' height='2160'>\n",
    );
    for (var i = 0; i < points.length; i++) {
      final x = points[i].dx;
      final y = points[i].dy.toInt();
      final sourceX = (i % 3) * (width ~/ 2);
      xml.writeln(
        "\t\t<point x='${x == x.round() ? x.round() : x}' y='$y' orgX='$sourceX' orgY='$y'/>",
      );
    }
    xml.write(
      '\t</RadialBasisFunction>\n\t<GainCorrection value="false"/>\n</RBFWarp>\n',
    );
    final units = xml.toString().codeUnits;
    final first = 64 + ((units.length + 1) & ~1) * 2;
    final second = first + 12 + height * stride;
    const secondLength = 41870;
    final verticalEnd = second + secondLength + 2;
    final footer = verticalEnd + 46;
    final bytes = Uint8List(footer + 16);
    final data = ByteData.sublistView(bytes);
    void u16(int at, int value) => data.setUint16(at, value, Endian.little);
    void u32(int at, int value) => data.setUint32(at, value, Endian.little);
    data.setUint32(0, 0x43345457);
    u32(8, width);
    u32(12, height);
    u32(16, first);
    u32(20, second);
    for (var i = 0; i < units.length; i++) {
      u16(64 + i * 2, units[i]);
    }
    final firstLength = second - first - 2;
    u16(first, 14);
    u32(first + 4, firstLength);
    u32(first + 8, 5);
    final warp = TwistWarpPreview(
      const Size(4096, 2160),
      3,
      3,
    ).fitHorizontal(points);
    final float = Float32List(1);
    double f32(double value) => (float..[0] = value)[0];
    for (var y = 0; y < height; y++) {
      final start = first + 12 + y * stride;
      final origin = warp(0, y);
      var scale = math.max(256, (256 / (warp(1, y) - origin)).round());
      final coordinate = (origin * scale - 0.5).ceil();
      var numerator = coordinate % scale;
      var whole = (coordinate - numerator) ~/ scale;
      data.setInt16(start, whole, Endian.little);
      u16(start + 2, scale);
      u16(start + 4, numerator);
      data.setInt16(start + 6, -13, Endian.little);
      var direction = 0;
      var word = 0;
      for (var x = 1; x <= width; x++) {
        final target = warp(x, y);
        final realized = f32(whole + f32(numerator / scale));
        final distance = f32(f32(target) - realized);
        final desired = distance > 0
            ? f32(256 / distance).clamp(128, 4095)
            : 4095;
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
        scale += change;
        if ((whole + numerator / scale - target).abs() > 0.25) {
          throw const FormatException(
            'The generated Warp exceeds the 0.25 px preview error limit.',
          );
        }
        word =
            (word << 2) |
            (change == 0 ? 0 : (change == 1 ? 1 : (change == -1 ? 2 : 3)));
        if (x % 8 == 0) {
          u16(start + 8 + (x ~/ 8 - 1) * 2, word);
          word = 0;
        }
      }
      u32(start + stride - 4, y == height - 1 ? 15 : 5);
    }
    u16(second, 14);
    u32(second + 4, secondLength);
    u16(second + 8, 6);
    u16(second + 10, width);
    for (var x = 0; x < width; x++) {
      u16(second + 14 + x * 6, 256);
    }
    final verticalRows = second + 12 + width * 6;
    for (var y = 0; y < height; y++) {
      final row = verticalRows + y * 8;
      data.setInt16(row, -14, Endian.little);
      u16(row + 2, 256);
      u16(row + 4, 17);
      u16(row + 6, 256);
    }
    u32(verticalEnd - 4, 15);
    u32(verticalEnd + 4, 4);
    u32(footer, firstLength);
    u32(footer + 4, secondLength);
    u16(first + 2, _checksum(bytes, first + 4, second - 2));
    u16(second + 2, _checksum(bytes, second + 4, verticalEnd - 2));
    u16(footer + 10, _checksum(bytes, 0, footer + 10));
    data.setUint32(footer + 12, 0x43345457);
    return ChristieWarpMap._(bytes.asUnmodifiableView());
  }

  static ChristieWarpMap parse(Uint8List bytes) {
    const magic = 0x43345457;
    final size = bytes.length;
    if (size < 104 || size > maxBytes) {
      throw const FormatException('Invalid C4TW file size.');
    }
    final data = ByteData.sublistView(bytes);
    if (data.getUint32(0) != magic || data.getUint32(size - 4) != magic) {
      throw const FormatException('Expected a C4TW warp map.');
    }
    int field(int offset) => data.getUint32(offset, Endian.little);
    if (field(8) != 4096 || field(12) != 2160) {
      throw const FormatException('The warp map must be 4096 × 2160.');
    }
    final first = field(16);
    final second = field(20);
    final footer = size - 16;
    if (first < 64 ||
        second - first != 12 + 2160 * (12 + 4096 ~/ 4) ||
        second + 12 > footer) {
      throw const FormatException('Invalid C4TW block offsets.');
    }
    final firstLength = field(first + 4);
    final secondLength = field(second + 4);
    final end = second + secondLength + 2;
    if (first + firstLength + 2 != second ||
        secondLength < 10 + 4096 * 6 ||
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
