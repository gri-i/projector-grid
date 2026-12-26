import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xml/xml.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_node.dart';
import '../../domain/twist_warp_preview.dart';
import '../providers/project_provider.dart';
import '../providers/workspace_provider.dart';
import 'common/dialog_parts.dart';
import 'common/ring_focus.dart';
import 'dialog_title_bar.dart';

class TwistEditorDialog extends ConsumerStatefulWidget {
  const TwistEditorDialog({super.key, required this.node});

  final ProjectorNode node;

  @override
  ConsumerState<TwistEditorDialog> createState() => _TwistEditorDialogState();
}

class _TwistEditorDialogState extends ConsumerState<TwistEditorDialog> {
  XmlDocument? _document;
  String? _source;
  String? _message;
  List<XmlElement> _elements = [];
  List<Offset> _points = [];
  List<Offset> _original = [];
  late int _rows, _columns;
  late Size _resolution;
  TwistWarpPreview? _preview;
  int? _selected;
  bool _busy = false;
  int? _liveSlot;
  bool _liveSending = false;
  double? _pendingX;
  double _liveDragX = 0;
  Timer? _liveTimer;

  bool get _supportsLive {
    if (_source == null ||
        _resolution != const Size(4096, 2160) ||
        _rows != 3 ||
        _columns != 3) {
      return false;
    }
    if (_points[0].dy != 0 || _points[0].dx < 0 || _points[0].dx > 1) {
      return false;
    }
    for (var i = 1; i < _points.length; i++) {
      if (_points[i] != Offset((i % 3) * 2048.0, (i ~/ 3) * 1080.0)) {
        return false;
      }
    }
    final options = _document!.descendants.whereType<XmlElement>();
    return options.any(
          (item) =>
              item.name.local == 'Tiling' &&
              item.getAttribute('enabled') == 'false' &&
              item.getAttribute('applyWarpShift') == 'false',
        ) &&
        options.any(
          (item) =>
              item.name.local == 'GainCorrection' &&
              item.getAttribute('value') == 'false',
        );
  }

