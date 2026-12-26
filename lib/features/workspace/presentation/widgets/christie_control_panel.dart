import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/panel_item_face.dart';
import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';
import 'christie_controls.dart';
import 'christie_settings_dialog.dart';
import 'common/app_dropdown.dart';
import 'common/confirm_dialog.dart';
import 'common/segmented_tabs.dart';
import 'common/status_pill.dart';
import 'confirm_projector_command.dart';
import 'control_bar/control_bar_parts.dart';
import 'control_bar/control_bar_scroll.dart';
import 'control_bar/control_bar_tab_row.dart' show PanelRoundButton;
import 'projector_lens_step.dart';
import 'projector_pattern_grid.dart';

/// Compact Christie operator panel styled to match the Control Bar's card
/// layout. Firmware-specific editors remain in dialogs.
class ChristieControlBar extends ConsumerStatefulWidget {
  const ChristieControlBar({super.key, required this.nodes});
  final List<ProjectorNode> nodes;
  @override
  ConsumerState<ChristieControlBar> createState() => _ChristieControlBarState();
}

class _ChristieControlBarState extends ConsumerState<ChristieControlBar> {
  static const _codes = [
    'OSD',
    'SIN',
    'ITP',
    'LAS+POWR',
    'LPP',
    'LAS+MODE',
    'LAS+STAT',
    'LAS+REDP',
    'LAS+GRNP',
    'LAS+BLUP',
    'LHO',
    'LVO',
    'FCS',
    'ZOM',
    'LCB+HOME',
    'LCB',
    'LCB+LOCK',
  ];

  final Map<String, Map<String, dynamic>> _controls = {};
  final Map<String, Map<String, Map<String, dynamic>>> _capabilities = {};
  String? _targetId;
  String? _message;
  String? _groupFailure;
  int _generation = 0;
  int _tabIndex = 0;
  late final int _session;
  Timer? _selectionLoad;
  bool _motionInFlight = false;
  VoidCallback? _stopContinuousOnDispose;
  List<ProjectorNode> _continuousNodes = const [];
  bool _loading = false;
  bool _busy = false;
  double? _laserDraft;
  final Map<String, double> _rgbDrafts = {};

  bool get _mixed =>
      widget.nodes.any((n) => n.brand != ProjectorBrand.christie);

  ProjectorNode? get _target => _mixed
      ? null
      : widget.nodes.where((n) => n.id == _targetId).firstOrNull ??
            widget.nodes.where(_online).firstOrNull ??
            widget.nodes.firstOrNull;

  bool _online(ProjectorNode node) =>
      node.connectionStatus == ConnectionStatus.connected ||
      node.connectionStatus == ConnectionStatus.unprotected;

  bool _enabled(String code) =>
      !_busy &&
      !_loading &&
      !_mixed &&
      _capabilities.values.any(
        (controls) =>
            controls[code]?['enabled'] == true &&
            controls[code]?['access'] == 2,
      );

  @override
  void initState() {
    super.initState();
    _session = ref.read(workspaceProvider.notifier).sessionId;
    _load();
  }

