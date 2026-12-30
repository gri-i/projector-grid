import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_theme.dart';
import '../../../domain/christie_twist_document.dart';

/// One projector tile placed on the shared multi-projector Christie wall canvas.
class ChristieWallTile {
  const ChristieWallTile({
    required this.index,
    required this.id,
    required this.label,
    required this.grid,
    required this.col,
    required this.row,
    required this.online,
    this.dirty = false,
  });

  final int index;
  final String id;
  final String label;
  final ChristieTwistGrid grid;
  final int col;
  final int row;
  final bool online;
  final bool dirty;
}

/// Computed wall-coordinate placement for each tile in a multi-projector rig.
class _WallLayout {
  _WallLayout(this.origins, this.totalBounds);

  final List<Offset> origins;
  final Rect totalBounds;

  static _WallLayout compute(
    List<ChristieWallTile> tiles, {
    required double hOverlapPercent,
    required double vOverlapPercent,
  }) {
    if (tiles.isEmpty) {
      return _WallLayout(const [], const Rect.fromLTWH(0, 0, 1, 1));
    }
    final hFrac = (hOverlapPercent / 100.0).clamp(0.0, 0.45);
    final vFrac = (vOverlapPercent / 100.0).clamp(0.0, 0.45);

    var maxCol = 0;
    var maxRow = 0;
    for (final t in tiles) {
      if (t.col > maxCol) maxCol = t.col;
      if (t.row > maxRow) maxRow = t.row;
    }

    final colWidths = List<double>.filled(maxCol + 1, 0);
    final rowHeights = List<double>.filled(maxRow + 1, 0);
    for (final t in tiles) {
      colWidths[t.col] = math.max(colWidths[t.col], t.grid.width);
      rowHeights[t.row] = math.max(rowHeights[t.row], t.grid.height);
    }

    final colX = List<double>.filled(maxCol + 1, 0);
    for (var c = 1; c <= maxCol; c++) {
      colX[c] = colX[c - 1] + colWidths[c - 1] * (1.0 - hFrac);
    }
    final rowY = List<double>.filled(maxRow + 1, 0);
    for (var r = 1; r <= maxRow; r++) {
      rowY[r] = rowY[r - 1] + rowHeights[r - 1] * (1.0 - vFrac);
    }

    final origins = <Offset>[];
    var minX = double.infinity;
    var minY = double.infinity;
    var maxX = double.negativeInfinity;
    var maxY = double.negativeInfinity;
    for (final t in tiles) {
      final o = Offset(colX[t.col], rowY[t.row]);
      origins.add(o);
      minX = math.min(minX, o.dx);
      minY = math.min(minY, o.dy);
      maxX = math.max(maxX, o.dx + t.grid.width);
      maxY = math.max(maxY, o.dy + t.grid.height);
    }
    return _WallLayout(
      origins,
      Rect.fromLTRB(
        minX,
        minY,
        math.max(minX + 1, maxX),
        math.max(minY + 1, maxY),
      ),
    );
  }
}

/// Interactive multi-projector wall canvas styled after Christie Twist's shared
/// workspace: every projector sits side-by-side with visible overlap zones so
/// operators can inspect and align seams across the whole wall at once.
class ChristieWallWarpCanvas extends StatefulWidget {
  const ChristieWallWarpCanvas({
    super.key,
    required this.tiles,
    required this.activeTileIndex,
    required this.selectedPoints,
    required this.hOverlapPercent,
    required this.vOverlapPercent,
    required this.focusActiveTile,
    required this.zoom,
    required this.pan,
    required this.onActiveTileChanged,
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
    required this.onToggleFocusActive,
    this.focusNode,
    this.enabled = true,
  });

  final List<ChristieWallTile> tiles;
  final int activeTileIndex;
  final Set<int> selectedPoints;
  final double hOverlapPercent;
  final double vOverlapPercent;
  final bool focusActiveTile;
  final double zoom;
  final Offset pan;
  final ValueChanged<int> onActiveTileChanged;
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
  final VoidCallback onToggleFocusActive;
  final FocusNode? focusNode;
  final bool enabled;

  static const double minZoom = 0.5;
  static const double maxZoom = 12.0;

  @override
  State<ChristieWallWarpCanvas> createState() => _ChristieWallWarpCanvasState();
}

enum _WallDragMode { none, movePoints, marquee, pan }