  Future<void> _startLive() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final slots = await ref
          .read(workspaceProvider.notifier)
          .freeChristieWarpSlots(widget.node, live: true);
      if (!mounted) return;
      if (slots.isEmpty) {
        setState(() => _message = 'No slot is available for Live Warp.');
        return;
      }
      final slot = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Start Live Warp'),
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '${widget.node.name} · ${widget.node.ipAddress}\n'
                'Live editing will update the selected slot as you move the top-left corner.',
              ),
            ),
            for (final slot in slots)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, slot),
                child: Text('Use slot $slot'),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      );
      if (!mounted || slot == null) return;
      setState(() {
        _liveSlot = slot;
        _selected = 0;
        _message = 'Live Warp · slot $slot';
      });
      _queueLive(_points.first.dx);
    } on StateError catch (error) {
      if (mounted) setState(() => _message = error.message);
    } catch (_) {
      if (mounted) setState(() => _message = 'Could not start Live Warp.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _stopLive([String? message]) {
    _liveTimer?.cancel();
    _liveTimer = null;
    _pendingX = null;
    setState(() {
      _liveSlot = null;
      _message =
          message ??
          'Live updates stopped. The last confirmed map stays applied.';
    });
  }

  void _setLiveX(double value) {
    final x = (value.clamp(0, 1) * 100).round() / 100;
    if (_points.first.dx == x) return;
    setState(() => _points[0] = Offset(x, 0));
    _queueLive(x);
  }

  void _queueLive(double x) {
    _pendingX = x;
    if (_liveSending || _liveTimer != null) return;
    _liveTimer = Timer(const Duration(milliseconds: 80), () {
      _liveTimer = null;
      unawaited(_sendLive());
    });
  }

  Future<void> _sendLive() async {
    final slot = _liveSlot;
    final x = _pendingX;
    if (!mounted || slot == null || x == null) return;
    _pendingX = null;
    final api = ref.read(workspaceProvider.notifier);
    setState(() => _liveSending = true);
    final watch = Stopwatch()..start();
    try {
      final map = await compute(ChristieWarpMap.buildLiveCorner, x);
      if (!mounted || _liveSlot != slot) return;
      await api.applyChristieWarpMap(
        widget.node,
        map,
        slot,
        ChristieWarpMap.liveName,
        live: true,
      );
      if (mounted && _liveSlot == slot) {
        setState(
          () => _message =
              'Slot $slot · X ${x.toStringAsFixed(2)} px · ${watch.elapsedMilliseconds} ms to confirmation',
        );
      }
    } on StateError catch (error) {
      if (mounted && _liveSlot == slot) _stopLive(error.message);
    } on FormatException catch (error) {
      if (mounted && _liveSlot == slot) _stopLive(error.message);
    } catch (_) {
      if (mounted && _liveSlot == slot) {
        _stopLive('Live Warp update failed. Check Twist maps.');
      }
    } finally {
      if (mounted) {
        setState(() => _liveSending = false);
        final next = _pendingX;
        if (_liveSlot != null && next != null) _queueLive(next);
      }
    }
  }

  @override
  void dispose() {
    _liveTimer?.cancel();
    super.dispose();
  }

  Future<void> _open() async {
    setState(() => _busy = true);
    try {
      final path = await ref.read(projectOpenDialogProvider)(
        title: 'Open Christie Twist Project',
        filterLabel: 'Christie Twist',
        extension: 'twistx',
      );
      if (path == null || !mounted) return;
      final file = File(path);
      if (await file.length() > 8 * 1024 * 1024) {
        throw const FormatException('File is too large');
      }
      final document = XmlDocument.parse(await file.readAsString());
      if (document.rootElement.name.local != 'TwistConfiguration') {
        throw const FormatException('Expected a Twist project');
      }
      final grid = document.descendants
          .whereType<XmlElement>()
          .where((element) => element.name.local == 'RadialBasisFunction')
          .single;
      final rows = int.parse(grid.getAttribute('rows')!);
      final columns = int.parse(grid.getAttribute('cols')!);
      final width = double.parse(grid.getAttribute('width')!);
      final height = double.parse(grid.getAttribute('height')!);
      final elements = grid.childElements
          .where((element) => element.name.local == 'point')
          .toList();
      if (rows < 2 ||
          columns < 2 ||
          rows > 33 ||
          columns > 33 ||
          elements.length != rows * columns ||
          !width.isFinite ||
          !height.isFinite ||
          width <= 0 ||
          height <= 0) {
        throw const FormatException('Invalid grid dimensions');
      }
      final points = <Offset>[];
      for (var index = 0; index < elements.length; index++) {
        final element = elements[index];
        final x = double.parse(element.getAttribute('x')!);
        final y = double.parse(element.getAttribute('y')!);
        final originalX = double.parse(element.getAttribute('orgX')!);
        final originalY = double.parse(element.getAttribute('orgY')!);
        if (!x.isFinite ||
            !y.isFinite ||
            (originalX - width * (index % columns) / (columns - 1)).abs() >
                0.01 ||
            (originalY - height * (index ~/ columns) / (rows - 1)).abs() >
                0.01 ||
            !originalX.isFinite ||
            !originalY.isFinite) {
          throw const FormatException('Expected a regular control grid');
        }
        points.add(Offset(x, y));
      }
      final resolution = Size(width, height);
      final preview = points.length <= 81
          ? TwistWarpPreview(resolution, rows, columns)
          : null;
      if (!mounted) return;
      setState(() {
        _document = document;
        _source = path;
        _rows = rows;
        _columns = columns;
        _resolution = resolution;
        _preview = preview;
        _elements = elements;
        _original = List.of(points);
        _points = points;
        _selected = null;
        _message = null;
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = 'Could not open this file. Select a Twist project with one regular grid.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      final source = _source!;
      final name = projectFileName(source)
          .replaceFirst(RegExp(r'\.twistx$', caseSensitive: false), '');
      final chosen = await ref.read(projectSaveDialogProvider)(
        title: 'Save Christie Twist Project',
        defaultName: '$name-edited',
        filterLabel: 'Christie Twist',
        extension: 'twistx',
      );
      if (chosen == null || !mounted) return;
      final path = chosen.toLowerCase().endsWith('.twistx')
          ? chosen
          : '$chosen.twistx';
      final output = File(path);
      if (await output.exists() &&
          await FileSystemEntity.identical(source, path)) {
        if (mounted) {
          setState(
            () => _message =
                'Choose a different file name to preserve the original.',
          );
        }
        return;
      }
      for (var index = 0; index < _points.length; index++) {
        final point = _points[index];
        _elements[index].setAttribute('x', point.dx.toString());
        _elements[index].setAttribute('y', point.dy.toString());
      }
      await output.writeAsString(_document!.toXmlString(), flush: true);
      if (mounted) {
        setState(
          () => _message =
              'Saved ${projectFileName(path)}. Open it in Christie Twist to apply.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'Could not save the Twist project.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyWarpFile() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final path = await ref.read(projectOpenDialogProvider)(
        title: 'Open Christie Warp Map',
        filterLabel: 'Christie Warp Map',
        extension: 'c4tw',
      );
      if (path == null || !mounted) return;
      final file = await File(path).open();
      final Uint8List bytes;
      try {
        bytes = await file.read(ChristieWarpMap.maxBytes + 1);
      } finally {
        await file.close();
      }
      final map = await compute(ChristieWarpMap.parse, bytes);
      if (!mounted) return;
      final api = ref.read(workspaceProvider.notifier);
      final slots = await api.freeChristieWarpSlots(widget.node);
      if (!mounted) return;
      if (slots.isEmpty) {
        setState(() => _message = 'This projector has no free Warp slots.');
        return;
      }
      final name = projectFileName(path)
          .replaceFirst(RegExp(r'\.c4tw$', caseSensitive: false), '');
      final slot = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Save and activate Warp'),
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '$name\n${widget.node.name} · ${widget.node.ipAddress}\n'
                'The projector will activate this map when it saves it.',
              ),
            ),
            for (final slot in slots)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, slot),
                child: Text('Apply to slot $slot'),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      );
      if (slot == null || !mounted) return;
      final watch = Stopwatch()..start();
      await api.applyChristieWarpMap(widget.node, map, slot, name);
      if (mounted) {
        setState(
          () => _message =
              'Slot $slot is active · ${watch.elapsedMilliseconds} ms to confirmation.',
        );
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } on StateError catch (error) {
      if (mounted) setState(() => _message = error.message);
    } on HttpException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'Could not load or send the warp map.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _canvas() => LayoutBuilder(
    builder: (context, constraints) {
      final scale = math.min(
        (constraints.maxWidth - 40) / _resolution.width,
        (constraints.maxHeight - 40) / _resolution.height,
      );
      if (scale <= 0) return const SizedBox.shrink();
      final offset = Offset(
        (constraints.maxWidth - _resolution.width * scale) / 2,
        (constraints.maxHeight - _resolution.height * scale) / 2,
      );
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanDown: _busy
            ? null
            : (event) {
                var distance = 18.0;
                int? closest;
                for (var index = 0; index < _points.length; index++) {
                  final delta =
                      (_points[index] * scale + offset - event.localPosition)
                          .distance;
                  if (delta < distance) {
                    closest = index;
                    distance = delta;
                  }
                }
                if (_liveSlot != null) {
                  _liveDragX = _points.first.dx;
                  closest = closest == 0 ? 0 : null;
                }
                setState(() => _selected = closest);
              },
        onPanUpdate: _busy
            ? null
            : (event) {
                final index = _selected;
                if (index == null) return;
                if (_liveSlot != null) {
                  _liveDragX = (_liveDragX + event.delta.dx / 100).clamp(0, 1);
                  _setLiveX(_liveDragX);
                  return;
                }
                final point = _points[index] + event.delta / scale;
                setState(
                  () => _points[index] = Offset(
                    point.dx.clamp(0, _resolution.width).toDouble(),
                    point.dy.clamp(0, _resolution.height).toDouble(),
                  ),
                );
              },
        child: CustomPaint(
          size: Size.infinite,
          painter: _GridPainter(
            List.of(_points),
            _rows,
            _columns,
            _selected,
            offset,
            scale,
            _resolution,
            _preview,
            Theme.of(context).colorScheme,
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final selected = _selected == null ? null : _points[_selected!];
    final t = AppText.of(context);
    return PopScope(
      canPop: !_busy && !_liveSending,
      child: Dialog(
        clipBehavior: Clip.antiAlias,
        backgroundColor: DialogSurfaces.of(context).body,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820, maxHeight: 640),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DialogTitleBar(
                icon: Icons.grid_4x4,
                title: 'Twist Grid Editor',
                projectorId: widget.node.id,
                closeEnabled: !_busy && !_liveSending,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
                  child: DialogCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10,
                      children: [
                        if (_source == null)
                          Expanded(
                            child: Center(
                              child: Text(
                                'Open a .twistx project to edit its control points.',
                                style: t.description,
                              ),
                            ),
                          )
                        else ...[
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  projectFileName(_source!),
                                  style: t.cardTitle,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text('$_columns × $_rows', style: t.monoSmall),
                            ],
                          ),
                          Expanded(child: _canvas()),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _liveSlot != null
                                      ? 'Live top-left X · ${_points.first.dx.toStringAsFixed(2)} px'
                                      : selected == null
                                      ? 'Drag a point to move it.'
                                      : 'X ${selected.dx.toStringAsFixed(2)}   Y ${selected.dy.toStringAsFixed(2)}',
                                  style: selected == null && _liveSlot == null
                                      ? t.description
                                      : t.monoSmall,
                                ),
                              ),
                              if (_preview == null)
                                Text(
                                  'Large grid: straight-line preview.',
                                  style: t.caption,
                                ),
                            ],
                          ),
                          if (_liveSlot != null)
                            Slider(
                              value: _points.first.dx,
                              divisions: 100,
                              label: '${_points.first.dx.toStringAsFixed(2)} px',
                              onChanged: _setLiveX,
                            )
                          else if (!_supportsLive)
                            Text(
                              'Live Warp supports a 4096 × 2160 grid with only the top-left X at 0–1 px.',
                              style: t.caption,
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              DialogFooter(
                message: _busy || _liveSending
                    ? SentRightAwayNote(
                        loading: true,
                        text: _liveSending
                            ? 'Sending live warp…'
                            : 'Working with warp map…',
                      )
                    : _message != null
                    ? SentRightAwayNote(text: _message, tone: FooterTone.note)
                    : null,
                actions: [
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: TextButton(
                      style: RingFocus.style(),
                      onPressed: _busy || _liveSlot != null || _source == null
                          ? null
                          : () => setState(() {
                              _points = List.of(_original);
                              _selected = null;
                            }),
                      child: const Text('Reset edits'),
                    ),
                  ),
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: OutlinedButton(
                      style: RingFocus.style(),
                      onPressed: _busy || _liveSlot != null ? null : _open,
                      child: const Text('Open .twistx'),
                    ),
                  ),
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: OutlinedButton(
                      style: RingFocus.style(),
                      onPressed: _busy || _liveSlot != null
                          ? null
                          : _applyWarpFile,
                      child: const Text('Apply C4TW…'),
                    ),
                  ),
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: FilledButton.tonal(
                      style: RingFocus.style(),
                      onPressed: _liveSlot != null
                          ? () => _stopLive()
                          : _supportsLive && !_busy && !_liveSending
                          ? _startLive
                          : null,
                      child: Text(
                        _liveSlot == null
                            ? 'Start Live Warp'
                            : 'Stop Live Warp',
                      ),
                    ),
                  ),
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: FilledButton(
                      style: RingFocus.style(),
                      onPressed: _busy || _liveSlot != null || _source == null
                          ? null
                          : _save,
                      child: const Text('Save copy'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GridPainter extends CustomPainter {
  const _GridPainter(
    this.points,
    this.rows,
    this.columns,
    this.selected,
    this.offset,
    this.scale,
    this.resolution,
    this.preview,
    this.colors,
  );

  final List<Offset> points;
  final int rows, columns;
  final int? selected;
  final Offset offset;
  final double scale;
  final Size resolution;
  final TwistWarpPreview? preview;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = offset & (resolution * scale);
    canvas.drawRect(frame, Paint()..color = colors.surfaceContainerHighest);
    final line = Paint()
      ..color = colors.primary.withValues(alpha: 0.65)
      ..strokeWidth = 1.5;
    final visible = points.map((point) => point * scale + offset).toList();
    final warp = preview?.fit(points);
    if (warp != null) {
      void drawCurve(Offset start, Offset end) {
        final path = Path();
        const segments = 48;
        for (var i = 0; i <= segments; i++) {
          final sample = start + (end - start) * (i / segments);
          final point = warp(sample) * scale + offset;
          if (i == 0) {
            path.moveTo(point.dx, point.dy);
          } else {
            path.lineTo(point.dx, point.dy);
          }
        }
        canvas.drawPath(path, line);
      }

      for (var row = 0; row < rows; row++) {
        final y = row * resolution.height / (rows - 1);
        drawCurve(Offset(0, y), Offset(resolution.width, y));
      }
      for (var column = 0; column < columns; column++) {
        final x = column * resolution.width / (columns - 1);
        drawCurve(Offset(x, 0), Offset(x, resolution.height));
      }
    }
    for (var row = 0; row < rows; row++) {
      for (var column = 0; column < columns; column++) {
        final index = row * columns + column;
        if (warp == null && column + 1 < columns) {
          canvas.drawLine(visible[index], visible[index + 1], line);
        }
        if (warp == null && row + 1 < rows) {
          canvas.drawLine(visible[index], visible[index + columns], line);
        }
        canvas.drawCircle(
          visible[index],
          index == selected ? 7 : 5,
          Paint()..color = index == selected ? colors.tertiary : colors.primary,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_GridPainter oldDelegate) => true;
}
