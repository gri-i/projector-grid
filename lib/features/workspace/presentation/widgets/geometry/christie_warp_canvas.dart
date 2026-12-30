import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_theme.dart';
import '../../../domain/christie_twist_document.dart';

/// Interactive RBF warp canvas for Christie Twist control grids, styled to
/// match Projector Grid 2.2's Free Grid editor.
class ChristieWarpCanvas extends StatefulWidget {
  const ChristieWarpCanvas({
    super.key,
    required this.grid,
    required this.selected,
    required this.zoom,
    required this.pan,
    required this.onZoomPanChanged,
    required this.onSelectionChanged,
    required this.onDragStart,
    required this.onDragDelta,
    required this.onDragEnd,
    required this.onNudge,
    required this.onUndo,
    required this.onRedo,
    required this.onSelectAll,
    required this.onClearSelection,
    required this.onFit,
    this.focusNode,
    this.enabled = true,
  });

  final ChristieTwistGrid grid;
  final Set<int> selected;
  final double zoom;
  final Offset pan;
  final void Function(double zoom, Offset pan) onZoomPanChanged;
  final ValueChanged<Set<int>> onSelectionChanged;
  final VoidCallback onDragStart;
  final ValueChanged<Offset> onDragDelta;
  final VoidCallback onDragEnd;
  final ValueChanged<Offset> onNudge;
  final VoidCallback onUndo;
  final VoidCallback onRedo;
  final VoidCallback onSelectAll;
  final VoidCallback onClearSelection;
  final VoidCallback onFit;
  final FocusNode? focusNode;
  final bool enabled;

  static const double minZoom = 0.5;
  static const double maxZoom = 10.0;

  @override
  State<ChristieWarpCanvas> createState() => _ChristieWarpCanvasState();
}

enum _DragMode { none, movePoints, marquee, pan }

class _ChristieWarpCanvasState extends State<ChristieWarpCanvas> {
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  bool get _ownsFocus => widget.focusNode == null;

  int? _hovered;
  _DragMode _dragMode = _DragMode.none;
  Offset? _lastLocal;
  Offset? _marqueeStart;
  Offset? _marqueeEnd;
  Set<int> _marqueeBase = const {};
  Size _viewport = Size.zero;

  // Cache the RBF evaluator whenever the grid changes so hover/marquee repaints
  // never re-factor the RBF matrix.
  ChristieTwistGrid? _cachedGrid;
  Offset Function(Offset)? _cachedMapper;
  List<({int col, int row})> _cachedFolds = const [];

  @override
  void dispose() {
    if (_ownsFocus) _focus.dispose();
    super.dispose();
  }

  void _ensureCache() {
    if (identical(_cachedGrid, widget.grid)) return;
    _cachedGrid = widget.grid;
    _cachedMapper = widget.grid.buildSurfaceMapper();
    _cachedFolds = widget.grid.foldedCells();
  }

  _CanvasProjection _projection(Size size) {
    const pad = 28.0;
    final availW = math.max(1.0, size.width - pad * 2);
    final availH = math.max(1.0, size.height - pad * 2);
    final baseScale = math.min(
      availW / widget.grid.width,
      availH / widget.grid.height,
    );
    final scale = baseScale * widget.zoom;
    final drawW = widget.grid.width * scale;
    final drawH = widget.grid.height * scale;
    final origin = Offset(
      (size.width - drawW) / 2 + widget.pan.dx,
      (size.height - drawH) / 2 + widget.pan.dy,
    );
    return _CanvasProjection(scale: scale, origin: origin);
  }

  int? _hitPoint(Offset local, _CanvasProjection proj) {
    final cellSpacing = math.min(
      widget.grid.width * proj.scale / (widget.grid.columns - 1),
      widget.grid.height * proj.scale / (widget.grid.rows - 1),
    );
    final hitRadius = math.min(13.0, math.max(5.5, cellSpacing * 0.48));
    int? best;
    var bestDist = hitRadius;
    for (var i = 0; i < widget.grid.points.length; i++) {
      final screen = proj.toScreen(widget.grid.points[i]);
      final d = (screen - local).distance;
      if (d <= bestDist) {
        bestDist = d;
        best = i;
      }
    }
    return best;
  }

