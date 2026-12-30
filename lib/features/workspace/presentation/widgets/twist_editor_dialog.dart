import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/christie_twist_document.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_node.dart';
import '../../infrastructure/drivers/christie_twist_client.dart';
import '../../infrastructure/drivers/christie_warp_transport.dart';
import '../providers/project_provider.dart';
import '../providers/workspace_provider.dart';
import 'common/app_dropdown.dart';
import 'common/app_switch.dart';
import 'common/confirm_dialog.dart';
import 'common/controls_card.dart';
import 'common/dialog_parts.dart';
import 'common/ring_focus.dart';
import 'common/segmented_tabs.dart';
import 'dialog_title_bar.dart';
import 'geometry/christie_wall_warp_canvas.dart';
import 'geometry/christie_warp_canvas.dart';
import 'geometry/free_grid/free_grid_parts.dart';
import 'geometry/geometry_legend.dart';
import 'geometry/geometry_split.dart';

/// Backward-compatible alias for callers referring to [TwistEditorDialog].
typedef TwistEditorDialog = ChristieWarpDialog;

/// Interactive Christie Twist warp editor supporting both single-projector
/// editing and a shared **Multi-Projector Wall Canvas** (styled after Christie
/// Twist), backed by Christie's cubic RBF model, TCP 3003 live protocol
/// (TruLife+ JSON TPS & TruLife 2D binary C4TW), on-screen reticle, lossless
/// multi-projector `.twistx`, and `.pgrid` persistence.
class ChristieWarpDialog extends ConsumerStatefulWidget {
  const ChristieWarpDialog({
    super.key,
    required this.node,
    this.nodes,
    this.transport,
  });

  /// Primary projector (also used as the sole projector when [nodes] is null).
  final ProjectorNode node;

  /// Optional list of 2+ Christie projectors to edit together on a shared wall.
  final List<ProjectorNode>? nodes;

  /// Optional override for tests or custom transports (shared across tiles in tests).
  final ChristieWarpTransport? transport;

  static const double maxWidth = 960;
  static const double maxHeight = 720;
  static const double wallMaxWidth = 1240;
  static const double wallMaxHeight = 800;

  @override
  ConsumerState<ChristieWarpDialog> createState() => _ChristieWarpDialogState();
}

class _WallProjectorSession {
  _WallProjectorSession({
    required this.node,
    required this.transport,
    required this.profile,
    required this.grid,
    required this.col,
    required this.row,
  });

  final ProjectorNode node;
  final ChristieWarpTransport transport;
  ChristieWarpProfile profile;
  ChristieTwistGrid grid;
  int col;
  int row;

  final List<ChristieTwistGrid> undoStack = [];
  final List<ChristieTwistGrid> redoStack = [];
  ChristieTwistGrid? dragBaseline;
  Set<int> selected = {0};
  bool dirty = false;

  ChristieWarpSlotState? slotState;
  ChristieTwistDeviceInfo? deviceInfo;
  bool loadingSlots = false;
  bool autoApply = false;
  bool liveSyncing = false;
  int targetSlot = 1;
  String slotName = 'Twist';
  final Set<int> confirmedWriteSlots = {};
  Timer? autoApplyTimer;
  ChristieTwistGrid? queuedLiveGrid;
  int? matchedDocumentSetIndex;

  bool get online =>
      node.connectionStatus == ConnectionStatus.connected ||
      node.connectionStatus == ConnectionStatus.unprotected;

  List<int> get availableSlotIndices {
    final reported = deviceInfo?.warpIndices;
    if (reported != null && reported.isNotEmpty) return reported;
    return [for (var i = 1; i <= profile.maxSlots; i++) i];
  }

  ChristieWarpSlotOption? slotOptionFor(int slot) =>
      slotState?.options.where((o) => o.index == slot).firstOrNull;
}

class _ChristieWarpDialogState extends ConsumerState<ChristieWarpDialog> {
  static const _maxHistory = 80;
  static const _presetSizes = [(3, 3), (5, 5), (7, 7), (9, 9)];

  late final List<_WallProjectorSession> _sessions;
  int _activeIndex = 0;

  ChristieTwistDocument? _document;
  int _activeSetIndex = 0;
  String? _documentPath;

  double _hOverlapPercent = 10.0;
  double _vOverlapPercent = 10.0;
  bool _focusActiveTile = false;

  double _zoom = 1.0;
  Offset _pan = Offset.zero;
  bool _busy = false;
  bool _reticleOn = false;
  String? _statusMessage;
  FooterTone _statusTone = FooterTone.note;

  final _xController = TextEditingController();
  final _yController = TextEditingController();
  final _dxController = TextEditingController(text: '0');
  final _dyController = TextEditingController(text: '0');
  final _slotNameController = TextEditingController(text: 'Twist');
  final _canvasFocus = FocusNode(debugLabel: 'christie warp canvas');

  bool get _isWall => _sessions.length > 1;
  _WallProjectorSession get _active => _sessions[_activeIndex];
  bool get _anyDirty => _sessions.any((s) => s.dirty);
  bool get _anyLiveSyncing => _sessions.any((s) => s.liveSyncing);

  @override
  void initState() {
    super.initState();
    final rawNodes = (widget.nodes != null && widget.nodes!.isNotEmpty)
        ? widget.nodes!
        : [widget.node];
    // Deduplicate by id while preserving Christie projectors only.
    final unique = <ProjectorNode>[];
    final seenIds = <String>{};
    for (final n in rawNodes) {
      if (n.brand == ProjectorBrand.christie && seenIds.add(n.id)) {
        unique.add(n);
      }
    }
    if (unique.isEmpty) unique.add(widget.node);

    final inferred = ChristieTwistDocument.inferWallPositions([
      for (final n in unique) (x: n.x, y: n.y),
    ]);
    final orderedIndices = [for (var i = 0; i < unique.length; i++) i]
      ..sort((a, b) {
        final rc = inferred[a].row.compareTo(inferred[b].row);
        return rc != 0 ? rc : inferred[a].col.compareTo(inferred[b].col);
      });

    final wsNotifier = ref.read(workspaceProvider.notifier);
    _sessions = [
      for (final i in orderedIndices)
        () {
          final n = unique[i];
          final profile = ChristieWarpProfile.forModel(n.effectiveModel);
          final transport =
              widget.transport ?? wsNotifier.christieWarpTransportFor(n);
          final grid =
              n.christieWarp ??
              ChristieTwistGrid.identity(
                columns: 3,
                rows: 3,
                width: profile.nativeWidth.toDouble(),
                height: profile.nativeHeight.toDouble(),
              );
          return _WallProjectorSession(
            node: n,
            transport: transport,
            profile: profile,
            grid: grid,
            col: inferred[i].col,
            row: inferred[i].row,
          );
        }(),
    ];

    final primaryIdx = _sessions.indexWhere((s) => s.node.id == widget.node.id);
    _activeIndex = primaryIdx >= 0 ? primaryIdx : 0;
    _slotNameController.text = _active.slotName;
    _syncPointFields();

    for (final s in _sessions) {
      if (s.online) {
        unawaited(_refreshSessionState(s));
      }
    }
  }

  @override
  void dispose() {
    for (final s in _sessions) {
      s.autoApplyTimer?.cancel();
      unawaited(s.transport.disposeSession(s.node));
    }
    _xController.dispose();
    _yController.dispose();
    _dxController.dispose();
    _dyController.dispose();
    _slotNameController.dispose();
    _canvasFocus.dispose();
    super.dispose();
  }

  void _setActiveProjector(int nextIndex) {
    if (nextIndex < 0 ||
        nextIndex >= _sessions.length ||
        nextIndex == _activeIndex) {
      return;
    }
    final prev = _active;
    if (_reticleOn && prev.online && prev.transport.supportsLivePort3003) {
      unawaited(
        prev.transport.hideReticle(prev.node).catchError((Object _) {}),
      );
    }
    prev.slotName = _slotNameController.text.trim().isNotEmpty
        ? _slotNameController.text.trim()
        : prev.slotName;
    setState(() {
      _activeIndex = nextIndex;
      _slotNameController.text = _active.slotName;
      if (_focusActiveTile) {
        _zoom = 1.0;
        _pan = Offset.zero;
      }
      _syncPointFields();
    });
  }

  // ── Grid edit & history (per-projector) ──────────────────────────────────