class _TileCacheEntry {
  _TileCacheEntry(this.grid, this.mapper, this.folds);
  final ChristieTwistGrid grid;
  final Offset Function(Offset) mapper;
  final List<({int col, int row})> folds;
}

class _ChristieWallWarpCanvasState extends State<ChristieWallWarpCanvas> {
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  bool get _ownsFocus => widget.focusNode == null;

  int? _hoveredTile;
  int? _hoveredPoint;
  _WallDragMode _dragMode = _WallDragMode.none;
  Offset? _lastLocal;
  Offset? _marqueeStart;
  Offset? _marqueeEnd;
  Set<int> _marqueeBase = const {};
  Size _viewport = Size.zero;

  final Map<int, _TileCacheEntry> _cache = {};

  @override
  void dispose() {
    if (_ownsFocus) _focus.dispose();
    super.dispose();
  }

  _TileCacheEntry _cacheFor(int tileIdx, ChristieTwistGrid grid) {
    final existing = _cache[tileIdx];
    if (existing != null && identical(existing.grid, grid)) return existing;
    final created = _TileCacheEntry(
      grid,
      grid.buildSurfaceMapper(),
      grid.foldedCells(),
    );
    _cache[tileIdx] = created;
    return created;
  }

  _WallLayout _layout() => _WallLayout.compute(
    widget.tiles,
    hOverlapPercent: widget.hOverlapPercent,
    vOverlapPercent: widget.vOverlapPercent,
  );

  _WallProjection _projection(Size size, _WallLayout layout) {
    const pad = 32.0;
    final availW = math.max(1.0, size.width - pad * 2);
    final availH = math.max(1.0, size.height - pad * 2);
    final Rect targetBounds;
    if (widget.focusActiveTile &&
        widget.activeTileIndex >= 0 &&
        widget.activeTileIndex < widget.tiles.length) {
      final tile = widget.tiles[widget.activeTileIndex];
      final o = layout.origins[widget.activeTileIndex];
      targetBounds = Rect.fromLTWH(
        o.dx,
        o.dy,
        tile.grid.width,
        tile.grid.height,
      );
    } else {
      targetBounds = layout.totalBounds;
    }
    final baseScale = math.min(
      availW / targetBounds.width,
      availH / targetBounds.height,
    );
    final scale = baseScale * widget.zoom;
    final drawW = targetBounds.width * scale;
    final drawH = targetBounds.height * scale;
    final origin = Offset(
      (size.width - drawW) / 2 - targetBounds.left * scale + widget.pan.dx,
      (size.height - drawH) / 2 - targetBounds.top * scale + widget.pan.dy,
    );
    return _WallProjection(scale: scale, origin: origin);
  }

  /// Checks active tile points first (higher priority in overlap zones), then
  /// neighbor tile points so clicking a neighbor's knot switches & grabs it.
  ({int tileIndex, int pointIndex})? _hitPoint(
    Offset local,
    _WallLayout layout,
    _WallProjection proj,
  ) {
    ({int tileIndex, int pointIndex})? testTile(int idx) {
      final tile = widget.tiles[idx];
      final tileOrigin = layout.origins[idx];
      final cellSpacing = math.min(
        tile.grid.width * proj.scale / (tile.grid.columns - 1),
        tile.grid.height * proj.scale / (tile.grid.rows - 1),
      );
      final hitRadius = math.min(13.0, math.max(5.5, cellSpacing * 0.48));
      int? best;
      var bestDist = hitRadius;
      for (var i = 0; i < tile.grid.points.length; i++) {
        final screen = proj.toScreen(tileOrigin + tile.grid.points[i]);
        final d = (screen - local).distance;
        if (d <= bestDist) {
          bestDist = d;
          best = i;
        }
      }
      return best != null ? (tileIndex: idx, pointIndex: best) : null;
    }

    if (widget.activeTileIndex >= 0 &&
        widget.activeTileIndex < widget.tiles.length) {
      final activeHit = testTile(widget.activeTileIndex);
      if (activeHit != null) return activeHit;
    }
    for (var idx = 0; idx < widget.tiles.length; idx++) {
      if (idx == widget.activeTileIndex) continue;
      final hit = testTile(idx);
      if (hit != null) return hit;
    }
    return null;
  }

