import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/twist_warp_preview.dart';

void main() {
  test('D4K40 cubic preview matches a measured intermediate sample', () {
    final preview = TwistWarpPreview(const Size(4096, 2160), 3, 3);
    final points = [
      for (final y in [0.0, 1080.0, 2160.0])
        for (final x in [0.0, 2048.0, 4096.0]) Offset(x, y),
    ];
    final identity = preview.fit(points);
    expect(identity(const Offset(1024, 540)), const Offset(1024, 540));
    points[0] = const Offset(282.666, 135.922);
    final warp = preview.fit(points);
    expect(warp(Offset.zero).dx, closeTo(282.666, 1e-8));
    expect(warp(Offset.zero).dy, closeTo(135.922, 1e-8));
    expect(warp(const Offset(0, 540)).dx, closeTo(119.9119, 0.004));
    expect(warp(const Offset(0, 1080)).dx, closeTo(0, 1e-8));
  });
}