  void _commitGrid(
    ChristieTwistGrid next, {
    bool recordUndo = true,
    bool scheduleAutoApply = true,
  }) {
    final s = _active;
    if (next == s.grid) return;
    setState(() {
      if (recordUndo) {
        s.undoStack.add(s.grid);
        if (s.undoStack.length > _maxHistory) s.undoStack.removeAt(0);
        s.redoStack.clear();
      }
      s.grid = next;
      s.selected = {
        for (final idx in s.selected)
          if (idx >= 0 && idx < s.grid.count) idx,
      };
      _syncDocumentForSession(s);
      s.dirty = true;
      _syncPointFields();
    });
    if (scheduleAutoApply) _scheduleAutoApply(s);
  }

  void _syncDocumentForSession(_WallProjectorSession s) {
    final doc = _document;
    if (doc == null) return;
    final setIdx = _isWall ? s.matchedDocumentSetIndex : _activeSetIndex;
    if (setIdx != null && setIdx >= 0 && setIdx < doc.sets.length) {
      _document = doc.withSetGrid(setIdx, s.grid);
    }
  }

  void _undo() {
    final s = _active;
    if (s.undoStack.isEmpty) return;
    setState(() {
      s.redoStack.add(s.grid);
      s.grid = s.undoStack.removeLast();
      s.selected = {
        for (final idx in s.selected)
          if (idx >= 0 && idx < s.grid.count) idx,
      };
      _syncDocumentForSession(s);
      s.dirty = true;
      _syncPointFields();
    });
    _scheduleAutoApply(s);
  }

  void _redo() {
    final s = _active;
    if (s.redoStack.isEmpty) return;
    setState(() {
      s.undoStack.add(s.grid);
      s.grid = s.redoStack.removeLast();
      s.selected = {
        for (final idx in s.selected)
          if (idx >= 0 && idx < s.grid.count) idx,
      };
      _syncDocumentForSession(s);
      s.dirty = true;
      _syncPointFields();
    });
    _scheduleAutoApply(s);
  }

  void _onDragStart() {
    _active.dragBaseline = _active.grid;
  }

  void _onDragDelta(Offset delta) {
    final s = _active;
    if (s.selected.isEmpty) return;
    _commitGrid(
      s.grid.movePoints(s.selected, delta),
      recordUndo: false,
      scheduleAutoApply: false,
    );
  }

  void _onDragEnd() {
    final s = _active;
    final baseline = s.dragBaseline;
    s.dragBaseline = null;
    if (baseline != null && baseline != s.grid) {
      s.undoStack.add(baseline);
      if (s.undoStack.length > _maxHistory) s.undoStack.removeAt(0);
      s.redoStack.clear();
      if (mounted) setState(() {});
      _scheduleAutoApply(s);
    }
  }

  void _syncPointFields() {
    final s = _active;
    if (s.selected.length == 1) {
      final idx = s.selected.single;
      if (idx >= 0 && idx < s.grid.count) {
        final pt = s.grid.points[idx];
        _xController.text = ChristieTwistGrid.formatNumber(pt.dx);
        _yController.text = ChristieTwistGrid.formatNumber(pt.dy);
        if (_reticleOn && s.online && s.transport.supportsLivePort3003) {
          unawaited(
            s.transport.showReticle(s.node, pt).catchError((Object _) {}),
          );
        }
      }
    } else if (_reticleOn && s.online && s.transport.supportsLivePort3003) {
      unawaited(s.transport.hideReticle(s.node).catchError((Object _) {}));
    }
  }

  void _applyTypedPoint() {
    final s = _active;
    if (s.selected.length != 1) return;
    final x = double.tryParse(_xController.text.replaceAll(',', '.').trim());
    final y = double.tryParse(_yController.text.replaceAll(',', '.').trim());
    if (x == null || y == null || !x.isFinite || !y.isFinite) {
      _setStatus('Enter valid numeric X and Y coordinates.', FooterTone.failed);
      return;
    }
    _commitGrid(s.grid.setPoint(s.selected.single, Offset(x, y)));
  }

  void _applyTypedShift() {
    final s = _active;
    if (s.selected.isEmpty) return;
    final dx = double.tryParse(_dxController.text.replaceAll(',', '.').trim());
    final dy = double.tryParse(_dyController.text.replaceAll(',', '.').trim());
    if (dx == null || dy == null || !dx.isFinite || !dy.isFinite) {
      _setStatus('Enter valid ΔX / ΔY shift values.', FooterTone.failed);
      return;
    }
    _commitGrid(s.grid.movePoints(s.selected, Offset(dx, dy)));
  }

  void _setStatus(String message, [FooterTone tone = FooterTone.note]) {
    if (!mounted) return;
    setState(() {
      _statusMessage = message;
      _statusTone = tone;
    });
  }

  // ── Projector TCP 3002 & TCP 3003 actions ────────────────────────────────