  bool get _isModifierPressed {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    return keys.contains(LogicalKeyboardKey.controlLeft) ||
        keys.contains(LogicalKeyboardKey.controlRight) ||
        keys.contains(LogicalKeyboardKey.metaLeft) ||
        keys.contains(LogicalKeyboardKey.metaRight);
  }

  bool get _isShiftPressed {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    return keys.contains(LogicalKeyboardKey.shiftLeft) ||
        keys.contains(LogicalKeyboardKey.shiftRight);
  }

  bool get _isAltPressed {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    return keys.contains(LogicalKeyboardKey.altLeft) ||
        keys.contains(LogicalKeyboardKey.altRight);
  }

  bool get _isSpacePressed => HardwareKeyboard.instance.logicalKeysPressed
      .contains(LogicalKeyboardKey.space);

  void _onPointerDown(PointerDownEvent event) {
    if (!widget.enabled || _viewport.isEmpty) return;
    _focus.requestFocus();
    final proj = _projection(_viewport);

    // Middle mouse button or Space+primary pans the viewport.
    if (event.buttons == kMiddleMouseButton ||
        (event.buttons == kPrimaryMouseButton && _isSpacePressed)) {
      setState(() {
        _dragMode = _DragMode.pan;
        _lastLocal = event.localPosition;
      });
      return;
    }

    if (event.buttons != kPrimaryMouseButton) return;
    final hit = _hitPoint(event.localPosition, proj);
    final mod = _isModifierPressed;

    if (hit != null) {
      if (mod) {
        final next = Set<int>.of(widget.selected);
        if (!next.remove(hit)) next.add(hit);
        widget.onSelectionChanged(next);
        if (!next.contains(hit)) return;
      } else if (!widget.selected.contains(hit)) {
        widget.onSelectionChanged({hit});
      }
      widget.onDragStart();
      setState(() {
        _dragMode = _DragMode.movePoints;
        _lastLocal = event.localPosition;
      });
    } else {
      _marqueeBase = mod ? Set<int>.of(widget.selected) : const {};
      if (!mod && widget.selected.isNotEmpty) {
        widget.onSelectionChanged(const {});
      }
      setState(() {
        _dragMode = _DragMode.marquee;
        _marqueeStart = event.localPosition;
        _marqueeEnd = event.localPosition;
      });
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!widget.enabled || _dragMode == _DragMode.none || _viewport.isEmpty) {
      return;
    }
    final proj = _projection(_viewport);
    switch (_dragMode) {
      case _DragMode.none:
        return;
      case _DragMode.pan:
        final delta = event.localPosition - (_lastLocal ?? event.localPosition);
        _lastLocal = event.localPosition;
        widget.onZoomPanChanged(widget.zoom, widget.pan + delta);
      case _DragMode.movePoints:
        final screenDelta =
            event.localPosition - (_lastLocal ?? event.localPosition);
        _lastLocal = event.localPosition;
        final pxDelta = Offset(
          screenDelta.dx / proj.scale,
          screenDelta.dy / proj.scale,
        );
        if (pxDelta != Offset.zero) widget.onDragDelta(pxDelta);
      case _DragMode.marquee:
        setState(() => _marqueeEnd = event.localPosition);
        final rect = Rect.fromPoints(_marqueeStart!, _marqueeEnd!);
        final next = Set<int>.of(_marqueeBase);
        for (var i = 0; i < widget.grid.points.length; i++) {
          if (rect.contains(proj.toScreen(widget.grid.points[i]))) {
            next.add(i);
          }
        }
        widget.onSelectionChanged(next);
    }
  }