  @override
  void didUpdateWidget(covariant ChristieControlBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nodes.length != widget.nodes.length ||
        widget.nodes.any((node) {
          final old = oldWidget.nodes.where((n) => n.id == node.id).firstOrNull;
          return old == null ||
              old.brand != node.brand ||
              old.powerStatus != node.powerStatus ||
              old.connectionStatus != node.connectionStatus ||
              old.ipAddress != node.ipAddress ||
              old.port != node.port ||
              old.login != node.login ||
              old.password != node.password;
        })) {
      _selectionLoad?.cancel();
      ++_generation; // Discard results for the previous selection immediately.
      _loading = true;
      _selectionLoad = Timer(const Duration(milliseconds: 180), () {
        if (mounted) {
          setState(() {
            _load();
          });
        }
      });
    }
  }

  @override
  void dispose() {
    _selectionLoad?.cancel();
    _stopContinuousOnDispose?.call();
    _stopContinuousOnDispose = null;
    super.dispose();
  }

  Future<void> _load() async {
    _selectionLoad?.cancel();
    if (ref.read(workspaceProvider.notifier).sessionId != _session) return;
    final generation = ++_generation;
    final node = _target;
    _controls.clear();
    _capabilities.clear();
    _laserDraft = null;
    _rgbDrafts.clear();
    _message = null;
    final targets = _mixed
        ? <ProjectorNode>[]
        : widget.nodes.where(_online).toList();
    _loading = targets.isNotEmpty;
    if (!_loading) return;
    final notifier = ref.read(workspaceProvider.notifier);
    final results = await Future.wait(
      targets.map((target) async {
        final controls = await Future.wait(
          _codes.map((code) async {
            try {
              return MapEntry(
                code,
                await notifier.readChristieControl(target, code),
              );
            } catch (_) {
              return MapEntry<String, Map<String, dynamic>>(code, {});
            }
          }),
        );
        return MapEntry(
          target.id,
          Map<String, Map<String, dynamic>>.fromEntries(controls),
        );
      }),
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _capabilities.addEntries(results);
      _controls.addAll(_capabilities[node?.id] ?? {});
      _loading = false;
      if (_controls.values.every((c) => c.isEmpty)) {
        _message = 'Cannot read projector settings';
      }
    });
  }

  Future<void> _run(Future<bool> Function() action) async {
    setState(() {
      _busy = true;
      _message = null;
      _groupFailure = null;
    });
    try {
      final success = await action();
      if (mounted) {
        await _load();
        if (mounted) {
          setState(
            () => _message = success
                ? null
                : _groupFailure ??
                      'Command not confirmed — check the projector',
          );
        }
      }
    } catch (_) {
      if (mounted) setState(() => _message = 'Failed to send command');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _common(String command) => _run(() async {
    await sendSelectedCommand(context, ref, command);
    return true; // Individual results are recorded in the existing event log.
  });

  void _set(String code, Object? value) {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (_mixed || nodes.isEmpty) return;
    _run(
      () => _forNodes(
        nodes,
        (node) => ref
            .read(workspaceProvider.notifier)
            .setChristieControl(node, code, value),
      ),
    );
  }

  Future<bool> _forNodes(
    List<ProjectorNode> nodes,
    Future<bool> Function(ProjectorNode) send,
  ) async {
    // Snapshot targets at the click; send concurrently and isolate failures.
    final outcomes = await Future.wait(
      nodes.map((node) async {
        try {
          return node.brand == ProjectorBrand.christie && await send(node);
        } catch (_) {
          return false;
        }
      }),
    );
    final failed = [
      for (var i = 0; i < nodes.length; i++)
        if (!outcomes[i]) nodes[i].ipAddress,
    ];
    if (failed.isNotEmpty) {
      _groupFailure =
          'Accepted: ${nodes.length - failed.length}/${nodes.length}. Not confirmed: ${failed.join(', ')}';
    }
    return failed.isEmpty;
  }

  Future<bool> _move(String code, int direction, int step) async {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (_mixed || nodes.isEmpty || _busy || _loading || _motionInFlight) {
      return false;
    }
    _motionInFlight = true;
    final generation = _generation;
    _groupFailure = null;
    try {
      final success = await _forNodes(nodes, (node) async {
        final notifier = ref.read(workspaceProvider.notifier);
        if (notifier.sessionId != _session) return false;
        // Native relative lens step (`LMV+*STP`) over TCP 3002, with automatic
        // absolute coordinate fallback in ChristieDriver.
        final ok = await notifier.stepChristieLens(
          node,
          code,
          direction * step,
        );
        if (ok && mounted && generation == _generation) {
          try {
            final updated = await notifier.readChristieControl(node, code);
            if (mounted && generation == _generation) {
              _capabilities[node.id]?[code] = updated;
              if (node.id == _target?.id) _controls[code] = updated;
            }
          } catch (_) {
            // Keep UI responsive if position readback fails.
          }
        }
        return ok;
      });
      if (mounted && generation == _generation) {
        setState(() => _message = success ? null : _groupFailure);
      }
      return success;
    } finally {
      _motionInFlight = false;
    }
  }

  Future<bool> _startContinuousMove(String code, int direction) async {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (_mixed || nodes.isEmpty || _busy || _loading) return false;
    final notifier = ref.read(workspaceProvider.notifier);
    if (notifier.sessionId != _session) return false;
    _continuousNodes = nodes;
    _stopContinuousOnDispose = () {
      for (final node in nodes) {
        unawaited(notifier.stopChristieContinuousLens(node, code));
      }
    };
    final outcomes = await Future.wait(
      nodes.map((node) async {
        try {
          return node.brand == ProjectorBrand.christie &&
              await notifier.startChristieContinuousLens(node, code, direction);
        } catch (_) {
          return false;
        }
      }),
    );
    final anyStarted = outcomes.any((ok) => ok);
    if (!anyStarted) {
      _continuousNodes = const [];
      _stopContinuousOnDispose = null;
    }
    return anyStarted;
  }

  Future<void> _stopContinuousMove(String code) async {
    final nodes = _continuousNodes;
    _continuousNodes = const [];
    _stopContinuousOnDispose = null;
    if (nodes.isEmpty) return;
    final notifier = ref.read(workspaceProvider.notifier);
    final generation = _generation;
    await Future.wait(
      nodes.map((node) async {
        try {
          await notifier.stopChristieContinuousLens(node, code);
        } catch (_) {}
      }),
    );
    if (!mounted || generation != _generation) return;
    await Future.wait(
      nodes.map((node) async {
        try {
          final updated = await notifier.readChristieControl(node, code);
          if (mounted && generation == _generation) {
            _capabilities[node.id]?[code] = updated;
            if (node.id == _target?.id) _controls[code] = updated;
          }
        } catch (_) {}
      }),
    );
    if (mounted && generation == _generation) setState(() {});
  }

  Future<void> _dialog(String code, String title) async {
    final node = _target;
    if (node == null) return;
    await showDialog<void>(
      context: context,
      builder: (_) => ChristieMenuDialog(node: node, code: code, title: title),
    );
    if (mounted) {
      setState(() {
        _load();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final node = _target;
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final sc = AppStatusColors.of(context);

    if (_mixed) {
      return ControlBarScroll(
        children: [
          _commonPowerCard(),
          ControlBarCard(
            icon: Icons.info_outline,
            title: 'Mixed brands selected',
            child: Text(
              'Common Power and Shutter commands apply to all selected projectors. '
              'Select Panasonic or Christie projectors separately for brand-specific controls.',
              style: t.description,
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ControlBarMetrics.gutter,
            10,
            ControlBarMetrics.gutter,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              if (node != null)
                Row(
                  children: [
                    if (widget.nodes.length == 1) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _online(node) ? sc.success : t.tertiary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              node.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.body.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              node.ipAddress,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.monoSmall,
                            ),
                          ],
                        ),
                      ),
                    ] else
                      Expanded(
                        child: AppDropdown<String>(
                          value: node.id,
                          height: ControlBarMetrics.commandButtonHeight,
                          radius: commandButtonRadius,
                          valueInset: pillDropdownValueInset,
                          semanticLabel: 'Readings / individual settings',
                          items: [
                            for (final n in widget.nodes)
                              AppDropdownItem(
                                value: n.id,
                                label: '${n.name} · ${n.ipAddress}',
                              ),
                          ],
                          onChanged: _busy
                              ? null
                              : (id) => setState(() {
                                  _targetId = id;
                                  _load();
                                }),
                        ),
                      ),
                    const SizedBox(width: 8),
                    PanelRoundButton(
                      icon: Icons.refresh,
                      tooltip: 'Refresh settings',
                      onPressed: _loading || _busy
                          ? null
                          : () => setState(() {
                              _load();
                            }),
                    ),
                  ],
                ),
              SegmentedTabs<int>(
                key: const ValueKey('christie-control-tabs'),
                dense: true,
                selected: _tabIndex,
                onChanged: (i) => setState(() => _tabIndex = i),
                tabs: const [
                  SegmentedTab(value: 0, label: 'General'),
                  SegmentedTab(value: 1, label: 'Lens'),
                  SegmentedTab(value: 2, label: 'Light'),
                  SegmentedTab(value: 3, label: 'Settings'),
                ],
              ),
              if (_loading || _busy)
                const LinearProgressIndicator(minHeight: 2)
              else
                const SizedBox(height: 2),
              if (_message != null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: cs.error.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: cs.error.withValues(alpha: 0.35)),
                  ),
                  child: Text(
                    _message!,
                    style: t.caption.copyWith(color: cs.error),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: IndexedStack(
            index: _tabIndex,
            children: [_main(), _lens(), _light(), _settings()],
          ),
        ),
      ],
    );
  }

  Widget _commonPowerCard({bool includeOsd = false}) {
    final onColor = AppStatusColors.of(context).success;
    final offColor = Theme.of(context).colorScheme.error;
    final t = AppText.of(context);
    final ready = !_busy && widget.nodes.any(_online);
    final powerOn =
        widget.nodes.isNotEmpty &&
        widget.nodes.every(
          (n) => n.powerStatus == PowerStatus.on && _online(n),
        );
    final standby =
        widget.nodes.isNotEmpty &&
        widget.nodes.every(
          (n) => n.powerStatus == PowerStatus.standby && _online(n),
        );
    final shutterOpen =
        widget.nodes.isNotEmpty &&
        widget.nodes.every(
          (n) => n.shutterStatus == ShutterStatus.open && _online(n),
        );
    final shutterClosed =
        widget.nodes.isNotEmpty &&
        widget.nodes.every(
          (n) => n.shutterStatus == ShutterStatus.closed && _online(n),
        );
    final osdOn = _controls['OSD']?['value'] == true;
    final osdOff = _controls['OSD']?['value'] == false;

    Widget rowBtn({
      required String label,
      required IconData icon,
      required Color iconColor,
      required VoidCallback? onPressed,
      bool active = false,
    }) => CommandButton(
      label: label,
      icon: icon,
      iconColor: iconColor,
      alignStart: true,
      mark: active ? PanelButtonMark.current : null,
      onPressed: onPressed,
    );

    return ControlBarCard(
      padding: const EdgeInsets.symmetric(
        horizontal: ControlBarMetrics.cardPadding,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CommandRow(
            label: 'Power',
            first: rowBtn(
              label: 'On',
              icon: Icons.power_settings_new,
              iconColor: onColor,
              active: powerOn,
              onPressed: ready ? () => _common('PON') : null,
            ),
            second: rowBtn(
              label: 'Standby',
              icon: Icons.bedtime_outlined,
              iconColor: offColor,
              active: standby,
              onPressed: ready ? () => _common('POF') : null,
            ),
          ),
          const CardRowDivider(),
          CommandRow(
            label: 'Shutter',
            first: rowBtn(
              label: 'Open',
              icon: Icons.visibility_outlined,
              iconColor: onColor,
              active: shutterOpen,
              onPressed: ready ? () => _common('OSH:0') : null,
            ),
            second: rowBtn(
              label: 'Close',
              icon: Icons.visibility_off_outlined,
              iconColor: offColor,
              active: shutterClosed,
              onPressed: ready ? () => _common('OSH:1') : null,
            ),
          ),
          if (includeOsd) ...[
            const CardRowDivider(),
            CommandRow(
              label: 'OSD',
              first: rowBtn(
                label: 'Show',
                icon: Icons.subtitles_outlined,
                iconColor: onColor,
                active: osdOn,
                onPressed: _enabled('OSD') ? () => _set('OSD', true) : null,
              ),
              second: rowBtn(
                label: 'Hide',
                icon: Icons.subtitles_off_outlined,
                iconColor: offColor,
                active: osdOff,
                onPressed: _enabled('OSD') ? () => _set('OSD', false) : null,
              ),
            ),
          ],
          if (widget.nodes.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                'Commands → all ${widget.nodes.length} selected',
                style: t.caption,
              ),
            ),
        ],
      ),
    );
  }

  Widget _main() {
    final t = AppText.of(context);
    final node = _target;
    return ControlBarScroll(
      children: [
        _commonPowerCard(includeOsd: true),
        ControlBarCard(
          icon: Icons.input,
          title: 'Input',
          trailing: node == null ? null : SignalPill(node: node),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              _input(),
              if (node != null)
                Text('Selected input: ${node.input}', style: t.description),
            ],
          ),
        ),
        ControlBarCard(
          icon: Icons.light_mode_outlined,
          title: 'Master brightness',
          trailing: Text(_laserLabel ?? '—', style: t.monoSmall),
          child: _laser(),
        ),
        ControlBarCard(
          icon: Icons.grid_on,
          title: 'Test pattern',
          child: _patterns(),
        ),
      ],
    );
  }

  List<Map> _choices(String code) =>
      (_controls[code]?['list'] as List? ?? []).whereType<Map>().toList();

  Widget _input() {
    final options = _choices('SIN');
    final value = _controls['SIN']?['value'];
    final enabledIds = {
      for (final o in options)
        if (o['enabled'] != false) o['idx'],
    };
    return AppDropdown<Object>(
      key: ValueKey('${_target?.id}:$value:${options.length}'),
      value: options.any((o) => o['idx'] == value) ? value : null,
      hintText: 'No data',
      height: ControlBarMetrics.commandButtonHeight,
      radius: commandButtonRadius,
      valueInset: pillDropdownValueInset,
      items: [
        for (final o in options)
          AppDropdownItem<Object>(
            value: o['idx'] as Object,
            label: o['text']?.toString() ?? '${o['idx']}',
          ),
      ],
      onChanged: _enabled('SIN')
          ? (v) {
              if (enabledIds.contains(v)) _set('SIN', v);
            }
          : null,
    );
  }

  bool get _lampProjector => _controls['LPP']?['value'] is num;
  String get _powerCode => _lampProjector ? 'LPP' : 'LAS+POWR';

  String? get _laserLabel {
    final raw =
        _laserDraft ?? (_controls[_powerCode]?['value'] as num?)?.toDouble();
    return raw == null
        ? '—'
        : '${(raw / (_lampProjector ? 1 : 10)).toStringAsFixed(1)} %';
  }

  Widget _laser() {
    final c = _controls[_powerCode];
    final min = (c?['min'] as num?)?.toDouble();
    final max = (c?['max'] as num?)?.toDouble();
    final raw = _laserDraft ?? (c?['value'] as num?)?.toDouble();
    final valid = min != null && max != null && max > min && raw != null;
    return Row(
      children: [
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(
              min: valid ? min : 0,
              max: valid ? max : 1000,
              value: valid ? raw.clamp(min, max) : 0,
              label: _laserLabel,
              onChanged: valid && _enabled(_powerCode)
                  ? (v) => setState(() => _laserDraft = v.roundToDouble())
                  : null,
            ),
          ),
        ),
        const SizedBox(width: 8),
        CommandButton(
          label: 'Set',
          tonal: true,
          onPressed: _enabled(_powerCode) && _laserDraft != null
              ? () => _set(_powerCode, _laserDraft!.round())
              : null,
        ),
      ],
    );
  }

  bool get _allManual =>
      !_mixed &&
      widget.nodes.isNotEmpty &&
      widget.nodes.every(
        (n) => _capabilities[n.id]?['LAS+MODE']?['value'] == 1,
      );

  bool _modeAvailable(int value) =>
      _enabled('LAS+MODE') &&
      _capabilities.values.any(
        (c) => (c['LAS+MODE']?['list'] as List? ?? []).whereType<Map>().any(
          (option) => option['idx'] == value && option['enabled'] != false,
        ),
      );

  Widget _light() {
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    if (_lampProjector) {
      return ControlBarScroll(
        children: [
          ControlBarCard(
            icon: Icons.lightbulb_outline,
            title: 'Lamp power',
            trailing: Text(_laserLabel ?? '—', style: t.monoSmall),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                _laser(),
                Text(
                  'Lamp settings apply to the reference projector. Available options are read from its firmware.',
                  style: t.description,
                ),
                CommandButton(
                  label: 'Lamp settings / BrightSelect',
                  icon: Icons.settings_outlined,
                  onPressed: _busy || _loading
                      ? null
                      : () => _dialog('MMM+LAMP', 'Lamp settings'),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final modes = widget.nodes
        .map((n) => _capabilities[n.id]?['LAS+MODE']?['value'])
        .toSet();
    final mode = modes.length == 1 ? modes.single : null;
    final (statusLabel, statusColor) = switch ((modes.length > 1, mode)) {
      (true, _) => ('Mixed', sc.warning),
      (false, 3) => ('LiteLOC', sc.success),
      (false, 1) => ('Manual RGB', cs.primary),
      _ => ('Unavailable', t.tertiary),
    };

    return ControlBarScroll(
      children: [
        ControlBarCard(
          icon: Icons.light_mode_outlined,
          title: 'Light output',
          trailing: StatusPill(label: statusLabel, color: statusColor, dot: true),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: CommandButton(
                      label: 'LiteLOC on',
                      icon: Icons.auto_mode,
                      mark: mode == 3 ? PanelButtonMark.current : null,
                      onPressed: _modeAvailable(3)
                          ? () => _set('LAS+MODE', 3)
                          : null,
                    ),
                  ),
                  Expanded(
                    child: CommandButton(
                      label: 'Manual RGB',
                      icon: Icons.tune,
                      mark: mode == 1 ? PanelButtonMark.current : null,
                      onPressed: _modeAvailable(1)
                          ? () => _set('LAS+MODE', 1)
                          : null,
                    ),
                  ),
                ],
              ),
              if (widget.nodes.length > 1)
                Text(
                  'Commands → all ${widget.nodes.length} selected',
                  style: t.caption,
                ),
              Text(
                'LiteLOC automatically maintains light output and color. Manual RGB disables LiteLOC for individual color adjustment.',
                style: t.description,
              ),
            ],
          ),
        ),
        ControlBarCard(
          icon: Icons.brightness_6,
          title: 'Master brightness',
          trailing: Text(_laserLabel ?? '—', style: t.monoSmall),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              _laser(),
              Text(
                'Master brightness scales all three color levels.',
                style: t.description,
              ),
            ],
          ),
        ),
        ControlBarCard(
          icon: Icons.palette_outlined,
          title: 'Color levels',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              if (!_allManual)
                Text(
                  'Select Manual RGB on all selected projectors to edit color levels.',
                  style: t.description,
                ),
              _rgb('LAS+REDP', 'Red', Colors.redAccent),
              _rgb('LAS+GRNP', 'Green', Colors.greenAccent),
              _rgb('LAS+BLUP', 'Blue', Colors.blueAccent),
              Text(
                'Values are laser setpoints, not measured brightness. Each color is applied separately.',
                style: t.caption,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _rgb(String code, String label, Color color) {
    final t = AppText.of(context);
    final control = _controls[code];
    final min = (control?['min'] as num?)?.toDouble();
    final max = (control?['max'] as num?)?.toDouble();
    final value = _rgbDrafts[code] ?? (control?['value'] as num?)?.toDouble();
    final valid = min != null && max != null && min < max && value != null;
    final enabled = valid && _allManual && _enabled(code);
    void draft(double next) => setState(
      () => _rgbDrafts[code] = next.clamp(min!, max!).roundToDouble(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                style: t.label,
              ),
            ),
            Text(
              value == null ? '—' : '${(value / 10).toStringAsFixed(1)} %',
              style: t.monoSmall,
            ),
          ],
        ),
        Row(
          children: [
            PanelRoundButton(
              icon: Icons.remove,
              tooltip: '$label −0.1%',
              onPressed: enabled && value > min ? () => draft(value - 1) : null,
            ),
            Expanded(
              child: Slider(
                key: ValueKey('rgb-$code'),
                activeColor: color,
                min: valid ? min : 0,
                max: valid ? max : 1000,
                value: valid ? value.clamp(min, max) : 0,
                label: value == null
                    ? null
                    : '${(value / 10).toStringAsFixed(1)} %',
                onChanged: enabled ? draft : null,
              ),
            ),
            PanelRoundButton(
              icon: Icons.add,
              tooltip: '$label +0.1%',
              onPressed: enabled && value < max ? () => draft(value + 1) : null,
            ),
            const SizedBox(width: 6),
            IconButton.filledTonal(
              tooltip: 'Apply $label',
              icon: const Icon(Icons.check, size: 18),
              onPressed: enabled && _rgbDrafts.containsKey(code)
                  ? () => _set(code, _rgbDrafts[code]!.round())
                  : null,
            ),
          ],
        ),
      ],
    );
  }

  Widget _patterns() {
    final t = AppText.of(context);
    final choices = _choices('ITP');
    if (choices.isEmpty) {
      return Text('No patterns available', style: t.description);
    }
    // The firmware supplies the IDs, labels and availability. Icons illustrate
    // the documented pattern types; no label is used to construct a command.
    const icons = {
      0: Icons.block,
      1: Icons.grid_4x4,
      2: Icons.gradient,
      3: Icons.crop_square,
      4: Icons.square,
      5: Icons.square,
      6: Icons.grid_on,
      8: Icons.flip,
      9: Icons.view_column,
      10: Icons.palette_outlined,
      11: Icons.gradient,
      12: Icons.horizontal_rule,
      13: Icons.view_week,
      14: Icons.texture,
      15: Icons.grid_4x4,
      16: Icons.texture,
      21: Icons.center_focus_strong,
    };
    return ProjectorPatternGrid(
      patterns: choices.map((o) {
        final id = o['idx'];
        return (
          label: id == 0 ? 'Off' : o['text']?.toString() ?? '$id',
          preview: _patternPreview(id, icons[id] ?? Icons.pattern),
          active: _controls['ITP']?['value'] == id,
          onPressed: _enabled('ITP') && o['enabled'] != false
              ? () => _set('ITP', id)
              : null,
          onSecondaryTapDown: null,
        );
      }).toList(),
    );
  }

  Widget _patternPreview(Object? id, IconData fallback) {
    const assets = {
      1: 'tp_crosshatch',
      3: 'tp_white',
      5: 'tp_black',
      9: 'tp_colorbar_vert',
      10: 'tp_colorbar_horiz',
      15: 'tp_crosshatch',
      21: 'tp_focus',
    };
    final asset = assets[id];
    if (asset != null) {
      return SvgPicture.asset(
        'assets/icons/test_patterns/$asset.svg',
        width: 24,
        height: 20,
      );
    }
    if (id == 2 || id == 4 || id == 11 || id == 12 || id == 13) {
      return Container(
        width: 28,
        height: 20,
        decoration: BoxDecoration(
          border: Border.all(color: Colors.grey),
          color: id == 4 ? Colors.grey : null,
          gradient: id == 4
              ? null
              : LinearGradient(
                  begin: id == 13 ? Alignment.topCenter : Alignment.centerLeft,
                  end: id == 13
                      ? Alignment.bottomCenter
                      : Alignment.centerRight,
                  colors: id == 11
                      ? [Colors.red, Colors.green, Colors.blue, Colors.white]
                      : [Colors.black, Colors.white],
                ),
        ),
      );
    }
    return Icon(fallback, size: 20);
  }

  Widget _lens() {
    final t = AppText.of(context);
    final node = _target;
    final locked = _allLocked(true);
    final unlocked = _allLocked(false);

    return ControlBarScroll(
      children: [
        ControlBarCard(
          icon: Icons.open_with,
          title: 'Lens',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              PanelRoundButton(
                icon: Icons.home_outlined,
                tooltip: 'Home position',
                onPressed: _enabled('LCB+HOME') ? _home : null,
              ),
              PanelRoundButton(
                icon: locked ? Icons.lock : Icons.lock_open_outlined,
                tooltip: locked ? 'Unlock lens motors' : 'Lock lens motors',
                filled: locked,
                onPressed: _enabled('LCB+LOCK')
                    ? () => _set('LCB+LOCK', !locked)
                    : null,
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (node != null && _online(node) && node.lensThrowRatio != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      Expanded(child: Text('Throw ratio', style: t.description)),
                      Text(node.lensThrowRatio!, style: t.monoSmall),
                    ],
                  ),
                ),
              Center(
                child: Column(
                  spacing: 5,
                  children: [
                    for (final speed in ['fast', 'normal', 'slow'])
                      _arrow('up', speed, 'LVO', 1),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 3,
                      children: [
                        for (final speed in ['fast', 'normal', 'slow'])
                          _arrow('left', speed, 'LHO', -1),
                        const SizedBox(width: 12),
                        for (final speed in ['slow', 'normal', 'fast'])
                          _arrow('right', speed, 'LHO', 1),
                      ],
                    ),
                    for (final speed in ['slow', 'normal', 'fast'])
                      _arrow('down', speed, 'LVO', -1),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Center(
                child: Text(
                  'H: ${_controls['LHO']?['value'] ?? '—'}    V: ${_controls['LVO']?['value'] ?? '—'}',
                  style: t.monoSmall,
                ),
              ),
              const SizedBox(height: 4),
              Center(
                child: Text(
                  'Click to step · hold for continuous move',
                  style: t.caption,
                ),
              ),
              const SizedBox(height: 12),
              const CardRowDivider(),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: Text('Focus', style: t.body.copyWith(fontWeight: FontWeight.w500))),
                  Text('${_controls['FCS']?['value'] ?? '—'}', style: t.monoSmall),
                ],
              ),
              const SizedBox(height: 8),
              _adjustment('FCS', 'Focus'),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: Text('Zoom', style: t.body.copyWith(fontWeight: FontWeight.w500))),
                  Text('${_controls['ZOM']?['value'] ?? '—'}', style: t.monoSmall),
                ],
              ),
              const SizedBox(height: 8),
              _adjustment('ZOM', 'Zoom'),
              const SizedBox(height: 14),
              const CardRowDivider(),
              const SizedBox(height: 12),
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: CommandButton(
                      label: 'Lock',
                      icon: Icons.lock_outline,
                      mark: locked ? PanelButtonMark.current : null,
                      onPressed: _enabled('LCB+LOCK')
                          ? () => _set('LCB+LOCK', true)
                          : null,
                    ),
                  ),
                  Expanded(
                    child: CommandButton(
                      label: 'Unlock',
                      icon: Icons.lock_open,
                      mark: unlocked ? PanelButtonMark.current : null,
                      onPressed: _enabled('LCB+LOCK')
                          ? () => _set('LCB+LOCK', false)
                          : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: CommandButton(
                      label: 'Calibration',
                      icon: Icons.tune,
                      onPressed: _enabled('LCB')
                          ? () => _lensAction(
                              'LCB',
                              'Calibrate lenses?',
                              'Calibrate',
                            )
                          : null,
                    ),
                  ),
                  Expanded(
                    child: CommandButton(
                      label: 'Precise',
                      icon: Icons.settings_outlined,
                      onPressed: _busy ? null : () => _dialog('@lens', 'Lens'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  bool _allLocked(bool locked) =>
      widget.nodes.isNotEmpty &&
      widget.nodes.every(
        (n) => _capabilities[n.id]?['LCB+LOCK']?['value'] == locked,
      );

  Widget _adjustment(String code, String label) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    spacing: 3,
    children: [
      for (final speed in ['fast', 'normal', 'slow'])
        _arrow('left', speed, code, -1, label: '$label decrease', size: 36),
      const SizedBox(width: 12),
      for (final speed in ['slow', 'normal', 'fast'])
        _arrow('right', speed, code, 1, label: '$label increase', size: 36),
    ],
  );

  Widget _arrow(
    String direction,
    String speed,
    String code,
    int sign, {
    String? label,
    double size = 38,
  }) {
    final step = switch (speed) {
      'slow' => 1,
      'fast' => 100,
      _ => 10,
    };
    final name =
        label ?? '${direction[0].toUpperCase()}${direction.substring(1)}';
    final suffix = switch (speed) {
      'slow' => ' fine (1)',
      'fast' => ' coarse (100)',
      _ => '',
    };
    final selectionKey = widget.nodes
        .map(
          (n) =>
              '${n.id}:${n.ipAddress}:${n.powerStatus}:${n.connectionStatus}',
        )
        .join('|');
    return ProjectorLensStep(
      key: ValueKey('$selectionKey:$code:$sign:$step'),
      direction: direction,
      speed: speed,
      label: '$name$suffix',
      size: size,
      enabled: _enabled(code),
      onStep: () => _move(code, sign, step),
      onHoldStart: () => _startContinuousMove(code, sign),
      onHoldStop: () => _stopContinuousMove(code),
    );
  }

  Future<void> _home() => _lensAction('LCB+HOME', 'Move lenses home?', 'Home');

  Future<void> _lensAction(String code, String title, String action) async {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (_mixed || nodes.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => ConfirmDialog<bool>(
        icon: code == 'LCB+HOME' ? Icons.home_outlined : Icons.tune,
        escapeValue: false,
        title: title,
        subtitle:
            'The image position will change on all selected projectors.',
        targets: [
          for (final n in nodes)
            ConfirmTarget(model: n.name, address: n.ipAddress),
        ],
        actions: [
          const ConfirmAction(label: 'Cancel', value: false),
          ConfirmAction(
            label: action,
            value: true,
            kind: ConfirmActionKind.filled,
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      _run(
        () => _forNodes(
          nodes,
          (node) => ref
              .read(workspaceProvider.notifier)
              .setChristieControl(node, code, null),
        ),
      );
    }
  }

  Widget _settings() {
    final cs = Theme.of(context).colorScheme;
    final singleOnline =
        widget.nodes.length == 1 && _target != null && _online(_target!);

    Widget menuButton(String label, IconData icon, String code) => CommandButton(
      label: label,
      icon: icon,
      alignStart: true,
      tooltipWhenCut: true,
      onPressed: _busy ? null : () => _dialog(code, label),
    );

    return ControlBarScroll(
      children: [
        ControlBarCard(
          icon: Icons.tune,
          title: 'Projector menus',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Row(
                spacing: 8,
                children: [
                  Expanded(child: menuButton('Image', Icons.image_outlined, 'MMM+IMGS')),
                  Expanded(child: menuButton('Color', Icons.palette_outlined, 'MMM+CAXY')),
                ],
              ),
              Row(
                spacing: 8,
                children: [
                  Expanded(child: menuButton('Laser', Icons.light_mode_outlined, 'MMM+LGHT')),
                  Expanded(child: menuButton('Geometry', Icons.grid_4x4, 'MMM+GEOM')),
                ],
              ),
              Row(
                spacing: 8,
                children: [
                  Expanded(child: menuButton('Convergence', Icons.layers_outlined, 'MMM+CONF')),
                  Expanded(child: menuButton('System', Icons.settings_outlined, 'MMM+SETT')),
                ],
              ),
              menuButton('Orientation / inputs', Icons.screen_rotation, '@main'),
            ],
          ),
        ),
        ControlBarCard(
          icon: Icons.lan_outlined,
          title: 'Device & network',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              CommandButton(
                label: 'Change IP address',
                icon: Icons.lan_outlined,
                alignStart: true,
                onPressed: _busy || !singleOnline
                    ? null
                    : () async {
                        final node = _target;
                        if (node == null) return;
                        await showDialog<void>(
                          context: context,
                          barrierDismissible: false,
                          builder: (_) =>
                              ChristieSettingsDialog(node: node, reset: false),
                        );
                        if (mounted) {
                          setState(() {
                            _load();
                          });
                        }
                      },
              ),
              CommandButton(
                label: 'Web interface',
                icon: Icons.open_in_browser,
                alignStart: true,
                onPressed: _busy || _target == null
                    ? null
                    : () async {
                        final node = _target;
                        if (node == null) return;
                        try {
                          await openChristieWeb(node);
                        } catch (_) {
                          if (mounted) {
                            setState(
                              () => _message = 'Could not open the browser',
                            );
                          }
                        }
                      },
              ),
              CommandButton(
                label: 'Factory reset',
                icon: Icons.restart_alt,
                iconColor: cs.error,
                alignStart: true,
                onPressed: _busy || !singleOnline
                    ? null
                    : () async {
                        final node = _target;
                        if (node == null) return;
                        await showDialog<void>(
                          context: context,
                          barrierDismissible: false,
                          builder: (_) =>
                              ChristieSettingsDialog(node: node, reset: true),
                        );
                        if (mounted) {
                          setState(() {
                            _load();
                          });
                        }
                      },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
