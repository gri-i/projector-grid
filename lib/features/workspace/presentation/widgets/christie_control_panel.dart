import 'projector_pattern_grid.dart';
import 'projector_control_style.dart';
import 'confirm_projector_command.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';
import 'christie_controls.dart';
import 'projector_lens_step.dart';
import 'christie_settings_dialog.dart';

/// The compact operator panel. Firmware-specific editors stay in dialogs.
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
  late final int _session;
  Timer? _selectionLoad;
  bool _motionInFlight = false;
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
    var moved = 0;
    _groupFailure = null;
    try {
      final success = await _forNodes(nodes, (node) async {
        final notifier = ref.read(workspaceProvider.notifier);
        // Use a fresh position on each click, never a stale displayed position.
        final c = await notifier.readChristieControl(node, code);
        if (notifier.sessionId != _session ||
            c['value'] is! num ||
            c['min'] is! num ||
            c['max'] is! num ||
            c['enabled'] != true) {
          return false;
        }
        final value = ((c['value'] as num) + direction * step).clamp(
          c['min'] as num,
          c['max'] as num,
        );
        if (value == c['value']) return true;
        moved++;
        final ok = await notifier.setChristieControl(node, code, value);
        if (ok && mounted && generation == _generation) {
          final updated = await notifier.readChristieControl(node, code);
          if (mounted && generation == _generation) {
            _capabilities[node.id]?[code] = updated;
            if (node.id == _target?.id) _controls[code] = updated;
          }
        }
        return ok;
      });
      if (mounted && generation == _generation) {
        setState(() => _message = success ? null : _groupFailure);
      }
      return success && moved > 0;
    } finally {
      _motionInFlight = false;
    }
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
    final theme = Theme.of(context);
    final node = _target;
    return Container(
      width: 320,
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(
          left: BorderSide(color: theme.dividerColor.withValues(alpha: .2)),
        ),
      ),
      child: DefaultTabController(
        length: 4,
        child: Column(
          children: [
            ProjectorControlHeader(
              brand: _mixed ? 'Panasonic + Christie' : 'Christie',
              count: widget.nodes.length,
              trailing: IconButton(
                tooltip: 'Refresh settings',
                onPressed: _loading || _busy
                    ? null
                    : () => setState(() {
                        _load();
                      }),
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ),
            if (!_mixed && node != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: widget.nodes.length == 1
                    ? Row(
                        children: [
                          Icon(
                            Icons.circle,
                            size: 7,
                            color: _online(node) ? Colors.green : Colors.grey,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '${node.name}\n${node.ipAddress}',
                              style: theme.textTheme.bodySmall,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      )
                    : DropdownButtonFormField<String>(
                        key: ValueKey(node.id),
                        initialValue: node.id,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'Readings / individual settings',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                        items: widget.nodes
                            .map(
                              (n) => DropdownMenuItem(
                                value: n.id,
                                child: Text(
                                  '${n.name} · ${n.ipAddress}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: _busy
                            ? null
                            : (id) => setState(() {
                                _targetId = id;
                                _load();
                              }),
                      ),
              ),
            if (_loading || _busy)
              const LinearProgressIndicator(minHeight: 2)
            else
              const SizedBox(height: 2),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  _message!,
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            if (_mixed)
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    ..._commonControls(),
                    const SizedBox(height: 16),
                    const Text(
                      'Common commands for all selected projectors. Select one brand for other controls.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              )
            else ...[
              Container(
                height: 38,
                color: theme.colorScheme.surfaceContainerHighest,
                child: const TabBar(
                  labelPadding: EdgeInsets.zero,
                  tabs: [
                    Tab(text: 'General'),
                    Tab(text: 'Lens'),
                    Tab(text: 'Light'),
                    Tab(text: 'Settings'),
                  ],
                ),
              ),
              Expanded(
                child: TabBarView(
                  children: [_main(), _lens(), _light(), _settings()],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _heading(String title, IconData icon, {String? trailing}) =>
      ProjectorControlSection(title, icon, trailing: trailing);

  Widget _pair(Widget left, Widget right) => Row(
    children: [
      Expanded(child: left),
      const SizedBox(width: 8),
      Expanded(child: right),
    ],
  );

  Widget _button(
    String label,
    IconData icon,
    VoidCallback? action, {
    bool active = false,
  }) => ProjectorControlButton(label, icon, action, active: active);

  List<Widget> _commonControls() {
    final ready = !_busy && widget.nodes.any(_online);
    final powerOn = widget.nodes.every(
      (n) => n.powerStatus == PowerStatus.on && _online(n),
    );
    final standby = widget.nodes.every(
      (n) => n.powerStatus == PowerStatus.standby && _online(n),
    );
    final shutterOpen = widget.nodes.every(
      (n) => n.shutterStatus == ShutterStatus.open && _online(n),
    );
    final shutterClosed = widget.nodes.every(
      (n) => n.shutterStatus == ShutterStatus.closed && _online(n),
    );
    return [
      _heading(
        'Power',
        Icons.power_settings_new,
        trailing: widget.nodes.length > 1
            ? 'All selected'
            : _target?.powerStatus.label,
      ),
      _pair(
        _button(
          'On',
          Icons.power_settings_new,
          ready ? () => _common('PON') : null,
          active: powerOn,
        ),
        _button(
          'Standby',
          Icons.power_settings_new,
          ready ? () => _common('POF') : null,
          active: standby,
        ),
      ),
      _heading(
        'Shutter',
        Icons.camera,
        trailing: widget.nodes.length > 1 ? 'All selected' : null,
      ),
      _pair(
        _button(
          'Open',
          Icons.visibility_outlined,
          ready ? () => _common('OSH:0') : null,
          active: shutterOpen,
        ),
        _button(
          'Close',
          Icons.visibility_off_outlined,
          ready ? () => _common('OSH:1') : null,
          active: shutterClosed,
        ),
      ),
    ];
  }

  Widget _main() => ListView(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
    children: [
      ..._commonControls(),
      if (widget.nodes.length > 1)
        Padding(
          padding: const EdgeInsets.only(top: 14),
          child: Text(
            'Commands → all ${widget.nodes.length} selected',
            style: const TextStyle(fontSize: 11),
          ),
        ),
      _heading('OSD', Icons.menu_open),
      _pair(
        _button(
          'Show',
          Icons.subtitles_outlined,
          _enabled('OSD') ? () => _set('OSD', true) : null,
          active: _controls['OSD']?['value'] == true,
        ),
        _button(
          'Hide',
          Icons.subtitles_off_outlined,
          _enabled('OSD') ? () => _set('OSD', false) : null,
          active: _controls['OSD']?['value'] == false,
        ),
      ),
      _heading('Input', Icons.input),
      _input(),
      if (_target != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'Selected input: ${_target!.input}\n${_online(_target!) ? _target!.signal : 'SIGNAL UNKNOWN'}',
            style: TextStyle(
              fontSize: 12,
              color: !_online(_target!) || _target!.signal == 'SIGNAL UNKNOWN'
                  ? Colors.orangeAccent
                  : _target!.powerStatus == PowerStatus.on &&
                        (_target!.signal == 'NO SIGNAL' ||
                            _target!.signal.startsWith('PARTIAL SIGNAL'))
                  ? Colors.redAccent
                  : null,
            ),
          ),
        ),
      _heading(
        'Master brightness',
        Icons.light_mode_outlined,
        trailing: _laserLabel,
      ),
      _laser(),
      _heading('Test pattern', Icons.grid_4x4),
      _patterns(),
    ],
  );

  List<Map> _choices(String code) =>
      (_controls[code]?['list'] as List? ?? []).whereType<Map>().toList();

  Widget _input() {
    final options = _choices('SIN');
    final value = _controls['SIN']?['value'];
    return DropdownButtonFormField<Object>(
      key: ValueKey('${_target?.id}:$value:${options.length}'),
      initialValue: options.any((o) => o['idx'] == value) ? value : null,
      isExpanded: true,
      hint: const Text('No data', style: TextStyle(fontSize: 12)),
      decoration: const InputDecoration(
        isDense: true,
        contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: OutlineInputBorder(),
      ),
      items: options
          .map(
            (o) => DropdownMenuItem<Object>(
              value: o['idx'],
              enabled: o['enabled'] != false,
              child: Text(
                o['text']?.toString() ?? '${o['idx']}',
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          )
          .toList(),
      onChanged: _enabled('SIN') ? (v) => _set('SIN', v) : null,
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
        SizedBox(
          width: 44,
          child: IconButton.filledTonal(
            tooltip: 'Apply master brightness',
            icon: const Icon(Icons.check, size: 18),
            onPressed: _enabled(_powerCode) && _laserDraft != null
                ? () => _set(_powerCode, _laserDraft!.round())
                : null,
          ),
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
    if (_lampProjector) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _heading(
            'Lamp power',
            Icons.lightbulb_outline,
            trailing: _laserLabel,
          ),
          _laser(),
          const SizedBox(height: 16),
          const Text(
            'Lamp settings apply to the reference projector. Available options are read from its firmware.',
          ),
          _button(
            'Lamp settings / BrightSelect',
            Icons.settings,
            _busy || _loading
                ? null
                : () => _dialog('MMM+LAMP', 'Lamp settings'),
          ),
        ],
      );
    }
    final modes = widget.nodes
        .map((n) => _capabilities[n.id]?['LAS+MODE']?['value'])
        .toSet();
    final mode = modes.length == 1 ? modes.single : null;
    final status = modes.length > 1
        ? 'Mixed modes'
        : mode == 3
        ? 'LiteLOC enabled'
        : mode == 1
        ? 'Manual RGB'
        : 'Mode unavailable';
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        _heading('Light output', Icons.light_mode_outlined),
        Text(status, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        _pair(
          _button(
            'LiteLOC on',
            Icons.auto_mode,
            _modeAvailable(3) ? () => _set('LAS+MODE', 3) : null,
            active: mode == 3,
          ),
          _button(
            'Manual RGB',
            Icons.tune,
            _modeAvailable(1) ? () => _set('LAS+MODE', 1) : null,
            active: mode == 1,
          ),
        ),
        if (widget.nodes.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Commands → all ${widget.nodes.length} selected',
              style: const TextStyle(fontSize: 11),
            ),
          ),
        const Padding(
          padding: EdgeInsets.only(top: 10),
          child: Text(
            'LiteLOC automatically maintains light output and color. Manual RGB disables LiteLOC for individual color adjustment.',
            style: TextStyle(fontSize: 11),
          ),
        ),
        _heading(
          'Master brightness',
          Icons.brightness_6,
          trailing: _laserLabel,
        ),
        _laser(),
        const Text(
          'Master brightness scales all three color levels.',
          style: TextStyle(fontSize: 11),
        ),
        if (!_allManual)
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Text(
              'Select Manual RGB on all selected projectors to edit color levels.',
              style: TextStyle(fontSize: 11),
            ),
          ),
        _rgb('LAS+REDP', 'Red', Colors.redAccent),
        _rgb('LAS+GRNP', 'Green', Colors.greenAccent),
        _rgb('LAS+BLUP', 'Blue', Colors.blueAccent),
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            'Values are laser setpoints, not measured brightness. Each color is applied separately.',
            style: TextStyle(fontSize: 11),
          ),
        ),
      ],
    );
  }

  Widget _rgb(String code, String label, Color color) {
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
      children: [
        _heading(
          label,
          Icons.circle,
          trailing: value == null
              ? '—'
              : '${(value / 10).toStringAsFixed(1)} %',
        ),
        Row(
          children: [
            IconButton(
              tooltip: '$label −0.1%',
              icon: const Icon(Icons.remove, size: 18),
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
            IconButton(
              tooltip: '$label +0.1%',
              icon: const Icon(Icons.add, size: 18),
              onPressed: enabled && value < max ? () => draft(value + 1) : null,
            ),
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
    final choices = _choices('ITP');
    if (choices.isEmpty) {
      return const Text(
        'No patterns available',
        style: TextStyle(fontSize: 12),
      );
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

  Widget _lens() => ListView(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
    children: [
      if (_target case final node?
          when _online(node) && node.lensThrowRatio != null)
        ProjectorControlSection(
          'Throw ratio',
          Icons.info_outline,
          trailing: node.lensThrowRatio,
        ),
      _heading(
        'Lens shift',
        Icons.open_with,
        trailing: widget.nodes.length > 1 ? 'All selected' : null,
      ),
      const Text(
        'Fine / normal / coarse · hold to repeat',
        style: TextStyle(fontSize: 11),
      ),
      const SizedBox(height: 12),
      Center(
        child: Column(
          children: [
            for (final speed in ['fast', 'normal', 'slow'])
              _arrow('up', speed, 'LVO', 1),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final speed in ['fast', 'normal', 'slow'])
                  _arrow('left', speed, 'LHO', -1),
                const SizedBox(width: 24),
                for (final speed in ['slow', 'normal', 'fast'])
                  _arrow('right', speed, 'LHO', 1),
              ],
            ),
            for (final speed in ['slow', 'normal', 'fast'])
              _arrow('down', speed, 'LVO', -1),
          ],
        ),
      ),
      Center(
        child: Text(
          'H: ${_controls['LHO']?['value'] ?? '—'}    V: ${_controls['LVO']?['value'] ?? '—'}',
          style: const TextStyle(fontSize: 11),
        ),
      ),
      _heading(
        'Focus',
        Icons.center_focus_strong,
        trailing: '${_controls['FCS']?['value'] ?? '—'}',
      ),
      _adjustment('FCS', 'Focus'),
      _heading(
        'Zoom',
        Icons.zoom_in,
        trailing: '${_controls['ZOM']?['value'] ?? '—'}',
      ),
      _adjustment('ZOM', 'Zoom'),
      const SizedBox(height: 18),
      _pair(
        _button(
          'Home',
          Icons.filter_center_focus,
          _enabled('LCB+HOME') ? _home : null,
        ),
        _button(
          'Calibration',
          Icons.tune,
          _enabled('LCB')
              ? () => _lensAction('LCB', 'Calibrate lenses?', 'Calibrate')
              : null,
        ),
      ),
      _heading('Lens motors', Icons.lock_outline),
      _pair(
        _button(
          'Lock',
          Icons.lock_outline,
          _enabled('LCB+LOCK') ? () => _set('LCB+LOCK', true) : null,
          active: _allLocked(true),
        ),
        _button(
          'Unlock',
          Icons.lock_open,
          _enabled('LCB+LOCK') ? () => _set('LCB+LOCK', false) : null,
          active: _allLocked(false),
        ),
      ),
      const SizedBox(height: 12),
      _button(
        'Precise values',
        Icons.settings_outlined,
        _busy ? null : () => _dialog('@lens', 'Lens'),
      ),
    ],
  );

  bool _allLocked(bool locked) =>
      widget.nodes.isNotEmpty &&
      widget.nodes.every(
        (n) => _capabilities[n.id]?['LCB+LOCK']?['value'] == locked,
      );

  Widget _adjustment(String code, String label) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      for (final speed in ['fast', 'normal', 'slow'])
        _arrow('left', speed, code, -1, label: '$label decrease'),
      const SizedBox(width: 24),
      for (final speed in ['slow', 'normal', 'fast'])
        _arrow('right', speed, code, 1, label: '$label increase'),
    ],
  );

  Widget _arrow(
    String direction,
    String speed,
    String code,
    int sign, {
    String? label,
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
      enabled: _enabled(code),
      onStep: () => _move(code, sign, step),
    );
  }

  Future<void> _home() => _lensAction('LCB+HOME', 'Move lenses home?', 'Home');

  Future<void> _lensAction(String code, String title, String action) async {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (_mixed || nodes.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(
          '${nodes.map((n) => '${n.name} · ${n.ipAddress}').join('\n')}\nThe image position will change on all selected projectors.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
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

  Widget _settings() => GridView.count(
    padding: const EdgeInsets.all(16),
    crossAxisCount: 2,
    mainAxisSpacing: 10,
    crossAxisSpacing: 10,
    childAspectRatio: 1.25,
    children: [
      for (final entry in const [
        ('Image', Icons.image_outlined, 'MMM+IMGS'),
        ('Color', Icons.palette_outlined, 'MMM+CAXY'),
        ('Laser', Icons.light_mode_outlined, 'MMM+LGHT'),
        ('Geometry', Icons.grid_4x4, 'MMM+GEOM'),
        ('Convergence', Icons.layers_outlined, 'MMM+CONF'),
        ('System', Icons.settings_outlined, 'MMM+SETT'),
        ('Change IP address', Icons.lan_outlined, '@network'),
        ('Factory reset', Icons.restart_alt, '@reset'),
        ('Orientation / inputs', Icons.screen_rotation, '@main'),
        ('Web interface', Icons.open_in_browser, '@web'),
      ])
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.all(8),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          onPressed:
              _busy ||
                  ((entry.$3 == '@reset' || entry.$3 == '@network') &&
                      (widget.nodes.length != 1 ||
                          _target == null ||
                          !_online(_target!)))
              ? null
              : () async {
                  if (entry.$3 == '@reset' || entry.$3 == '@network') {
                    final node = _target;
                    if (node == null) return;
                    await showDialog<void>(
                      context: context,
                      barrierDismissible: false,
                      builder: (_) => ChristieSettingsDialog(
                        node: node,
                        reset: entry.$3 == '@reset',
                      ),
                    );
                    if (mounted) {
                      setState(() {
                        _load();
                      });
                    }
                  } else if (entry.$3 == '@web') {
                    final node = _target;
                    if (node != null) {
                      try {
                        await openChristieWeb(node);
                      } catch (_) {
                        if (mounted) {
                          setState(
                            () => _message = 'Could not open the browser',
                          );
                        }
                      }
                    }
                  } else {
                    await _dialog(entry.$3, entry.$1);
                  }
                },
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(entry.$2, size: 28),
              const SizedBox(height: 10),
              Text(
                entry.$1,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
    ],
  );
}