  Future<void> _refreshSessionState(_WallProjectorSession s) async {
    if (mounted) setState(() => s.loadingSlots = true);
    ChristieWarpSlotState? slotState;
    ChristieTwistDeviceInfo? deviceInfo;
    try {
      final results = await Future.wait([
        s.transport
            .readSlotState(s.node)
            .then<ChristieWarpSlotState?>(
              (v) => v,
              onError: (Object _) => null,
            ),
        if (s.transport.supportsLivePort3003)
          s.transport
              .probeTwist3003(s.node)
              .then<ChristieTwistDeviceInfo?>(
                (v) => v,
                onError: (Object _) => null,
              )
        else
          Future<ChristieTwistDeviceInfo?>.value(null),
      ]);
      slotState = results[0] as ChristieWarpSlotState?;
      deviceInfo = results[1] as ChristieTwistDeviceInfo?;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      if (deviceInfo != null) {
        s.deviceInfo = deviceInfo;
        if (deviceInfo.hasResolution) {
          s.profile = s.profile.withResolution(
            deviceInfo.width!,
            deviceInfo.height!,
          );
          if (!s.dirty &&
              s.grid.isIdentity &&
              (s.grid.width != deviceInfo.width!.toDouble() ||
                  s.grid.height != deviceInfo.height!.toDouble())) {
            s.grid = ChristieTwistGrid.identity(
              columns: s.grid.columns,
              rows: s.grid.rows,
              width: deviceInfo.width!.toDouble(),
              height: deviceInfo.height!.toDouble(),
            );
            if (identical(s, _active)) _syncPointFields();
          }
        }
      }
      if (slotState != null) {
        final firstLoad = s.slotState == null;
        s.slotState = slotState;
        if (firstLoad) {
          final indices = s.availableSlotIndices;
          final activeSlot = slotState.activeSlot;
          if (activeSlot != null &&
              activeSlot > 0 &&
              indices.contains(activeSlot)) {
            s.targetSlot = activeSlot;
          } else {
            final firstEmpty = indices
                .where((idx) => s.slotOptionFor(idx) == null)
                .firstOrNull;
            s.targetSlot = firstEmpty ?? indices.first;
          }
          final opt = s.slotOptionFor(s.targetSlot);
          if (opt != null && opt.label.isNotEmpty) {
            s.slotName = opt.label;
            if (identical(s, _active)) {
              _slotNameController.text = opt.label;
            }
          }
        }
      }
      s.loadingSlots = false;
    });
  }

  Future<void> _toggleReticle(bool enabled) async {
    final s = _active;
    setState(() => _reticleOn = enabled);
    if (!enabled) {
      await Future.wait([
        for (final sess in _sessions)
          if (sess.online && sess.transport.supportsLivePort3003)
            sess.transport.hideReticle(sess.node).catchError((Object _) {}),
      ]);
      _setStatus('On-screen alignment reticle hidden.');
      return;
    }
    if (s.selected.length == 1 && s.online) {
      try {
        await s.transport.showReticle(s.node, s.grid.points[s.selected.single]);
        _setStatus(
          'On-screen reticle tracking selected point.',
          FooterTone.done,
        );
      } catch (e) {
        if (mounted) setState(() => _reticleOn = false);
        _setStatus('Could not show reticle on TCP 3003: $e', FooterTone.failed);
      }
    } else {
      _setStatus(
        'Select a single control point to show the on-screen reticle.',
      );
    }
  }

  void _scheduleAutoApply(_WallProjectorSession s) {
    if (!s.autoApply || !s.online || !s.transport.supportsLivePort3003) return;
    if (s.grid.hasFoldedCells) {
      _setStatus(
        'Auto-apply paused on ${s.node.name}: grid has folded cells.',
        FooterTone.failed,
      );
      return;
    }
    s.autoApplyTimer?.cancel();
    s.autoApplyTimer = Timer(const Duration(milliseconds: 550), () {
      if (!mounted || !s.autoApply) return;
      _enqueueLiveSync(s, s.grid);
    });
  }

  void _enqueueLiveSync(_WallProjectorSession s, ChristieTwistGrid grid) {
    s.queuedLiveGrid = grid;
    if (s.liveSyncing) return;
    unawaited(_drainLiveSync(s));
  }

  Future<void> _drainLiveSync(_WallProjectorSession s) async {
    s.liveSyncing = true;
    try {
      while (s.queuedLiveGrid != null && mounted && s.online) {
        final next = s.queuedLiveGrid!;
        s.queuedLiveGrid = null;
        final slot = s.targetSlot;
        final name = _resolvedSlotName(s, slot);
        _setStatus('Syncing "$name" to ${s.node.name} slot $slot…');
        try {
          await s.transport.saveGridToSlot(
            s.node,
            next,
            slot: slot,
            name: name,
          );
          s.confirmedWriteSlots.add(slot);
          if (!mounted) return;
          if (s.queuedLiveGrid == null) {
            await _refreshSessionState(s);
            _setStatus(
              'Live synced "$name" to ${s.node.name} slot $slot.',
              FooterTone.done,
            );
          }
        } on ChristieTwistRpcException catch (e) {
          if (mounted) {
            setState(() => s.autoApply = false);
            _setStatus(
              'Auto-apply stopped on ${s.node.name} (RPC ${e.code}): ${e.message}',
              FooterTone.failed,
            );
          }
          s.queuedLiveGrid = null;
          return;
        } catch (e) {
          if (mounted) {
            setState(() => s.autoApply = false);
            _setStatus(
              'Auto-apply failed on ${s.node.name}: $e',
              FooterTone.failed,
            );
          }
          s.queuedLiveGrid = null;
          return;
        }
      }
    } finally {
      s.liveSyncing = false;
      if (mounted) setState(() {});
    }
  }

  String _resolvedSlotName(_WallProjectorSession s, int slot) {
    final typed = identical(s, _active)
        ? _slotNameController.text.trim()
        : s.slotName.trim();
    if (typed.isNotEmpty) {
      s.slotName = typed;
      return typed;
    }
    final opt = s.slotOptionFor(slot);
    if (opt != null && opt.label.isNotEmpty) return opt.label;
    return 'Twist';
  }

  Future<bool> _confirmOverwriteIfNeeded(
    _WallProjectorSession s,
    int slot,
  ) async {
    final existing = s.slotOptionFor(slot);
    if (existing == null || s.confirmedWriteSlots.contains(slot)) return true;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => ConfirmDialog<bool>(
        icon: Icons.warning_amber_rounded,
        title: 'Overwrite slot $slot on ${s.node.name}?',
        subtitle:
            'Slot $slot currently holds "${existing.label}". '
            'Replacing it cannot be undone on the projector.',
        escapeValue: false,
        actions: const [
          ConfirmAction(label: 'Cancel', value: false),
          ConfirmAction(
            label: 'Overwrite slot',
            value: true,
            kind: ConfirmActionKind.destructive,
          ),
        ],
      ),
    );
    if (confirm == true) {
      s.confirmedWriteSlots.add(slot);
      return true;
    }
    return false;
  }

  Future<void> _toggleAutoApply(bool enabled) async {
    final s = _active;
    if (!enabled) {
      s.autoApplyTimer?.cancel();
      s.queuedLiveGrid = null;
      setState(() => s.autoApply = false);
      _setStatus('Auto-apply turned off for ${s.node.name}.');
      return;
    }
    if (!await _confirmOverwriteIfNeeded(s, s.targetSlot) || !mounted) return;
    setState(() => s.autoApply = true);
    _setStatus(
      'Auto-apply active for ${s.node.name} slot ${s.targetSlot}.',
      FooterTone.done,
    );
  }

  void _selectTargetSlot(int slot) {
    final s = _active;
    setState(() {
      s.targetSlot = slot;
      final opt = s.slotOptionFor(slot);
      s.slotName = opt != null && opt.label.isNotEmpty ? opt.label : 'Twist';
      _slotNameController.text = s.slotName;
      if (s.autoApply && opt != null && !s.confirmedWriteSlots.contains(slot)) {
        s.autoApply = false;
      }
    });
  }

  Future<void> _recallSessionSlot(
    _WallProjectorSession s, {
    bool updateStatus = true,
  }) async {
    final chosenSlot = s.targetSlot;
    final existing = s.slotOptionFor(chosenSlot);
    if (existing == null) {
      final flat = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: s.profile.nativeWidth.toDouble(),
        height: s.profile.nativeHeight.toDouble(),
      );
      setState(() {
        s.undoStack.add(s.grid);
        s.redoStack.clear();
        s.grid = flat;
        s.slotName = 'Twist';
        if (identical(s, _active)) _slotNameController.text = s.slotName;
        s.selected = {0};
        s.dirty = true;
        if (identical(s, _active)) _syncPointFields();
      });
      if (updateStatus) {
        _setStatus(
          'Slot $chosenSlot is empty — reset ${s.node.name} to flat 3×3 grid.',
        );
      }
      return;
    }

    final recalled = await s.transport.recallSlotGrid(s.node, chosenSlot);
    if (!mounted) return;
    s.confirmedWriteSlots.add(chosenSlot);
    setState(() {
      s.undoStack.add(s.grid);
      s.redoStack.clear();
      s.grid = recalled;
      if (existing.label.isNotEmpty) {
        s.slotName = existing.label;
        if (identical(s, _active)) _slotNameController.text = s.slotName;
      }
      s.selected = {0};
      s.dirty = true;
      if (identical(s, _active)) _syncPointFields();
    });
    if (updateStatus) {
      _setStatus(
        'Recalled ${s.node.name} slot $chosenSlot (${recalled.columns}×${recalled.rows}, '
        '${ChristieTwistGrid.formatNumber(recalled.width)}×'
        '${ChristieTwistGrid.formatNumber(recalled.height)}).',
        FooterTone.done,
      );
    }
  }

  Future<void> _recallTargetSlot() async {
    final s = _active;
    setState(() => _busy = true);
    try {
      await _recallSessionSlot(s);
    } on ChristieTwistRpcException catch (e) {
      _setStatus(
        'Projector rejected recall of slot ${s.targetSlot} (RPC ${e.code}): ${e.message}',
        FooterTone.failed,
      );
    } on FormatException catch (e) {
      _setStatus(e.message, FooterTone.failed);
    } catch (_) {
      _setStatus(
        'Could not recall slot ${s.targetSlot} over TCP 3003.',
        FooterTone.failed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendToTargetSlot() async {
    final s = _active;
    if (s.grid.hasFoldedCells) {
      _setStatus(
        'Fix folded grid cells before sending to the projector.',
        FooterTone.failed,
      );
      return;
    }
    final chosenSlot = s.targetSlot;
    if (!await _confirmOverwriteIfNeeded(s, chosenSlot) || !mounted) return;

    setState(() => _busy = true);
    try {
      final slotName = _resolvedSlotName(s, chosenSlot);
      await s.transport.saveGridToSlot(
        s.node,
        s.grid,
        slot: chosenSlot,
        name: slotName,
      );
      s.confirmedWriteSlots.add(chosenSlot);
      await _refreshSessionState(s);
      _setStatus(
        'Uploaded and activated "$slotName" in slot $chosenSlot.',
        FooterTone.done,
      );
    } on ChristieTwistRpcException catch (e) {
      _setStatus(
        'Projector rejected geometry:showSave (RPC ${e.code}): ${e.message}',
        FooterTone.failed,
      );
    } catch (e) {
      _setStatus(
        'Failed to upload warp to slot $chosenSlot: $e',
        FooterTone.failed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ── Multi-projector Wall batch operations ────────────────────────────────

  Future<void> _recallAllProjectors() async {
    final targets = _sessions
        .where((s) => s.online && s.transport.supportsLivePort3003)
        .toList();
    if (targets.isEmpty) {
      _setStatus('No online Christie projectors to recall.', FooterTone.failed);
      return;
    }
    setState(() => _busy = true);
    var okCount = 0;
    var failCount = 0;
    try {
      await Future.wait([
        for (final s in targets)
          _recallSessionSlot(
            s,
            updateStatus: false,
          ).then((_) => okCount++, onError: (Object _) => failCount++),
      ]);
      _setStatus(
        failCount == 0
            ? 'Recalled $okCount / ${targets.length} wall projectors.'
            : 'Recalled $okCount projectors ($failCount failed).',
        failCount == 0 ? FooterTone.done : FooterTone.failed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyAllProjectors() async {
    final targets = _sessions
        .where((s) => s.online && s.transport.supportsLivePort3003)
        .toList();
    if (targets.isEmpty) {
      _setStatus('No online Christie projectors to apply.', FooterTone.failed);
      return;
    }
    final folded = targets.where((s) => s.grid.hasFoldedCells).toList();
    if (folded.isNotEmpty) {
      _setStatus(
        'Fix folded cells on ${folded.map((s) => s.node.name).join(', ')} before Apply All.',
        FooterTone.failed,
      );
      return;
    }

    final unconfirmed = [
      for (final s in targets)
        if (s.slotOptionFor(s.targetSlot) != null &&
            !s.confirmedWriteSlots.contains(s.targetSlot))
          s,
    ];
    if (unconfirmed.isNotEmpty) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (_) => ConfirmDialog<bool>(
          icon: Icons.warning_amber_rounded,
          title: 'Overwrite ${unconfirmed.length} occupied wall slots?',
          subtitle:
              'Will overwrite slots on: ${unconfirmed.map((s) => '${s.node.name} (Slot ${s.targetSlot})').join(', ')}.',
          escapeValue: false,
          actions: const [
            ConfirmAction(label: 'Cancel', value: false),
            ConfirmAction(
              label: 'Overwrite & apply all',
              value: true,
              kind: ConfirmActionKind.destructive,
            ),
          ],
        ),
      );
      if (confirm != true || !mounted) return;
      for (final s in unconfirmed) {
        s.confirmedWriteSlots.add(s.targetSlot);
      }
    }

    setState(() => _busy = true);
    var okCount = 0;
    final errors = <String>[];
    try {
      await Future.wait([
        for (final s in targets)
          () async {
            try {
              final name = _resolvedSlotName(s, s.targetSlot);
              await s.transport.saveGridToSlot(
                s.node,
                s.grid,
                slot: s.targetSlot,
                name: name,
              );
              s.confirmedWriteSlots.add(s.targetSlot);
              await _refreshSessionState(s);
              okCount++;
            } catch (e) {
              errors.add('${s.node.name}: $e');
            }
          }(),
      ]);
      _setStatus(
        errors.isEmpty
            ? 'Applied warp to all $okCount wall projectors.'
            : 'Applied $okCount / ${targets.length} (${errors.first})',
        errors.isEmpty ? FooterTone.done : FooterTone.failed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleTestGridAll() async {
    final targets = _sessions.where((s) => s.online).toList();
    if (targets.isEmpty) return;
    final turnOn = !targets.every((s) => s.slotState?.testGridOn == true);
    setState(() => _busy = true);
    try {
      await Future.wait([
        for (final s in targets)
          s.transport
              .setTestGrid(s.node, enabled: turnOn)
              .then((ok) {
                if (ok && s.slotState != null) {
                  s.slotState = ChristieWarpSlotState(
                    activeSlot: s.slotState!.activeSlot,
                    options: s.slotState!.options,
                    writable: s.slotState!.writable,
                    testGridOn: turnOn,
                  );
                }
              })
              .catchError((Object _) {}),
      ]);
      _setStatus(
        turnOn
            ? 'Alignment test grid enabled on all ${targets.length} wall projectors.'
            : 'Alignment test grid turned off on wall.',
        FooterTone.done,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _selectSlot(int slot) async {
    final s = _active;
    setState(() => _busy = true);
    try {
      final ok = await s.transport.selectSlot(s.node, slot);
      await _refreshSessionState(s);
      _setStatus(
        ok
            ? (slot == 0
                  ? 'Warp turned off on ${s.node.name}.'
                  : 'Warp slot $slot activated on ${s.node.name}.')
            : 'Warp slot change not confirmed.',
        ok ? FooterTone.done : FooterTone.failed,
      );
    } catch (_) {
      _setStatus(
        'Failed to switch warp slot over TCP 3002.',
        FooterTone.failed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleTestGrid(bool enabled) async {
    final s = _active;
    setState(() => _busy = true);
    try {
      final ok = await s.transport.setTestGrid(s.node, enabled: enabled);
      if (mounted && s.slotState != null && ok) {
        s.slotState = ChristieWarpSlotState(
          activeSlot: s.slotState!.activeSlot,
          options: s.slotState!.options,
          writable: s.slotState!.writable,
          testGridOn: enabled,
        );
      }
      _setStatus(
        ok
            ? (enabled
                  ? 'Alignment test grid enabled.'
                  : 'Test grid turned off.')
            : 'Could not toggle test grid.',
        ok ? FooterTone.done : FooterTone.failed,
      );
    } catch (_) {
      _setStatus('Could not reach projector over TCP 3002.', FooterTone.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ── .twistx open / save & .pgrid persistence ─────────────────────────────

  Future<void> _openTwistx() async {
    setState(() => _busy = true);
    try {
      final path = await ref.read(projectOpenDialogProvider)(
        title: 'Open Christie Twist Project',
        filterLabel: 'Christie Twist',
        extension: 'twistx',
      );
      if (path == null || !mounted) return;
      final file = File(path);
      if (await file.length() > 16 * 1024 * 1024) {
        throw const FormatException('Twist file exceeds 16 MB limit.');
      }
      final doc = ChristieTwistDocument.parse(await file.readAsString());

      if (_isWall) {
        var matchedCount = 0;
        final usedSetIndices = <int>{};
        setState(() {
          _document = doc;
          _documentPath = path;
          _hOverlapPercent = doc.planarHOverlap.clamp(0.0, 45.0);
          _vOverlapPercent = doc.planarVOverlap.clamp(0.0, 45.0);
          for (var i = 0; i < _sessions.length; i++) {
            final s = _sessions[i];
            int? chosenIdx;
            // Prefer exact IP / serial / name match
            final byIp = doc.sets.indexWhere(
              (set) => set.projector?.address == s.node.ipAddress,
            );
            if (byIp >= 0 && usedSetIndices.add(byIp)) {
              chosenIdx = byIp;
            } else {
              final best = doc.bestSetIndexFor(
                ipAddress: s.node.ipAddress,
                serialNumber: s.node.serialNumber,
                name: s.node.name,
              );
              if (usedSetIndices.add(best)) {
                chosenIdx = best;
              } else if (i < doc.sets.length && usedSetIndices.add(i)) {
                chosenIdx = i;
              }
            }
            if (chosenIdx != null) {
              final chosenSet = doc.sets[chosenIdx];
              s.undoStack.add(s.grid);
              s.redoStack.clear();
              s.grid = chosenSet.grid;
              s.col = chosenSet.canvasPosX;
              s.row = chosenSet.canvasPosY;
              s.matchedDocumentSetIndex = chosenIdx;
              s.selected = {0};
              s.dirty = true;
              matchedCount++;
            }
          }
          _zoom = 1.0;
          _pan = Offset.zero;
          _syncPointFields();
        });
        _setStatus(
          'Loaded ${_fileName(path)} — applied $matchedCount / ${_sessions.length} wall projectors.',
          FooterTone.done,
        );
      } else {
        final s = _active;
        final matchedIdx = doc.bestSetIndexFor(
          ipAddress: s.node.ipAddress,
          serialNumber: s.node.serialNumber,
          name: s.node.name,
        );
        final chosenSet = doc.sets[matchedIdx];
        setState(() {
          s.undoStack.add(s.grid);
          s.redoStack.clear();
          _document = doc;
          _activeSetIndex = matchedIdx;
          _documentPath = path;
          s.grid = chosenSet.grid;
          s.selected = {0};
          _zoom = 1.0;
          _pan = Offset.zero;
          s.dirty = true;
          _syncPointFields();
        });
        final multiNote = doc.sets.length > 1
            ? ' (${doc.sets.length} projectors in file — showing ${chosenSet.displayLabel})'
            : '';
        _setStatus('Loaded ${_fileName(path)}$multiNote', FooterTone.done);
      }
    } on FormatException catch (e) {
      _setStatus(e.message, FooterTone.failed);
    } catch (_) {
      _setStatus('Could not open the .twistx file.', FooterTone.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _switchDocumentSet(int index) {
    final doc = _document;
    if (doc == null || index < 0 || index >= doc.sets.length) return;
    if (index == _activeSetIndex) return;
    final s = _active;
    final updatedDoc = doc.withSetGrid(_activeSetIndex, s.grid);
    setState(() {
      _document = updatedDoc;
      _activeSetIndex = index;
      s.undoStack.clear();
      s.redoStack.clear();
      s.grid = updatedDoc.sets[index].grid;
      s.selected = {0};
      _zoom = 1.0;
      _pan = Offset.zero;
      _syncPointFields();
    });
    _setStatus('Switched to ${updatedDoc.sets[index].displayLabel}');
  }

  Future<void> _saveTwistx() async {
    setState(() => _busy = true);
    try {
      final defaultName = _documentPath != null
          ? _fileName(_documentPath!)
          : _isWall
          ? 'christie_wall_${_sessions.length}p.twistx'
          : '${_active.node.name.replaceAll(RegExp(r'[^\w\-]+'), '_')}.twistx';
      final chosen = await ref.read(projectSaveDialogProvider)(
        title: 'Save Christie Twist Project',
        defaultName: defaultName,
        filterLabel: 'Christie Twist',
        extension: 'twistx',
      );
      if (chosen == null || !mounted) return;
      final path = chosen.toLowerCase().endsWith('.twistx')
          ? chosen
          : '$chosen.twistx';

      ChristieTwistDocument doc;
      if (_isWall) {
        if (_document != null) {
          var updated = _document!;
          for (final s in _sessions) {
            final idx = s.matchedDocumentSetIndex;
            if (idx != null && idx >= 0 && idx < updated.sets.length) {
              updated = updated.withSetGrid(idx, s.grid);
            }
          }
          doc = updated;
        } else {
          doc = ChristieTwistDocument.multi(
            planarHOverlap: _hOverlapPercent,
            planarVOverlap: _vOverlapPercent,
            sets: [
              for (var i = 0; i < _sessions.length; i++)
                () {
                  final s = _sessions[i];
                  final mac =
                      s.deviceInfo?.macAddress ??
                      '00:00:00:00:00:${(i + 1).toRadixString(16).padLeft(2, '0')}';
                  final uid = '${s.profile.deviceType}***$mac';
                  return ChristieTwistSet(
                    index: i,
                    uid: uid,
                    name: s.node.name,
                    grid: s.grid,
                    canvasPosX: s.col,
                    canvasPosY: s.row,
                    projector: ChristieTwistProjectorMeta(
                      uid: uid,
                      id: s.deviceInfo?.hostname ?? s.node.name,
                      deviceType: s.profile.deviceType,
                      address: s.node.ipAddress,
                      port: s.profile.twistPort,
                      width: s.grid.width,
                      height: s.grid.height,
                    ),
                  );
                }(),
            ],
          );
        }
      } else {
        final s = _active;
        doc = _document != null
            ? _document!.withSetGrid(_activeSetIndex, s.grid)
            : ChristieTwistDocument.single(
                name: s.node.name,
                ipAddress: s.node.ipAddress,
                profile: s.profile,
                grid: s.grid,
              );
      }

      await File(path).writeAsString(doc.toXmlString());
      if (mounted) {
        setState(() {
          _document = doc;
          _documentPath = path;
        });
        _setStatus('Saved ${_fileName(path)}', FooterTone.done);
      }
    } catch (_) {
      _setStatus('Could not save the .twistx file.', FooterTone.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _saveToProject() {
    final ws = ref.read(workspaceProvider.notifier);
    for (final s in _sessions) {
      final clear =
          s.grid.isIdentity &&
          s.grid.interpolation == ChristieWarpInterpolation.bezier;
      ws.setChristieWarp(s.node.id, clear ? null : s.grid);
      s.dirty = false;
    }
    setState(() {});
    _setStatus(
      _isWall
          ? 'Saved all ${_sessions.length} warp grids to .pgrid project.'
          : 'Saved warp grid to .pgrid project.',
      FooterTone.done,
    );
  }

  Future<void> _uploadC4tw() async {
    final s = _active;
    setState(() => _busy = true);
    try {
      final path = await ref.read(projectOpenDialogProvider)(
        title: 'Apply Christie Warp Map (.c4tw)',
        filterLabel: 'Christie Warp Map',
        extension: 'c4tw',
      );
      if (path == null || !mounted) return;
      final file = File(path);
      if (await file.length() > ChristieWarpMap.maxBytes) {
        throw const FormatException('C4TW file is too large.');
      }
      final map = ChristieWarpMap.parse(await file.readAsBytes());
      final slots = await s.transport.freeHttpC4twSlots(s.node);
      if (!mounted) return;
      if (slots.isEmpty) {
        _setStatus(
          'No free warp slot is available on the projector.',
          FooterTone.failed,
        );
        return;
      }
      final slot = await showDialog<int>(
        context: context,
        builder: (context) => ConfirmDialog<int>(
          icon: Icons.upload_file_outlined,
          title: 'Upload C4TW warp map',
          subtitle:
              'Choose an empty slot on ${s.node.name} (${s.node.ipAddress}).',
          actions: [
            const ConfirmAction(label: 'Cancel', value: -1),
            for (final slotIdx in slots)
              ConfirmAction(
                label: 'Slot $slotIdx',
                value: slotIdx,
                kind: ConfirmActionKind.filled,
              ),
          ],
        ),
      );
      if (slot == null || slot < 0 || !mounted) return;
      final label = _fileName(path)
          .replaceFirst(RegExp(r'\.c4tw$', caseSensitive: false), '');
      await s.transport.applyHttpC4twMap(s.node, map, slot, label);
      await _refreshSessionState(s);
      _setStatus('Uploaded "$label" to slot $slot.', FooterTone.done);
    } on FormatException catch (e) {
      _setStatus(e.message, FooterTone.failed);
    } on StateError catch (e) {
      _setStatus(e.message, FooterTone.failed);
    } catch (_) {
      _setStatus('Failed to upload C4TW file.', FooterTone.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmClose() async {
    if (!_anyDirty) {
      Navigator.of(context).pop();
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (_) => ConfirmDialog<String>(
        icon: Icons.save_outlined,
        title: 'Unsaved warp changes',
        subtitle: _isWall
            ? 'Save the edited Christie wall control grids to the project before closing?'
            : 'Save this Christie Twist control grid to the project before closing?',
        escapeValue: 'cancel',
        actions: const [
          ConfirmAction(label: 'Discard', value: 'discard'),
          ConfirmAction(label: 'Cancel', value: 'cancel'),
          ConfirmAction(
            label: 'Save to project',
            value: 'save',
            kind: ConfirmActionKind.filled,
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'save') {
      _saveToProject();
      Navigator.of(context).pop();
    } else if (action == 'discard') {
      Navigator.of(context).pop();
    }
  }

  static String _fileName(String path) => path.split(RegExp(r'[/\\]')).last;

  // ── UI Build ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final s = _active;
    return PopScope(
      canPop: !_anyDirty && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) unawaited(_confirmClose());
      },
      child: Dialog(
        clipBehavior: Clip.antiAlias,
        backgroundColor: DialogSurfaces.of(context).body,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: _isWall
                ? ChristieWarpDialog.wallMaxWidth
                : ChristieWarpDialog.maxWidth,
            maxHeight: _isWall
                ? ChristieWarpDialog.wallMaxHeight
                : ChristieWarpDialog.maxHeight,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DialogTitleBar(
                icon: Icons.grid_4x4,
                title: _isWall
                    ? 'Christie Warp & Twist — Wall (${_sessions.length} projectors)'
                    : 'Christie Warp & Twist',
                projectorId: _active.node.id,
                closeEnabled: !_busy,
                onClose: _confirmClose,
              ),
              if (_isWall) _buildWallProjectorStrip(context),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                  child: GeometrySplit(
                    builder: (compact) => (
                      _buildCanvasCard(context, compact),
                      _buildControlsCard(context),
                    ),
                  ),
                ),
              ),
              DialogFooter(
                message: _busy || _anyLiveSyncing
                    ? SentRightAwayNote(
                        loading: true,
                        text: _statusMessage ?? 'Communicating with projector…',
                      )
                    : _statusMessage != null
                    ? SentRightAwayNote(text: _statusMessage, tone: _statusTone)
                    : SentRightAwayNote(
                        text: _anyDirty
                            ? 'Unsaved edits, ${s.grid.interpolation.label} interpolation'
                            : s.transport.liveTransportSummary,
                      ),
                actions: [
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: OutlinedButton(
                      style: RingFocus.style(),
                      onPressed: _busy ? null : _confirmClose,
                      child: const Text('Close'),
                    ),
                  ),
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: FilledButton.icon(
                      key: const ValueKey('christie-warp-save-project'),
                      style: RingFocus.style(),
                      onPressed: _busy || !_anyDirty ? null : _saveToProject,
                      icon: const Icon(Icons.save_outlined, size: 16),
                      label: Text(
                        _isWall ? 'Save all to project' : 'Save to project',
                      ),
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

  Widget _buildWallProjectorStrip(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final t = AppText.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      decoration: BoxDecoration(
        color: DialogSurfaces.of(context).soft,
        border: Border(
          bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                spacing: 6,
                children: [
                  for (var i = 0; i < _sessions.length; i++)
                    ChoiceChip(
                      key: ValueKey('christie-wall-tab-$i'),
                      selected: i == _activeIndex,
                      visualDensity: VisualDensity.compact,
                      avatar: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _sessions[i].online
                              ? sc.success
                              : cs.outlineVariant,
                        ),
                      ),
                      label: Text(
                        '${i + 1} · ${_sessions[i].node.name}'
                        '${_sessions[i].dirty ? ' •' : ''}',
                      ),
                      onSelected: _busy ? null : (_) => _setActiveProjector(i),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Overlap % selector (matches Twist PlanarHOverlap)
          Text('Overlap', style: t.caption),
          const SizedBox(width: 6),
          SizedBox(
            width: 82,
            child: AppDropdown<int>(
              key: const ValueKey('christie-wall-overlap'),
              value: _hOverlapPercent.round(),
              items: [
                for (final pct in [0, 5, 10, 15, 20, 25, 30])
                  AppDropdownItem<int>(value: pct, label: '$pct%'),
                if (![
                  0,
                  5,
                  10,
                  15,
                  20,
                  25,
                  30,
                ].contains(_hOverlapPercent.round()))
                  AppDropdownItem<int>(
                    value: _hOverlapPercent.round(),
                    label: '${_hOverlapPercent.round()}%',
                  ),
              ],
              onChanged: (v) => setState(() {
                _hOverlapPercent = v.toDouble();
                _vOverlapPercent = v.toDouble();
              }),
            ),
          ),
          const SizedBox(width: 8),
          SegmentedButton<bool>(
            key: const ValueKey('christie-warp-focus-toggle'),
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            segments: const [
              ButtonSegment<bool>(value: false, label: Text('Wall')),
              ButtonSegment<bool>(value: true, label: Text('Focus')),
            ],
            selected: {_focusActiveTile},
            onSelectionChanged: (sel) => setState(() {
              _focusActiveTile = sel.first;
              _zoom = 1.0;
              _pan = Offset.zero;
            }),
          ),
        ],
      ),
    );
  }

  Widget _buildCanvasCard(BuildContext context, bool compact) {
    final s = _active;
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final folded = s.grid.hasFoldedCells;
    final divider = Divider(
      height: 1,
      thickness: 1,
      color: cs.outlineVariant.withValues(alpha: 0.6),
    );
    final selLabel = switch (s.selected.length) {
      0 => '${s.grid.columns}×${s.grid.rows}',
      1 => () {
        final c = s.grid.coordsOf(s.selected.single);
        return 'C${c.col + 1} · R${c.row + 1}';
      }(),
      final n => '$n points',
    };

    final w = ChristieTwistGrid.formatNumber(s.grid.width);
    final h = ChristieTwistGrid.formatNumber(s.grid.height);
    final maxZoom = _isWall
        ? ChristieWallWarpCanvas.maxZoom
        : ChristieWarpCanvas.maxZoom;

    return DialogCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 46,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Flexible(
                    child: CardPill(
                      _isWall ? '${_activeIndex + 1} · $selLabel' : selLabel,
                      selected: s.selected.isNotEmpty,
                    ),
                  ),
                  const Spacer(),
                  FreeGridIconButton(
                    icon: FreeGridIcons.undo,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Undo (Ctrl+Z)',
                    onPressed: s.undoStack.isNotEmpty ? _undo : null,
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.redo,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Redo (Ctrl+Shift+Z)',
                    onPressed: s.redoStack.isNotEmpty ? _redo : null,
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.mirrorHorizontally,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Mirror horizontally',
                    onPressed: s.grid.isIdentity
                        ? null
                        : () => _commitGrid(s.grid.mirrorHorizontal()),
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.mirrorVertically,
                    size: 28,
                    iconSize: 16,
                    quarterTurns: 1,
                    tooltip: 'Mirror vertically',
                    onPressed: s.grid.isIdentity
                        ? null
                        : () => _commitGrid(s.grid.mirrorVertical()),
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.resetPositions,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Reset all points',
                    onPressed: s.grid.isIdentity
                        ? null
                        : () => _commitGrid(s.grid.resetAll()),
                  ),
                  const SizedBox(width: 4),
                  FreeGridIconButton(
                    icon: FreeGridIcons.zoomOut,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Zoom out',
                    onPressed: _zoom > ChristieWarpCanvas.minZoom
                        ? () => setState(() {
                            _zoom = (_zoom / 1.25).clamp(
                              ChristieWarpCanvas.minZoom,
                              maxZoom,
                            );
                            if (_zoom <= 1.0) _pan = Offset.zero;
                          })
                        : null,
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.fitPanel,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Fit view (0)',
                    onPressed: (_zoom != 1.0 || _pan != Offset.zero)
                        ? () => setState(() {
                            _zoom = 1.0;
                            _pan = Offset.zero;
                          })
                        : null,
                  ),
                  FreeGridIconButton(
                    icon: FreeGridIcons.zoomIn,
                    size: 28,
                    iconSize: 16,
                    tooltip: 'Zoom in',
                    onPressed: _zoom < maxZoom
                        ? () => setState(() {
                            _zoom = (_zoom * 1.25).clamp(
                              ChristieWarpCanvas.minZoom,
                              maxZoom,
                            );
                          })
                        : null,
                  ),
                ],
              ),
            ),
          ),
          divider,
          Expanded(
            child: _isWall
                ? ChristieWallWarpCanvas(
                    key: const ValueKey('christie-wall-warp-canvas'),
                    tiles: [
                      for (var i = 0; i < _sessions.length; i++)
                        ChristieWallTile(
                          index: i,
                          id: _sessions[i].node.id,
                          label: _sessions[i].node.name,
                          grid: _sessions[i].grid,
                          col: _sessions[i].col,
                          row: _sessions[i].row,
                          online: _sessions[i].online,
                          dirty: _sessions[i].dirty,
                        ),
                    ],
                    activeTileIndex: _activeIndex,
                    selectedPoints: s.selected,
                    hOverlapPercent: _hOverlapPercent,
                    vOverlapPercent: _vOverlapPercent,
                    focusActiveTile: _focusActiveTile,
                    zoom: _zoom,
                    pan: _pan,
                    focusNode: _canvasFocus,
                    enabled: !_busy,
                    onActiveTileChanged: _setActiveProjector,
                    onZoomPanChanged: (z, p) => setState(() {
                      _zoom = z;
                      _pan = p;
                    }),
                    onSelectionChanged: (next) => setState(() {
                      _active.selected = next;
                      _syncPointFields();
                    }),
                    onDragStart: _onDragStart,
                    onDragDelta: _onDragDelta,
                    onDragEnd: _onDragEnd,
                    onNudge: (delta) {
                      if (_active.selected.isNotEmpty) {
                        _commitGrid(
                          _active.grid.movePoints(_active.selected, delta),
                        );
                      }
                    },
                    onUndo: _undo,
                    onRedo: _redo,
                    onSelectAll: () => setState(() {
                      _active.selected = {
                        for (var i = 0; i < _active.grid.count; i++) i,
                      };
                      _syncPointFields();
                    }),
                    onClearSelection: () =>
                        setState(() => _active.selected = const {}),
                    onFit: () => setState(() {
                      _zoom = 1.0;
                      _pan = Offset.zero;
                    }),
                    onToggleFocusActive: () => setState(() {
                      _focusActiveTile = !_focusActiveTile;
                      _zoom = 1.0;
                      _pan = Offset.zero;
                    }),
                  )
                : ChristieWarpCanvas(
                    key: const ValueKey('christie-warp-canvas'),
                    grid: s.grid,
                    selected: s.selected,
                    zoom: _zoom,
                    pan: _pan,
                    focusNode: _canvasFocus,
                    enabled: !_busy,
                    onZoomPanChanged: (z, p) => setState(() {
                      _zoom = z;
                      _pan = p;
                    }),
                    onSelectionChanged: (next) => setState(() {
                      s.selected = next;
                      _syncPointFields();
                    }),
                    onDragStart: _onDragStart,
                    onDragDelta: _onDragDelta,
                    onDragEnd: _onDragEnd,
                    onNudge: (delta) {
                      if (s.selected.isNotEmpty) {
                        _commitGrid(s.grid.movePoints(s.selected, delta));
                      }
                    },
                    onUndo: _undo,
                    onRedo: _redo,
                    onSelectAll: () => setState(() {
                      s.selected = {for (var i = 0; i < s.grid.count; i++) i};
                      _syncPointFields();
                    }),
                    onClearSelection: () =>
                        setState(() => s.selected = const {}),
                    onFit: () => setState(() {
                      _zoom = 1.0;
                      _pan = Offset.zero;
                    }),
                  ),
          ),
          divider,
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6,
              children: [
                GeometryLegend(
                  items: [
                    const (LegendMark.panel, 'Nominal panel'),
                    (
                      LegendMark.image,
                      '${s.grid.interpolation.label} warped grid',
                    ),
                  ],
                  trailing: Text(
                    '$w×$h · ${s.profile.platformLabel} · ${(_zoom * 100).round()}%',
                    style: t.monoSmall,
                  ),
                ),
                if (folded)
                  Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 15,
                        color: cs.error,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Grid has folded cells — undo or move the highlighted point.',
                          style: t.caption.copyWith(color: cs.error),
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          final idx = s.grid.firstFoldedPointIndex;
                          if (idx != null) {
                            setState(() {
                              s.selected = {idx};
                              _syncPointFields();
                            });
                          }
                        },
                        child: const Text('Show point'),
                      ),
                    ],
                  )
                else if (!compact)
                  Text(
                    _isWall
                        ? 'Click any projector tile or press Tab to switch · F focus active · Arrows 1 px · Shift 10 px · Alt 0.1 px'
                        : 'Drag points or box-select · Arrows 1 px · Shift 10 px · Alt 0.1 px · Wheel zoom',
                    style: t.caption,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlsCard(BuildContext context) {
    final s = _active;
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final slotState = s.slotState;
    final doc = _document;
    final onlineCount = _sessions.where((x) => x.online).length;

    return ControlsCard(
      groups: [
        // 0. Wall-wide batch actions (only shown when editing 2+ projectors)
        if (_isWall)
          ControlsGroup(
            header: ControlsGroupHeader(
              title: 'Wall batch (${_sessions.length} projectors)',
              range: '$onlineCount online',
            ),
            rows: [
              Row(
                spacing: 6,
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('christie-warp-recall-all'),
                      onPressed: _busy || _anyLiveSyncing || onlineCount == 0
                          ? null
                          : _recallAllProjectors,
                      icon: const Icon(Icons.download_outlined, size: 15),
                      label: const Text('Recall All'),
                    ),
                  ),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const ValueKey('christie-warp-apply-all'),
                      onPressed: _busy || _anyLiveSyncing || onlineCount == 0
                          ? null
                          : _applyAllProjectors,
                      icon: const Icon(Icons.publish_outlined, size: 15),
                      label: const Text('Apply All'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              OutlinedButton.icon(
                key: const ValueKey('christie-warp-test-grid-all'),
                onPressed: _busy || onlineCount == 0
                    ? null
                    : _toggleTestGridAll,
                icon: const Icon(Icons.grid_on, size: 15),
                label: const Text('Toggle test grid on all projectors'),
              ),
            ],
          ),

        // 1. Projector Slots & Live Transport (TCP 3002 + TCP 3003)
        ControlsGroup(
          header: ControlsGroupHeader(
            title: _isWall ? '${s.node.name} · slot' : 'Projector warp slot',
            trailing: FreeGridIconButton(
              icon: FreeGridIcons.reload,
              tooltip: 'Refresh slots (TCP 3002 / 3003)',
              size: 28,
              iconSize: 16,
              onPressed: !s.online || s.loadingSlots || _busy
                  ? null
                  : () => _refreshSessionState(s),
            ),
          ),
          rows: [
            if (!s.online)
              Text(
                'Projector is offline. You can still edit and save .twistx / .pgrid offline.',
                style: t.description,
              )
            else ...[
              AppDropdown<int>(
                key: const ValueKey('christie-warp-slot-dropdown'),
                value: slotState?.activeSlot,
                hintText: s.loadingSlots
                    ? 'Reading WRP+SLCT…'
                    : 'No warp slots reported',
                items: [
                  for (final opt in slotState?.options ?? const [])
                    AppDropdownItem<int>(value: opt.index, label: opt.label),
                ],
                onChanged:
                    slotState != null &&
                        slotState.writable &&
                        !_busy &&
                        !s.loadingSlots
                    ? _selectSlot
                    : null,
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text('Alignment test grid (ITP)', style: t.body),
                  ),
                  AppSwitch(
                    switchKey: const ValueKey('christie-warp-test-grid'),
                    value: slotState?.testGridOn ?? false,
                    fitHeight: 30,
                    onChanged: _busy || s.loadingSlots ? null : _toggleTestGrid,
                  ),
                ],
              ),
              if (s.transport.supportsLivePort3003) ...[
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'On-screen reticle (TCP 3003)',
                        style: t.body,
                      ),
                    ),
                    AppSwitch(
                      switchKey: const ValueKey('christie-warp-reticle'),
                      value: _reticleOn,
                      fitHeight: 30,
                      onChanged: _busy || s.loadingSlots
                          ? null
                          : _toggleReticle,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Auto-apply to slot ${s.targetSlot}',
                        style: t.body,
                      ),
                    ),
                    AppSwitch(
                      switchKey: const ValueKey('christie-warp-auto-apply'),
                      value: s.autoApply,
                      fitHeight: 30,
                      onChanged: _busy || s.loadingSlots
                          ? null
                          : _toggleAutoApply,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      flex: 5,
                      child: AppDropdown<int>(
                        key: const ValueKey('christie-warp-target-slot'),
                        value: s.availableSlotIndices.contains(s.targetSlot)
                            ? s.targetSlot
                            : s.availableSlotIndices.first,
                        items: [
                          for (final idx in s.availableSlotIndices)
                            AppDropdownItem<int>(
                              value: idx,
                              label: () {
                                final opt = s.slotOptionFor(idx);
                                return opt == null
                                    ? 'Slot $idx (Empty)'
                                    : 'Slot $idx (${opt.label})';
                              }(),
                            ),
                        ],
                        onChanged: _busy || s.loadingSlots
                            ? null
                            : _selectTargetSlot,
                      ),
                    ),
                    Expanded(
                      flex: 4,
                      child: TextField(
                        key: const ValueKey('christie-warp-slot-name'),
                        controller: _slotNameController,
                        enabled: !_busy,
                        style: t.body,
                        onChanged: (v) => s.slotName = v,
                        decoration: dialogFieldDecoration(
                          context,
                          hintText: 'Slot name',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const ValueKey('christie-warp-recall'),
                        onPressed: _busy || s.loadingSlots || s.liveSyncing
                            ? null
                            : _recallTargetSlot,
                        icon: const Icon(Icons.download_outlined, size: 16),
                        label: Text('Recall Slot ${s.targetSlot}'),
                      ),
                    ),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        key: const ValueKey('christie-warp-send-projector'),
                        onPressed: _busy || s.loadingSlots || s.liveSyncing
                            ? null
                            : _sendToTargetSlot,
                        icon: const Icon(Icons.publish_outlined, size: 16),
                        label: Text('Apply Slot ${s.targetSlot}'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: DialogSurfaces.of(context).soft,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.5),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    s.deviceInfo != null
                        ? Icons.bolt
                        : s.transport.supportsLivePort3003
                        ? Icons.lan_outlined
                        : Icons.usb_off_outlined,
                    size: 15,
                    color: s.deviceInfo != null ? sc.success : t.secondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.deviceInfo != null
                          ? 'TCP ${s.profile.twistPort} connected'
                                '${s.deviceInfo!.geometryVersion != null ? ' · geometry v${s.deviceInfo!.geometryVersion}' : ''}'
                                '${s.deviceInfo!.hasResolution ? ' · ${s.deviceInfo!.width}×${s.deviceInfo!.height}' : ''}'
                          : s.transport.supportsLivePort3003
                          ? 'TCP ${s.profile.twistPort} Twist JSON-RPC ready'
                          : 'TCP 3002 slot & grid mode',
                      style: t.caption,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),

        // 2. Grid Dimensions & Line / Warp Interpolation Mode (Bezier / Linear)
        ControlsGroup(
          header: ControlsGroupHeader(
            title: 'Control grid',
            range: '${s.grid.columns} × ${s.grid.rows}',
          ),
          rows: [
            SegmentedTabs<ChristieWarpInterpolation>(
              key: const ValueKey('christie-warp-interpolation'),
              dense: true,
              enabled: !_busy,
              selected: s.grid.interpolation,
              onChanged: (mode) => _commitGrid(s.grid.withInterpolation(mode)),
              tabs: const [
                SegmentedTab(
                  value: ChristieWarpInterpolation.bezier,
                  label: 'Bezier',
                ),
                SegmentedTab(
                  value: ChristieWarpInterpolation.linear,
                  label: 'Linear',
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (cols, rows) in _presetSizes)
                  ChoiceChip(
                    label: Text('$cols×$rows'),
                    selected: s.grid.columns == cols && s.grid.rows == rows,
                    visualDensity: VisualDensity.compact,
                    onSelected: _busy
                        ? null
                        : (_) => _commitGrid(s.grid.resample(cols, rows)),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: _DimensionStepper(
                    label: 'Cols',
                    value: s.grid.columns,
                    min: ChristieTwistGrid.minDimension,
                    max: ChristieTwistGrid.maxDimension,
                    onChanged: _busy
                        ? null
                        : (v) => _commitGrid(s.grid.resample(v, s.grid.rows)),
                  ),
                ),
                Expanded(
                  child: _DimensionStepper(
                    label: 'Rows',
                    value: s.grid.rows,
                    min: ChristieTwistGrid.minDimension,
                    max: ChristieTwistGrid.maxDimension,
                    onChanged: _busy
                        ? null
                        : (v) =>
                              _commitGrid(s.grid.resample(s.grid.columns, v)),
                  ),
                ),
              ],
            ),
          ],
        ),

        // 3. Selected Point(s)
        ControlsGroup(
          header: ControlsGroupHeader(
            title: 'Selected points',
            range: '${s.selected.length} / ${s.grid.count}',
          ),
          rows: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _MiniAction(
                  label: 'Corners',
                  onPressed: () => setState(() {
                    s.selected = s.grid.cornerIndices;
                    _syncPointFields();
                  }),
                ),
                _MiniAction(
                  label: 'Row',
                  onPressed: s.selected.isEmpty
                      ? null
                      : () {
                          final r = s.grid.coordsOf(s.selected.first).row;
                          setState(() {
                            s.selected = s.grid.rowIndices(r);
                            _syncPointFields();
                          });
                        },
                ),
                _MiniAction(
                  label: 'Col',
                  onPressed: s.selected.isEmpty
                      ? null
                      : () {
                          final c = s.grid.coordsOf(s.selected.first).col;
                          setState(() {
                            s.selected = s.grid.colIndices(c);
                            _syncPointFields();
                          });
                        },
                ),
                _MiniAction(
                  label: 'All',
                  onPressed: () => setState(() {
                    s.selected = {for (var i = 0; i < s.grid.count; i++) i};
                    _syncPointFields();
                  }),
                ),
                _MiniAction(
                  label: 'Reset',
                  onPressed: s.selected.isEmpty
                      ? null
                      : () => _commitGrid(s.grid.resetPoints(s.selected)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (s.selected.length == 1) ...[
              Builder(
                builder: (context) {
                  final delta = s.grid.deltaAt(s.selected.single);
                  return Text(
                    'Offset: ΔX ${ChristieTwistGrid.formatNumber(delta.dx)} px · '
                    'ΔY ${ChristieTwistGrid.formatNumber(delta.dy)} px',
                    style: t.monoSmall,
                  );
                },
              ),
              const SizedBox(height: 6),
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: LabeledField(
                      label: 'X (px)',
                      child: TextField(
                        key: const ValueKey('christie-warp-point-x'),
                        controller: _xController,
                        style: monoFieldStyle,
                        decoration: dialogFieldDecoration(context),
                        onSubmitted: (_) => _applyTypedPoint(),
                      ),
                    ),
                  ),
                  Expanded(
                    child: LabeledField(
                      label: 'Y (px)',
                      child: TextField(
                        key: const ValueKey('christie-warp-point-y'),
                        controller: _yController,
                        style: monoFieldStyle,
                        decoration: dialogFieldDecoration(context),
                        onSubmitted: (_) => _applyTypedPoint(),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.tonal(
                  onPressed: _applyTypedPoint,
                  child: const Text('Apply point'),
                ),
              ),
            ] else if (s.selected.length > 1) ...[
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: LabeledField(
                      label: 'Shift ΔX (px)',
                      child: TextField(
                        controller: _dxController,
                        style: monoFieldStyle,
                        decoration: dialogFieldDecoration(context),
                        onSubmitted: (_) => _applyTypedShift(),
                      ),
                    ),
                  ),
                  Expanded(
                    child: LabeledField(
                      label: 'Shift ΔY (px)',
                      child: TextField(
                        controller: _dyController,
                        style: monoFieldStyle,
                        decoration: dialogFieldDecoration(context),
                        onSubmitted: (_) => _applyTypedShift(),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.tonal(
                  onPressed: _applyTypedShift,
                  child: const Text('Shift selected'),
                ),
              ),
            ] else
              Text(
                'Click a point or drag a selection box on the canvas.',
                style: t.description,
              ),
          ],
        ),

        // 4. Christie Twist Files (.twistx & legacy .c4tw)
        ControlsGroup(
          header: ControlsGroupHeader(
            title: _isWall
                ? 'Wall Twist file (.twistx)'
                : 'Christie Twist file',
            range: _documentPath != null
                ? _fileName(_documentPath!)
                : '.twistx',
          ),
          rows: [
            if (!_isWall && doc != null && doc.sets.length > 1) ...[
              AppDropdown<int>(
                key: const ValueKey('christie-warp-set-dropdown'),
                value: _activeSetIndex,
                items: [
                  for (final set in doc.sets)
                    AppDropdownItem<int>(
                      value: set.index,
                      label: set.displayLabel,
                    ),
                ],
                onChanged: _busy ? null : _switchDocumentSet,
              ),
              const SizedBox(height: 8),
            ],
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('christie-warp-open-twistx'),
                    onPressed: _busy ? null : _openTwistx,
                    icon: const Icon(Icons.folder_open, size: 16),
                    label: const Text('Open .twistx'),
                  ),
                ),
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('christie-warp-save-twistx'),
                    onPressed: _busy ? null : _saveTwistx,
                    icon: const Icon(Icons.download_outlined, size: 16),
                    label: const Text('Save .twistx'),
                  ),
                ),
              ],
            ),
            if (s.profile.supportsHttpC4tw && s.online) ...[
              const SizedBox(height: 6),
              OutlinedButton.icon(
                onPressed: _busy ? null : _uploadC4tw,
                icon: const Icon(Icons.upload_file_outlined, size: 16),
                label: const Text('Upload .c4tw (HTTP 80)…'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _DimensionStepper extends StatelessWidget {
  const _DimensionStepper({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: DialogSurfaces.of(context).soft,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Row(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text(label, style: t.caption),
          ),
          const Spacer(),
          IconButton(
            icon: const Icon(Icons.remove, size: 15),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            onPressed: onChanged != null && value > min
                ? () => onChanged!(value - 1)
                : null,
          ),
          PopupMenuButton<int>(
            enabled: onChanged != null,
            padding: EdgeInsets.zero,
            tooltip: 'Pick $label ($min–$max)',
            initialValue: value,
            onSelected: onChanged,
            itemBuilder: (_) => [
              for (var v = min; v <= max; v++)
                PopupMenuItem<int>(
                  value: v,
                  height: 30,
                  child: Text('$v', style: t.monoSmall),
                ),
            ],
            child: SizedBox(
              width: 24,
              child: Text(
                '$value',
                textAlign: TextAlign.center,
                style: t.monoSmall,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add, size: 15),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            onPressed: onChanged != null && value < max
                ? () => onChanged!(value + 1)
                : null,
          ),
        ],
      ),
    );
  }
}

class _MiniAction extends StatelessWidget {
  const _MiniAction({required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton(
    style: OutlinedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      minimumSize: const Size(0, 28),
    ),
    onPressed: onPressed,
    child: Text(label),
  );
}
