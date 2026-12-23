import 'dart:math' as math;
import 'dart:ui';

/// Cubic radial basis fit against a regular grid in projector pixels.
class TwistWarpPreview {
  TwistWarpPreview(this.resolution, int rows, int columns)
    : _knots = [
        for (var row = 0; row < rows; row++)
          for (var column = 0; column < columns; column++)
            Offset(
              column / (columns - 1),
              row * resolution.height / (rows - 1) / resolution.width,
            ),
      ] {
    final n = _knots.length;
    final size = n + 3;
    _lu = [
      for (final knot in _knots) _basis(knot),
      [for (var i = 0; i < n; i++) 1.0, 0, 0, 0],
      [for (final knot in _knots) knot.dx, 0, 0, 0],
      [for (final knot in _knots) knot.dy, 0, 0, 0],
    ];
    _permutation = List.generate(size, (i) => i);

    for (var c = 0; c < size; c++) {
      var pivot = c;
      for (var r = c + 1; r < size; r++) {
        if (_lu[r][c].abs() > _lu[pivot][c].abs()) pivot = r;
      }
      final row = _lu[c];
      _lu[c] = _lu[pivot];
      _lu[pivot] = row;
      final order = _permutation[c];
      _permutation[c] = _permutation[pivot];
      _permutation[pivot] = order;
      final divisor = _lu[c][c];
      if (divisor.abs() < 1e-14) throw StateError('Degenerate warp grid');
      for (var r = c + 1; r < size; r++) {
        final factor = _lu[r][c] / divisor;
        _lu[r][c] = factor;
        for (var j = c + 1; j < size; j++) {
          _lu[r][j] -= factor * _lu[c][j];
        }
      }
    }
  }

  final Size resolution;
  final List<Offset> _knots;
  late final List<List<double>> _lu;
  late final List<int> _permutation;

  List<double> _basis(Offset sample) => [
    for (final knot in _knots)
      (sample - knot).distanceSquared * (sample - knot).distance,
    1,
    sample.dx,
    sample.dy,
  ];

  List<Offset> _fitTerms(List<Offset> destinations) {
    final n = _knots.length;
    final size = n + 3;
    final differences = [
      for (var i = 0; i < n; i++)
        destinations[i] - _knots[i] * resolution.width,
      Offset.zero,
      Offset.zero,
      Offset.zero,
    ];
    final terms = [for (final index in _permutation) differences[index]];
    for (var r = 0; r < size; r++) {
      for (var c = 0; c < r; c++) {
        terms[r] -= terms[c] * _lu[r][c];
      }
    }
    for (var r = size - 1; r >= 0; r--) {
      for (var c = r + 1; c < size; c++) {
        terms[r] -= terms[c] * _lu[r][c];
      }
      terms[r] /= _lu[r][r];
    }
    return terms;
  }

  Offset Function(Offset) fit(List<Offset> destinations) {
    final terms = _fitTerms(destinations);
    return (sample) {
      final weights = _basis(sample / resolution.width);
      var result = sample;
      for (var i = 0; i < terms.length; i++) {
        result += terms[i] * weights[i];
      }
      return result;
    };
  }

  double Function(int, int) fitHorizontal(List<Offset> destinations) {
    final weights = _fitTerms(destinations).map((term) => term.dx).toList();
    final count = _knots.length;
    final yOffsets = List.generate(
      resolution.height.toInt(),
      (row) => [
        for (final knot in _knots) _square(row / resolution.width - knot.dy),
      ],
    );
    final xOffsets = List.generate(
      resolution.width.toInt() + 1,
      (column) => [
        for (final knot in _knots) _square(column / resolution.width - knot.dx),
      ],
    );
    return (x, y) {
      var delta = 0.0;
      final dx = xOffsets[x];
      final dy = yOffsets[y];
      for (var i = 0; i < count; i++) {
        final squared = dx[i] + dy[i];
        delta += weights[i] * squared * math.sqrt(squared);
      }
      delta += weights[count];
      delta += weights[count + 1] * (x / resolution.width);
      delta += weights[count + 2] * (y / resolution.width);
      return x + delta;
    };
  }
}

double _square(double value) => value * value;