  void _onPointerUpOrCancel() {
    if (_dragMode == _DragMode.movePoints) {
      widget.onDragEnd();
    }
    if (_dragMode != _DragMode.none) {
      setState(() {
        _dragMode = _DragMode.none;
        _lastLocal = null;
        _marqueeStart = null;
        _marqueeEnd = null;
      });
    }
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (!widget.enabled || event is! PointerScrollEvent || _viewport.isEmpty) {
      return;
    }
    final factor = event.scrollDelta.dy < 0 ? 1.15 : (1 / 1.15);
    final nextZoom = (widget.zoom * factor).clamp(
      ChristieWarpCanvas.minZoom,
      ChristieWarpCanvas.maxZoom,
    );
    if (nextZoom == widget.zoom) return;
    // Keep the point under the cursor stationary when zooming.
    final oldProj = _projection(_viewport);
    final worldPt = oldProj.toWorld(event.localPosition);
    final ratio = nextZoom / widget.zoom;
    final newScale = oldProj.scale * ratio;
    final newDrawW = widget.grid.width * newScale;
    final newDrawH = widget.grid.height * newScale;
    final baseCenterOrigin = Offset(
      (_viewport.width - newDrawW) / 2,
      (_viewport.height - newDrawH) / 2,
    );
    final targetOrigin = event.localPosition - worldPt * newScale;
    final nextPan = targetOrigin - baseCenterOrigin;
    widget.onZoomPanChanged(nextZoom, nextZoom <= 1.0 ? Offset.zero : nextPan);
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled || event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final mod = _isModifierPressed;
    final shift = _isShiftPressed;
    final alt = _isAltPressed;

    if (mod && key == LogicalKeyboardKey.keyZ) {
      if (shift) {
        widget.onRedo();
      } else {
        widget.onUndo();
      }
      return KeyEventResult.handled;
    }
    if (mod && key == LogicalKeyboardKey.keyY) {
      widget.onRedo();
      return KeyEventResult.handled;
    }
    if (mod && key == LogicalKeyboardKey.keyA) {
      widget.onSelectAll();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      widget.onFit();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && widget.selected.isNotEmpty) {
      widget.onClearSelection();
      return KeyEventResult.handled;
    }

    if (widget.selected.isNotEmpty) {
      final step = alt ? 0.1 : (shift ? 10.0 : 1.0);
      final delta = switch (key) {
        LogicalKeyboardKey.arrowLeft => Offset(-step, 0),
        LogicalKeyboardKey.arrowRight => Offset(step, 0),
        LogicalKeyboardKey.arrowUp => Offset(0, -step),
        LogicalKeyboardKey.arrowDown => Offset(0, step),
        _ => null,
      };
      if (delta != null) {
        widget.onNudge(delta);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    _ensureCache();
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final cursor = switch (_dragMode) {
      _DragMode.pan => SystemMouseCursors.grabbing,
      _DragMode.movePoints => SystemMouseCursors.grabbing,
      _DragMode.marquee => SystemMouseCursors.precise,
      _DragMode.none =>
        _hovered != null ? SystemMouseCursors.grab : SystemMouseCursors.basic,
    };

    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKeyEvent,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _viewport = constraints.biggest;
          final proj = _projection(_viewport);
          return Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: (_) => _onPointerUpOrCancel(),
            onPointerCancel: (_) => _onPointerUpOrCancel(),
            onPointerSignal: _onPointerSignal,
            child: MouseRegion(
              cursor: cursor,
              onHover: (event) {
                if (_dragMode != _DragMode.none || _viewport.isEmpty) return;
                final hit = _hitPoint(event.localPosition, proj);
                if (hit != _hovered) setState(() => _hovered = hit);
              },
              onExit: (_) {
                if (_hovered != null) setState(() => _hovered = null);
              },
              child: ClipRect(
                child: ColoredBox(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFF0E1014)
                      : cs.surfaceContainerLowest,
                  child: CustomPaint(
                    size: _viewport,
                    painter: _ChristieWarpPainter(
                      grid: widget.grid,
                      mapper: _cachedMapper!,
                      folds: _cachedFolds,
                      projection: proj,
                      selected: widget.selected,
                      hovered: _hovered,
                      marquee: _marqueeStart != null && _marqueeEnd != null
                          ? Rect.fromPoints(_marqueeStart!, _marqueeEnd!)
                          : null,
                      primaryColor: cs.primary,
                      errorColor: cs.error,
                      warningColor: sc.warning,
                      nominalColor: cs.outlineVariant.withValues(alpha: 0.42),
                      warpedMeshColor: cs.primary.withValues(alpha: 0.72),
                      surfaceColor: cs.surface,
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _CanvasProjection {
  const _CanvasProjection({required this.scale, required this.origin});

  final double scale;
  final Offset origin;

  Offset toScreen(Offset px) => origin + px * scale;
  Offset toWorld(Offset screen) => (screen - origin) / scale;
}

class _ChristieWarpPainter extends CustomPainter {
  const _ChristieWarpPainter({
    required this.grid,
    required this.mapper,
    required this.folds,
    required this.projection,
    required this.selected,
    required this.hovered,
    required this.marquee,
    required this.primaryColor,
    required this.errorColor,
    required this.warningColor,
    required this.nominalColor,
    required this.warpedMeshColor,
    required this.surfaceColor,
  });

  final ChristieTwistGrid grid;
  final Offset Function(Offset) mapper;
  final List<({int col, int row})> folds;
  final _CanvasProjection projection;
  final Set<int> selected;
  final int? hovered;
  final Rect? marquee;
  final Color primaryColor;
  final Color errorColor;
  final Color warningColor;
  final Color nominalColor;
  final Color warpedMeshColor;
  final Color surfaceColor;

  @override
  void paint(Canvas canvas, Size size) {
    final tl = projection.toScreen(Offset.zero);
    final br = projection.toScreen(Offset(grid.width, grid.height));
    final panelRect = Rect.fromPoints(tl, br);

    // 1. Nominal projector panel outline + reference grid
    final nominalPaint = Paint()
      ..color = nominalColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawRect(panelRect, nominalPaint);
    for (var r = 1; r < grid.rows - 1; r++) {
      final y = grid.height * r / (grid.rows - 1);
      canvas.drawLine(
        projection.toScreen(Offset(0, y)),
        projection.toScreen(Offset(grid.width, y)),
        nominalPaint,
      );
    }
    for (var c = 1; c < grid.columns - 1; c++) {
      final x = grid.width * c / (grid.columns - 1);
      canvas.drawLine(
        projection.toScreen(Offset(x, 0)),
        projection.toScreen(Offset(x, grid.height)),
        nominalPaint,
      );
    }

    // 2. Highlight folded cells if any
    if (folds.isNotEmpty) {
      final foldFill = Paint()
        ..color = errorColor.withValues(alpha: 0.25)
        ..style = PaintingStyle.fill;
      final foldBorder = Paint()
        ..color = errorColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5;
      for (final cell in folds) {
        final path = Path()
          ..moveTo(
            projection
                .toScreen(grid.points[grid.indexOf(cell.col, cell.row)])
                .dx,
            projection
                .toScreen(grid.points[grid.indexOf(cell.col, cell.row)])
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(grid.points[grid.indexOf(cell.col + 1, cell.row)])
                .dx,
            projection
                .toScreen(grid.points[grid.indexOf(cell.col + 1, cell.row)])
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(grid.points[grid.indexOf(cell.col + 1, cell.row + 1)])
                .dx,
            projection
                .toScreen(grid.points[grid.indexOf(cell.col + 1, cell.row + 1)])
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(grid.points[grid.indexOf(cell.col, cell.row + 1)])
                .dx,
            projection
                .toScreen(grid.points[grid.indexOf(cell.col, cell.row + 1)])
                .dy,
          )
          ..close();
        canvas.drawPath(path, foldFill);
        canvas.drawPath(path, foldBorder);
      }
    }

    // 3. Warped mesh: straight segments in Linear mode, smooth curves in Bezier mode
    final dense = grid.count > 169;
    final straight = grid.interpolation == ChristieWarpInterpolation.linear;
    final samplesPerSpan = straight ? 1 : (dense ? 3 : 8);
    final hSamples = straight
        ? (grid.columns - 1)
        : math.max(16, (grid.columns - 1) * samplesPerSpan);
    final vSamples = straight
        ? (grid.rows - 1)
        : math.max(12, (grid.rows - 1) * samplesPerSpan);
    final meshPaint = Paint()
      ..color = warpedMeshColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = dense ? 0.9 : 1.35;
    final outerPaint = Paint()
      ..color = primaryColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.9;

    for (var r = 0; r < grid.rows; r++) {
      final y = grid.height * r / (grid.rows - 1);
      final path = Path();
      if (straight) {
        for (var c = 0; c < grid.columns; c++) {
          final pt = projection.toScreen(grid.points[grid.indexOf(c, r)]);
          if (c == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      } else {
        for (var s = 0; s <= hSamples; s++) {
          final x = grid.width * s / hSamples;
          final pt = projection.toScreen(mapper(Offset(x, y)));
          if (s == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      }
      canvas.drawPath(
        path,
        (r == 0 || r == grid.rows - 1) ? outerPaint : meshPaint,
      );
    }

    for (var c = 0; c < grid.columns; c++) {
      final x = grid.width * c / (grid.columns - 1);
      final path = Path();
      if (straight) {
        for (var r = 0; r < grid.rows; r++) {
          final pt = projection.toScreen(grid.points[grid.indexOf(c, r)]);
          if (r == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      } else {
        for (var s = 0; s <= vSamples; s++) {
          final y = grid.height * s / vSamples;
          final pt = projection.toScreen(mapper(Offset(x, y)));
          if (s == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      }
      canvas.drawPath(
        path,
        (c == 0 || c == grid.columns - 1) ? outerPaint : meshPaint,
      );
    }

    // 4. Displacement vectors for selected points (origin -> warped)
    final vectorPaint = Paint()
      ..color = warningColor.withValues(alpha: 0.75)
      ..strokeWidth = 1.1;
    for (final idx in selected) {
      if (idx < 0 || idx >= grid.points.length) continue;
      final org = projection.toScreen(grid.originAt(idx));
      final cur = projection.toScreen(grid.points[idx]);
      if ((cur - org).distance > 2) {
        canvas.drawLine(org, cur, vectorPaint);
      }
    }

    // 5. Control points (auto-scale handle size smoothly for dense grids up to 33x33)
    final cellSpacing = math.min(
      grid.width * projection.scale / (grid.columns - 1),
      grid.height * projection.scale / (grid.rows - 1),
    );
    final baseDot = (cellSpacing * 0.24).clamp(2.0, 4.2);
    final cornerDot = (cellSpacing * 0.28).clamp(2.8, 5.2);
    final activeDot = (cellSpacing * 0.34).clamp(4.5, 6.5);
    final baseStroke = cellSpacing < 14 ? 0.9 : 1.4;

    final corners = grid.cornerIndices;
    for (var i = 0; i < grid.points.length; i++) {
      final pt = projection.toScreen(grid.points[i]);
      final isSel = selected.contains(i);
      final isHov = hovered == i;
      final isCorner = corners.contains(i);
      final moved = grid.deltaAt(i).distance > 0.05;
      final radius = isSel
          ? activeDot
          : isHov
          ? math.max(baseDot + 1.2, activeDot - 0.5)
          : (isCorner ? cornerDot : baseDot);

      if (isSel || isHov) {
        canvas.drawCircle(
          pt,
          radius + 3.0,
          Paint()..color = primaryColor.withValues(alpha: isSel ? 0.28 : 0.16),
        );
      }

      canvas.drawCircle(
        pt,
        radius,
        Paint()
          ..color = isSel
              ? primaryColor
              : moved
              ? warningColor
              : surfaceColor,
      );
      canvas.drawCircle(
        pt,
        radius,
        Paint()
          ..color = isSel ? Colors.white : primaryColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = isSel ? 2.0 : baseStroke,
      );
    }

    // 6. Marquee box
    if (marquee != null) {
      canvas.drawRect(
        marquee!,
        Paint()..color = primaryColor.withValues(alpha: 0.14),
      );
      canvas.drawRect(
        marquee!,
        Paint()
          ..color = primaryColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    }
  }

  @override
  bool shouldRepaint(_ChristieWarpPainter oldDelegate) => true;
}