  int? _hitTileRect(Offset local, _WallLayout layout, _WallProjection proj) {
    final wallPt = proj.toWall(local);
    // Prefer inactive tiles only if active tile doesn't contain the click
    if (widget.activeTileIndex >= 0 &&
        widget.activeTileIndex < widget.tiles.length) {
      final t = widget.tiles[widget.activeTileIndex];
      final o = layout.origins[widget.activeTileIndex];
      if (Rect.fromLTWH(
        o.dx,
        o.dy,
        t.grid.width,
        t.grid.height,
      ).contains(wallPt)) {
        return widget.activeTileIndex;
      }
    }
    for (var i = 0; i < widget.tiles.length; i++) {
      final t = widget.tiles[i];
      final o = layout.origins[i];
      if (Rect.fromLTWH(
        o.dx,
        o.dy,
        t.grid.width,
        t.grid.height,
      ).contains(wallPt)) {
        return i;
      }
    }
    return null;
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
    if (!widget.enabled || _viewport.isEmpty || widget.tiles.isEmpty) return;
    _focus.requestFocus();
    final layout = _layout();
    final proj = _projection(_viewport, layout);

    if (event.buttons == kMiddleMouseButton ||
        (event.buttons == kPrimaryMouseButton && _isSpacePressed)) {
      setState(() {
        _dragMode = _WallDragMode.pan;
        _lastLocal = event.localPosition;
      });
      return;
    }

    if (event.buttons != kPrimaryMouseButton) return;
    final hit = _hitPoint(event.localPosition, layout, proj);
    final mod = _isModifierPressed;

    if (hit != null) {
      if (hit.tileIndex != widget.activeTileIndex) {
        widget.onActiveTileChanged(hit.tileIndex);
        widget.onSelectionChanged({hit.pointIndex});
      } else if (mod) {
        final next = Set<int>.of(widget.selectedPoints);
        if (!next.remove(hit.pointIndex)) next.add(hit.pointIndex);
        widget.onSelectionChanged(next);
        if (!next.contains(hit.pointIndex)) return;
      } else if (!widget.selectedPoints.contains(hit.pointIndex)) {
        widget.onSelectionChanged({hit.pointIndex});
      }
      widget.onDragStart();
      setState(() {
        _dragMode = _WallDragMode.movePoints;
        _lastLocal = event.localPosition;
      });
      return;
    }

    // Clicked empty area: if inside another projector tile, switch active tile.
    final tileHit = _hitTileRect(event.localPosition, layout, proj);
    if (tileHit != null && tileHit != widget.activeTileIndex) {
      widget.onActiveTileChanged(tileHit);
      return;
    }

    _marqueeBase = mod ? Set<int>.of(widget.selectedPoints) : const {};
    if (!mod && widget.selectedPoints.isNotEmpty) {
      widget.onSelectionChanged(const {});
    }
    setState(() {
      _dragMode = _WallDragMode.marquee;
      _marqueeStart = event.localPosition;
      _marqueeEnd = event.localPosition;
    });
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!widget.enabled ||
        _dragMode == _WallDragMode.none ||
        _viewport.isEmpty ||
        widget.tiles.isEmpty) {
      return;
    }
    final layout = _layout();
    final proj = _projection(_viewport, layout);
    switch (_dragMode) {
      case _WallDragMode.none:
        return;
      case _WallDragMode.pan:
        final delta = event.localPosition - (_lastLocal ?? event.localPosition);
        _lastLocal = event.localPosition;
        widget.onZoomPanChanged(widget.zoom, widget.pan + delta);
      case _WallDragMode.movePoints:
        final screenDelta =
            event.localPosition - (_lastLocal ?? event.localPosition);
        _lastLocal = event.localPosition;
        final pxDelta = Offset(
          screenDelta.dx / proj.scale,
          screenDelta.dy / proj.scale,
        );
        if (pxDelta != Offset.zero) widget.onDragDelta(pxDelta);
      case _WallDragMode.marquee:
        setState(() => _marqueeEnd = event.localPosition);
        final rect = Rect.fromPoints(_marqueeStart!, _marqueeEnd!);
        final active = widget.tiles[widget.activeTileIndex];
        final tileOrigin = layout.origins[widget.activeTileIndex];
        final next = Set<int>.of(_marqueeBase);
        for (var i = 0; i < active.grid.points.length; i++) {
          if (rect.contains(
            proj.toScreen(tileOrigin + active.grid.points[i]),
          )) {
            next.add(i);
          }
        }
        widget.onSelectionChanged(next);
    }
  }

  void _onPointerUpOrCancel() {
    if (_dragMode == _WallDragMode.movePoints) {
      widget.onDragEnd();
    }
    if (_dragMode != _WallDragMode.none) {
      setState(() {
        _dragMode = _WallDragMode.none;
        _lastLocal = null;
        _marqueeStart = null;
        _marqueeEnd = null;
      });
    }
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (!widget.enabled ||
        event is! PointerScrollEvent ||
        _viewport.isEmpty ||
        widget.tiles.isEmpty) {
      return;
    }
    final factor = event.scrollDelta.dy < 0 ? 1.15 : (1 / 1.15);
    final nextZoom = (widget.zoom * factor).clamp(
      ChristieWallWarpCanvas.minZoom,
      ChristieWallWarpCanvas.maxZoom,
    );
    if (nextZoom == widget.zoom) return;
    final layout = _layout();
    final oldProj = _projection(_viewport, layout);
    final wallPt = oldProj.toWall(event.localPosition);
    final newScale = oldProj.scale * (nextZoom / widget.zoom);

    final Rect targetBounds;
    if (widget.focusActiveTile &&
        widget.activeTileIndex >= 0 &&
        widget.activeTileIndex < widget.tiles.length) {
      final tile = widget.tiles[widget.activeTileIndex];
      final o = layout.origins[widget.activeTileIndex];
      targetBounds = Rect.fromLTWH(
        o.dx,
        o.dy,
        tile.grid.width,
        tile.grid.height,
      );
    } else {
      targetBounds = layout.totalBounds;
    }
    final baseOriginX =
        (_viewport.width - targetBounds.width * newScale) / 2 -
        targetBounds.left * newScale;
    final baseOriginY =
        (_viewport.height - targetBounds.height * newScale) / 2 -
        targetBounds.top * newScale;
    final targetOrigin = event.localPosition - wallPt * newScale;
    final nextPan = Offset(
      targetOrigin.dx - baseOriginX,
      targetOrigin.dy - baseOriginY,
    );
    widget.onZoomPanChanged(nextZoom, nextZoom <= 1.0 ? Offset.zero : nextPan);
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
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
    if (key == LogicalKeyboardKey.tab && widget.tiles.length > 1) {
      final delta = shift ? -1 : 1;
      final next = (widget.activeTileIndex + delta) % widget.tiles.length;
      widget.onActiveTileChanged(next < 0 ? next + widget.tiles.length : next);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF && !mod) {
      widget.onToggleFocusActive();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      widget.onFit();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && widget.selectedPoints.isNotEmpty) {
      widget.onClearSelection();
      return KeyEventResult.handled;
    }

    if (widget.selectedPoints.isEmpty) return KeyEventResult.ignored;
    final step = alt ? 0.1 : (shift ? 10.0 : 1.0);
    if (key == LogicalKeyboardKey.arrowLeft) {
      widget.onNudge(Offset(-step, 0));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      widget.onNudge(Offset(step, 0));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      widget.onNudge(Offset(0, -step));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      widget.onNudge(Offset(0, step));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final layout = _layout();
    final caches = [
      for (var i = 0; i < widget.tiles.length; i++)
        _cacheFor(i, widget.tiles[i].grid),
    ];

    final cursor = switch (_dragMode) {
      _WallDragMode.pan => SystemMouseCursors.grabbing,
      _WallDragMode.movePoints => SystemMouseCursors.grabbing,
      _WallDragMode.marquee => SystemMouseCursors.precise,
      _WallDragMode.none =>
        _hoveredPoint != null
            ? SystemMouseCursors.grab
            : SystemMouseCursors.basic,
    };

    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKeyEvent,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _viewport = constraints.biggest;
          final proj = _projection(_viewport, layout);
          return MouseRegion(
            cursor: cursor,
            onHover: (event) {
              if (_dragMode != _WallDragMode.none) return;
              final hit = _hitPoint(event.localPosition, layout, proj);
              if (hit?.tileIndex != _hoveredTile ||
                  hit?.pointIndex != _hoveredPoint) {
                setState(() {
                  _hoveredTile = hit?.tileIndex;
                  _hoveredPoint = hit?.pointIndex;
                });
              }
            },
            onExit: (_) {
              if (_hoveredTile != null || _hoveredPoint != null) {
                setState(() {
                  _hoveredTile = null;
                  _hoveredPoint = null;
                });
              }
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: (_) => _onPointerUpOrCancel(),
              onPointerCancel: (_) => _onPointerUpOrCancel(),
              onPointerSignal: _onPointerSignal,
              child: CustomPaint(
                size: _viewport,
                painter: _ChristieWallPainter(
                  tiles: widget.tiles,
                  caches: caches,
                  layout: layout,
                  projection: proj,
                  activeTileIndex: widget.activeTileIndex,
                  selectedPoints: widget.selectedPoints,
                  hoveredTile: _hoveredTile,
                  hoveredPoint: _hoveredPoint,
                  marquee: (_marqueeStart != null && _marqueeEnd != null)
                      ? Rect.fromPoints(_marqueeStart!, _marqueeEnd!)
                      : null,
                  primaryColor: cs.primary,
                  warningColor: sc.warning,
                  successColor: sc.success,
                  errorColor: cs.error,
                  surfaceColor: cs.surface,
                  onSurfaceColor: cs.onSurface,
                  outlineColor: cs.outlineVariant,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _WallProjection {
  const _WallProjection({required this.scale, required this.origin});

  final double scale;
  final Offset origin;

  Offset toScreen(Offset wallPt) =>
      Offset(origin.dx + wallPt.dx * scale, origin.dy + wallPt.dy * scale);

  Offset toWall(Offset screenPt) => Offset(
    (screenPt.dx - origin.dx) / scale,
    (screenPt.dy - origin.dy) / scale,
  );
}

class _ChristieWallPainter extends CustomPainter {
  _ChristieWallPainter({
    required this.tiles,
    required this.caches,
    required this.layout,
    required this.projection,
    required this.activeTileIndex,
    required this.selectedPoints,
    required this.hoveredTile,
    required this.hoveredPoint,
    required this.marquee,
    required this.primaryColor,
    required this.warningColor,
    required this.successColor,
    required this.errorColor,
    required this.surfaceColor,
    required this.onSurfaceColor,
    required this.outlineColor,
  });

  final List<ChristieWallTile> tiles;
  final List<_TileCacheEntry> caches;
  final _WallLayout layout;
  final _WallProjection projection;
  final int activeTileIndex;
  final Set<int> selectedPoints;
  final int? hoveredTile;
  final int? hoveredPoint;
  final Rect? marquee;
  final Color primaryColor;
  final Color warningColor;
  final Color successColor;
  final Color errorColor;
  final Color surfaceColor;
  final Color onSurfaceColor;
  final Color outlineColor;

  static const _tilePalette = [
    Color(0xFF60A5FA), // blue
    Color(0xFF34D399), // emerald
    Color(0xFFFBBF24), // amber
    Color(0xFFC084FC), // purple
    Color(0xFFFB7185), // rose
    Color(0xFF38BDF8), // sky
  ];

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);

    // 1. Shade overlap zones between neighboring tiles in nominal wall space.
    final overlapPaint = Paint()
      ..color = warningColor.withValues(alpha: 0.11)
      ..style = PaintingStyle.fill;
    final overlapBorder = Paint()
      ..color = warningColor.withValues(alpha: 0.28)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    for (var i = 0; i < tiles.length; i++) {
      final ri = Rect.fromLTWH(
        layout.origins[i].dx,
        layout.origins[i].dy,
        tiles[i].grid.width,
        tiles[i].grid.height,
      );
      for (var j = i + 1; j < tiles.length; j++) {
        final rj = Rect.fromLTWH(
          layout.origins[j].dx,
          layout.origins[j].dy,
          tiles[j].grid.width,
          tiles[j].grid.height,
        );
        final inter = ri.intersect(rj);
        if (inter.width > 1 && inter.height > 1) {
          final sRect = Rect.fromPoints(
            projection.toScreen(inter.topLeft),
            projection.toScreen(inter.bottomRight),
          );
          canvas.drawRect(sRect, overlapPaint);
          canvas.drawRect(sRect, overlapBorder);
        }
      }
    }

    // 2. Paint all inactive neighbor tiles first, then active tile on top.
    for (var i = 0; i < tiles.length; i++) {
      if (i == activeTileIndex) continue;
      _paintTile(canvas, i, isActive: false);
    }
    if (activeTileIndex >= 0 && activeTileIndex < tiles.length) {
      _paintTile(canvas, activeTileIndex, isActive: true);
    }

    // 3. Marquee box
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

  void _paintTile(Canvas canvas, int idx, {required bool isActive}) {
    final tile = tiles[idx];
    final grid = tile.grid;
    final cache = caches[idx];
    final origin = layout.origins[idx];
    final accent = isActive
        ? primaryColor
        : _tilePalette[idx % _tilePalette.length];

    // Nominal tile rect
    final tl = projection.toScreen(origin);
    final br = projection.toScreen(origin + Offset(grid.width, grid.height));
    final nominalRect = Rect.fromPoints(tl, br);
    canvas.drawRect(
      nominalRect,
      Paint()
        ..color = outlineColor.withValues(alpha: isActive ? 0.55 : 0.28)
        ..style = PaintingStyle.stroke
        ..strokeWidth = isActive ? 1.1 : 0.8,
    );

    // Folded cells highlight
    if (cache.folds.isNotEmpty) {
      final foldFill = Paint()
        ..color = errorColor.withValues(alpha: isActive ? 0.25 : 0.14)
        ..style = PaintingStyle.fill;
      final foldBorder = Paint()
        ..color = errorColor.withValues(alpha: isActive ? 0.9 : 0.5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.3;
      for (final cell in cache.folds) {
        final path = Path()
          ..moveTo(
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col, cell.row)],
                )
                .dx,
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col, cell.row)],
                )
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col + 1, cell.row)],
                )
                .dx,
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col + 1, cell.row)],
                )
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(
                  origin +
                      grid.points[grid.indexOf(cell.col + 1, cell.row + 1)],
                )
                .dx,
            projection
                .toScreen(
                  origin +
                      grid.points[grid.indexOf(cell.col + 1, cell.row + 1)],
                )
                .dy,
          )
          ..lineTo(
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col, cell.row + 1)],
                )
                .dx,
            projection
                .toScreen(
                  origin + grid.points[grid.indexOf(cell.col, cell.row + 1)],
                )
                .dy,
          )
          ..close();
        canvas.drawPath(path, foldFill);
        canvas.drawPath(path, foldBorder);
      }
    }

    // Warped mesh lines: straight segments in Linear mode, smooth curves in Bezier mode
    final dense = grid.count > 169;
    final straight = grid.interpolation == ChristieWarpInterpolation.linear;
    final samplesPerSpan = straight
        ? 1
        : (dense ? (isActive ? 3 : 2) : (isActive ? 6 : 4));
    final hSamples = straight
        ? (grid.columns - 1)
        : math.max(12, (grid.columns - 1) * samplesPerSpan);
    final vSamples = straight
        ? (grid.rows - 1)
        : math.max(10, (grid.rows - 1) * samplesPerSpan);

    final meshPaint = Paint()
      ..color = accent.withValues(alpha: isActive ? 0.72 : 0.34)
      ..style = PaintingStyle.stroke
      ..strokeWidth = isActive ? (dense ? 0.9 : 1.3) : 0.9;
    final outerPaint = Paint()
      ..color = accent.withValues(alpha: isActive ? 1.0 : 0.65)
      ..style = PaintingStyle.stroke
      ..strokeWidth = isActive ? 2.0 : 1.3;

    for (var r = 0; r < grid.rows; r++) {
      final y = grid.height * r / (grid.rows - 1);
      final path = Path();
      if (straight) {
        for (var c = 0; c < grid.columns; c++) {
          final pt = projection.toScreen(
            origin + grid.points[grid.indexOf(c, r)],
          );
          if (c == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      } else {
        for (var s = 0; s <= hSamples; s++) {
          final x = grid.width * s / hSamples;
          final pt = projection.toScreen(origin + cache.mapper(Offset(x, y)));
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
          final pt = projection.toScreen(
            origin + grid.points[grid.indexOf(c, r)],
          );
          if (r == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
      } else {
        for (var s = 0; s <= vSamples; s++) {
          final y = grid.height * s / vSamples;
          final pt = projection.toScreen(origin + cache.mapper(Offset(x, y)));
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

    // Displacement vectors for selected points on active tile
    if (isActive) {
      final vectorPaint = Paint()
        ..color = warningColor.withValues(alpha: 0.75)
        ..strokeWidth = 1.1;
      for (final pIdx in selectedPoints) {
        if (pIdx < 0 || pIdx >= grid.points.length) continue;
        final org = projection.toScreen(origin + grid.originAt(pIdx));
        final cur = projection.toScreen(origin + grid.points[pIdx]);
        if ((cur - org).distance > 2) {
          canvas.drawLine(org, cur, vectorPaint);
        }
      }
    }

    // Control points
    final cellSpacing = math.min(
      grid.width * projection.scale / (grid.columns - 1),
      grid.height * projection.scale / (grid.rows - 1),
    );
    final baseDot = (cellSpacing * (isActive ? 0.24 : 0.16)).clamp(
      isActive ? 2.0 : 1.6,
      isActive ? 4.2 : 2.8,
    );
    final cornerDot = (cellSpacing * 0.28).clamp(2.6, isActive ? 5.2 : 3.4);
    final activeDot = (cellSpacing * 0.34).clamp(4.4, 6.4);
    final corners = grid.cornerIndices;

    for (var i = 0; i < grid.points.length; i++) {
      final pt = projection.toScreen(origin + grid.points[i]);
      final isSel = isActive && selectedPoints.contains(i);
      final isHov = hoveredTile == idx && hoveredPoint == i;
      final isCorner = corners.contains(i);
      final moved = grid.deltaAt(i).distance > 0.05;

      // For very dense inactive tiles, only draw corners + hovered point
      if (!isActive && dense && !isCorner && !isHov) continue;

      final radius = isSel
          ? activeDot
          : isHov
          ? math.max(baseDot + 1.4, activeDot - 0.5)
          : (isCorner ? cornerDot : baseDot);

      if (isSel || isHov) {
        canvas.drawCircle(
          pt,
          radius + 3.0,
          Paint()..color = accent.withValues(alpha: isSel ? 0.28 : 0.18),
        );
      }

      canvas.drawCircle(
        pt,
        radius,
        Paint()
          ..color = isSel
              ? accent
              : moved
              ? warningColor.withValues(alpha: isActive ? 1.0 : 0.6)
              : surfaceColor.withValues(alpha: isActive ? 1.0 : 0.75),
      );
      canvas.drawCircle(
        pt,
        radius,
        Paint()
          ..color = isSel
              ? Colors.white
              : accent.withValues(alpha: isActive ? 1.0 : 0.65)
          ..style = PaintingStyle.stroke
          ..strokeWidth = isSel ? 2.0 : (isActive ? 1.2 : 0.9),
      );
    }

    // Tile badge label centered near the top edge of the tile
    if (nominalRect.width >= 56) {
      final tagText = '${idx + 1} · ${tile.label}${tile.dirty ? ' •' : ''}';
      final tp = TextPainter(
        text: TextSpan(
          text: tagText,
          style: TextStyle(
            color: isActive
                ? Colors.white
                : onSurfaceColor.withValues(alpha: 0.78),
            fontSize: 10.5,
            fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(40, nominalRect.width - 20));

      final pillW = tp.width + 18;
      const pillH = 20.0;
      final pillLeft = nominalRect.center.dx - pillW / 2;
      final pillTop = nominalRect.top - pillH - 6;
      final pillRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(pillLeft, pillTop, pillW, pillH),
        const Radius.circular(6),
      );
      canvas.drawRRect(
        pillRect,
        Paint()
          ..color = isActive
              ? accent.withValues(alpha: 0.92)
              : surfaceColor.withValues(alpha: 0.82),
      );
      canvas.drawRRect(
        pillRect,
        Paint()
          ..color = accent.withValues(alpha: isActive ? 1.0 : 0.45)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0,
      );
      // Online status dot inside pill
      canvas.drawCircle(
        Offset(pillLeft + 7, pillTop + pillH / 2),
        3.0,
        Paint()
          ..color = tile.online
              ? (isActive ? Colors.white : successColor)
              : outlineColor,
      );
      tp.paint(
        canvas,
        Offset(pillLeft + 14, pillTop + (pillH - tp.height) / 2),
      );
    }
  }

  @override
  bool shouldRepaint(_ChristieWallPainter oldDelegate) => true;
}
