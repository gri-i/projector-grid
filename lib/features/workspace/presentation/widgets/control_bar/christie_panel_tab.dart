import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_theme.dart';
import '../../../domain/christie_panel.dart';
import '../../../domain/panel_icons.dart';
import '../../../domain/panel_item_face.dart';
import '../../../domain/panel_search.dart'
    show panelSearchCountLabel, panelSearchWords;
import '../../../domain/projector_node.dart';
import '../../providers/christie_panel_provider.dart';
import '../../providers/workspace_provider.dart';
import '../christie_controls.dart';
import '../christie_settings_dialog.dart';
import '../common/app_dropdown.dart';
import '../common/confirm_dialog.dart';
import '../common/dialog_parts.dart';
import '../common/focus_clear_of_fade.dart';
import '../common/ring_focus.dart';
import '../common/status_pill.dart';
import '../confirm_projector_command.dart';
import '../custom_tooltip.dart';
import '../panel/new_card_dialog.dart';
import '../panel/panel_icon_data.dart';
import '../panel/panel_icon_grid.dart';
import '../twist_editor_dialog.dart';
import 'christie_library_dialog.dart';
import 'control_bar_parts.dart';
import 'control_bar_scroll.dart';
import 'control_bar_tab_row.dart' show PanelRoundButton;
import 'panel_card_view.dart' show PanelCardView, PanelFoldButton;
import 'panel_cut_text.dart';
import 'panel_dashed_button.dart';
import 'panel_drag.dart';
import 'panel_edit_card.dart' show PanelEditCard, PanelMoreButton;
import 'panel_edit_item.dart' show PanelEditItem;
import 'panel_edit_scope.dart';
import 'panel_find_bar.dart';
import 'panel_inline_field.dart';
import 'panel_mark.dart';
import 'panel_menu.dart';
import 'panel_popover.dart';
import 'panel_scroll_anchor.dart';

/// Customizable Panel tab for Christie projectors, mirroring Panasonic's
/// [PanelTab] UX: pages, collapsible cards, Edit mode with drag-and-drop
/// reordering, icon picker, inline rename, search across all pages, and the
/// Christie Command Library (built-in settings + custom TCP 3002 commands).
class ChristiePanelTab extends ConsumerStatefulWidget {
  const ChristiePanelTab({
    super.key,
    required this.nodes,
    this.searching = false,
    this.searchRequest = 0,
    this.onCloseSearch,
  });

  final List<ProjectorNode> nodes;
  final bool searching;
  final int searchRequest;
  final VoidCallback? onCloseSearch;

  @override
  ConsumerState<ChristiePanelTab> createState() => _ChristiePanelTabState();
}

class _ChristiePanelTabState extends ConsumerState<ChristiePanelTab> {
  static const _codes = [
    'LAS+POWR',
    'LPP',
    'LAS+MODE',
    'LAS+REDP',
    'LAS+GRNP',
    'LAS+BLUP',
    'LCB+LOCK',
    'LCB',
    'LCB+HOME',
  ];

  final _scroll = ScrollController();
  final _resultsScroll = ScrollController();
  final _body = GlobalKey();
  late final _anchor = PanelScrollAnchor(controller: _scroll, body: _body);
  bool? _wasEditing;
  final _query = TextEditingController();
  final _field = FocusNode(debugLabel: 'christie panel find field');

  final Map<String, Map<String, dynamic>> _controls = {};
  final Map<String, Map<String, Map<String, dynamic>>> _capabilities = {};
  String? _targetId;
  String? _message;
  String? _groupFailure;
  int _generation = 0;
  late final int _session;
  Timer? _selectionLoad;
  bool _loading = false;
  bool _busy = false;
  double? _laserDraft;
  final Map<String, double> _rgbDrafts = {};

  bool _online(ProjectorNode node) =>
      node.connectionStatus == ConnectionStatus.connected ||
      node.connectionStatus == ConnectionStatus.unprotected;

  ProjectorNode? get _target =>
      widget.nodes.where((n) => n.id == _targetId).firstOrNull ??
      widget.nodes.where(_online).firstOrNull ??
      widget.nodes.firstOrNull;

  bool _enabled(String code) =>
      !_busy &&
      !_loading &&
      _capabilities.values.any(
        (controls) =>
            controls[code]?['enabled'] == true &&
            controls[code]?['access'] == 2,
      );

  bool get _lampProjector => _controls['LPP']?['value'] is num;
  String get _powerCode => _lampProjector ? 'LPP' : 'LAS+POWR';

  String get _laserLabel {
    final raw =
        _laserDraft ?? (_controls[_powerCode]?['value'] as num?)?.toDouble();
    return raw == null
        ? '—'
        : '${(raw / (_lampProjector ? 1 : 10)).toStringAsFixed(1)} %';
  }

  bool get _allManual =>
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

  bool _allLocked(bool locked) =>
      widget.nodes.isNotEmpty &&
      widget.nodes.every(
        (n) => _capabilities[n.id]?['LCB+LOCK']?['value'] == locked,
      );

  @override
  void initState() {
    super.initState();
    _session = ref.read(workspaceProvider.notifier).sessionId;
    _load();
  }

  @override
  void didUpdateWidget(ChristiePanelTab old) {
    super.didUpdateWidget(old);
    if (widget.searching && !old.searching) {
      _query.clear();
      _focusField();
    } else if (widget.searching && widget.searchRequest != old.searchRequest) {
      _focusField(selectAll: true);
    }

    if (old.nodes.length != widget.nodes.length ||
        widget.nodes.any((node) {
          final prev = old.nodes.where((n) => n.id == node.id).firstOrNull;
          return prev == null ||
              prev.brand != node.brand ||
              prev.powerStatus != node.powerStatus ||
              prev.connectionStatus != node.connectionStatus ||
              prev.ipAddress != node.ipAddress ||
              prev.port != node.port ||
              prev.login != node.login ||
              prev.password != node.password;
        })) {
      _selectionLoad?.cancel();
      ++_generation;
      _loading = widget.nodes.any(_online);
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
  void didChangeDependencies() {
    super.didChangeDependencies();
    final editing = PanelEditScope.of(context);
    if (_wasEditing != null && _wasEditing != editing) {
      _anchor.hold();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _anchor.restore();
      });
    }
    _wasEditing = editing;
  }

  @override
  void dispose() {
    _selectionLoad?.cancel();
    _scroll.dispose();
    _resultsScroll.dispose();
    _query.dispose();
    _field.dispose();
    super.dispose();
  }

  void _onSlotClosed() {
    if (!widget.searching) _query.clear();
  }

  void _focusField({bool selectAll = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.searching) return;
        _field.requestFocus();
        if (selectAll) {
          _query.selection = TextSelection(
            baseOffset: 0,
            extentOffset: _query.text.length,
          );
        }
      });
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _onQueryChanged(String _) {
    if (_resultsScroll.hasClients) _resultsScroll.jumpTo(0);
    setState(() {});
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
    final targets = widget.nodes.where(_online).toList();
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
                : _groupFailure ?? 'Command not confirmed: check the projector',
          );
        }
      }
    } catch (_) {
      if (mounted) setState(() => _message = 'Failed to send command');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _forNodes(
    List<ProjectorNode> nodes,
    Future<bool> Function(ProjectorNode) send,
  ) async {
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
          'Accepted: ${nodes.length - failed.length}/${nodes.length}, not confirmed: ${failed.join(', ')}';
    }
    return failed.isEmpty;
  }

  void _set(String code, Object? value) {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (nodes.isEmpty) return;
    _run(
      () => _forNodes(
        nodes,
        (node) => ref
            .read(workspaceProvider.notifier)
            .setChristieControl(node, code, value),
      ),
    );
  }

  Future<void> _openMenuDialog(String code, String title) async {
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

  Future<void> _lensAction(String code, String title, String action) async {
    final nodes = List<ProjectorNode>.of(widget.nodes);
    if (nodes.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => ConfirmDialog<bool>(
        icon: code == 'LCB+HOME' ? Icons.home_outlined : Icons.tune,
        escapeValue: false,
        title: title,
        subtitle: 'The image position will change on all selected projectors.',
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

  Future<void> _openSettingsDialog({required bool reset}) async {
    final node = _target;
    if (node == null) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ChristieSettingsDialog(node: node, reset: reset),
    );
    if (mounted) {
      setState(() {
        _load();
      });
    }
  }

  Future<void> _openWebUi() async {
    final node = _target;
    if (node == null) return;
    try {
      await openChristieWeb(node);
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'Could not open the browser');
      }
    }
  }

  Future<void> _runRaw(String command) async {
    await _run(() async {
      await sendSelectedCommand(context, ref, command);
      return true;
    });
  }

  Widget _buildItemWidget(BuildContext context, ChristiePanelItem item) {
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final node = _target;
    final singleOnline =
        widget.nodes.length == 1 && node != null && _online(node);

    final raw = item.raw;
    if (raw != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PanelCutText(item.displayName, style: t.label),
                    Text(
                      raw.command,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.monoSmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              CommandButton(
                key: ValueKey('christie-raw-run-${item.id}'),
                label: 'Run',
                tonal: true,
                onPressed: _busy || !widget.nodes.any(_online)
                    ? null
                    : () => _runRaw(raw.command),
              ),
            ],
          ),
        ],
      );
    }

    Widget menuBtn(String code, IconData icon) => CommandButton(
      label: item.displayName,
      icon: icon,
      alignStart: true,
      tooltipWhenCut: true,
      onPressed: _busy || node == null
          ? null
          : () => _openMenuDialog(code, item.displayName),
    );

    switch (item.entry) {
      case 'light-output':
        if (_lampProjector) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              PanelCutText(item.displayName, style: t.label),
              Text(
                'Lamp settings apply to the reference projector.',
                style: t.description,
              ),
              CommandButton(
                label: 'Lamp settings / BrightSelect',
                icon: Icons.settings_outlined,
                alignStart: true,
                onPressed: _busy || _loading || node == null
                    ? null
                    : () => _openMenuDialog('MMM+LAMP', 'Lamp settings'),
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
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              children: [
                Expanded(child: PanelCutText(item.displayName, style: t.label)),
                StatusPill(label: statusLabel, color: statusColor, dot: true),
              ],
            ),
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
          ],
        );

      case 'master-brightness':
        final c = _controls[_powerCode];
        final min = (c?['min'] as num?)?.toDouble();
        final max = (c?['max'] as num?)?.toDouble();
        final rawVal = _laserDraft ?? (c?['value'] as num?)?.toDouble();
        final valid = min != null && max != null && max > min && rawVal != null;
        final title =
            item.label ?? (_lampProjector ? 'Lamp power' : item.displayName);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            Row(
              children: [
                Expanded(child: PanelCutText(title, style: t.label)),
                Text(_laserLabel, style: t.monoSmall),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 12,
                      ),
                    ),
                    child: Slider(
                      min: valid ? min : 0,
                      max: valid ? max : 1000,
                      value: valid ? rawVal.clamp(min, max) : 0,
                      label: _laserLabel,
                      onChanged: valid && _enabled(_powerCode)
                          ? (v) =>
                                setState(() => _laserDraft = v.roundToDouble())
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
            ),
          ],
        );

      case 'color-levels':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            PanelCutText(item.displayName, style: t.label),
            if (!_allManual)
              Text(
                'Select Manual RGB on all selected projectors to edit color levels.',
                style: t.description,
              ),
            _rgbRow('LAS+REDP', 'Red', Colors.redAccent),
            _rgbRow('LAS+GRNP', 'Green', Colors.greenAccent),
            _rgbRow('LAS+BLUP', 'Blue', Colors.blueAccent),
          ],
        );

      case 'menu-image':
        return menuBtn('MMM+IMGS', Icons.image_outlined);
      case 'menu-color':
        return menuBtn('MMM+CAXY', Icons.palette_outlined);
      case 'menu-laser':
        return menuBtn(
          _lampProjector ? 'MMM+LAMP' : 'MMM+LGHT',
          Icons.light_mode_outlined,
        );
      case 'menu-convergence':
        return menuBtn('MMM+CONF', Icons.layers_outlined);
      case 'menu-system':
        return menuBtn('MMM+SETT', Icons.settings_outlined);
      case 'menu-orientation':
        return menuBtn('@main', Icons.screen_rotation);
      case 'menu-lens':
        return menuBtn('@lens', Icons.center_focus_weak);

      case 'warp-twist':
        final label =
            item.label ??
            (widget.nodes.length > 1
                ? 'Warp Wall (${widget.nodes.length})'
                : 'Warp / Twist');
        return CommandButton(
          label: label,
          icon: Icons.grid_4x4,
          alignStart: true,
          tooltipWhenCut: true,
          onPressed: _busy || node == null
              ? null
              : () => showDialog<void>(
                  context: context,
                  builder: (_) => ChristieWarpDialog(
                    node: node,
                    nodes: widget.nodes.length > 1 ? widget.nodes : null,
                  ),
                ),
        );

      case 'lens-lock':
        final locked = _allLocked(true);
        final unlocked = _allLocked(false);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            PanelCutText(item.displayName, style: t.label),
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
          ],
        );

      case 'lens-calibration':
        return CommandButton(
          label: item.displayName,
          icon: Icons.tune,
          alignStart: true,
          onPressed: _enabled('LCB')
              ? () => _lensAction('LCB', 'Calibrate lenses?', 'Calibrate')
              : null,
        );

      case 'lens-home':
        return CommandButton(
          label: item.displayName,
          icon: Icons.home_outlined,
          alignStart: true,
          onPressed: _enabled('LCB+HOME')
              ? () => _lensAction('LCB+HOME', 'Move lenses home?', 'Home')
              : null,
        );

      case 'change-ip':
        return CommandButton(
          label: item.displayName,
          icon: Icons.lan_outlined,
          alignStart: true,
          onPressed: _busy || !singleOnline
              ? null
              : () => _openSettingsDialog(reset: false),
        );

      case 'web-ui':
        return CommandButton(
          label: item.displayName,
          icon: Icons.open_in_browser,
          alignStart: true,
          onPressed: _busy || node == null ? null : _openWebUi,
        );

      case 'factory-reset':
        return CommandButton(
          label: item.displayName,
          icon: Icons.restart_alt,
          iconColor: cs.error,
          alignStart: true,
          onPressed: _busy || !singleOnline
              ? null
              : () => _openSettingsDialog(reset: true),
        );

      default:
        return Text(item.displayName, style: t.description);
    }
  }

  Widget _rgbRow(String code, String label, Color color) {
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
            Expanded(child: Text(label, style: t.label)),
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
              tooltip: '$label -0.1%',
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

  @override
  Widget build(BuildContext context) {
    final panel = ref.watch(christiePanelProvider);
    final page = panel.currentPage;
    final editing = PanelEditScope.of(context);
    final notifier = ref.read(christiePanelProvider.notifier);
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final node = _target;

    Future<void> newCard() async {
      final made = await showNewCardDialog(context, pageName: page.name);
      if (made == null) return;
      notifier.edit(
        (p) => addChristieCard(p, page.id, made.title, icon: made.icon),
      );
    }

    final words = widget.searching
        ? panelSearchWords(_query.text)
        : const <String>[];
    final showResults = words.isNotEmpty && !editing;
    final results = showResults
        ? searchChristiePanel(panel, _query.text)
        : const <ChristiePanelSearchResult>[];
    final resultCount = results.fold(0, (n, r) => n + r.items.length);

    final pageBody = page.cards.isEmpty
        ? _ChristieEmptyPanel(
            title: panel.pages.every((p) => p.cards.isEmpty)
                ? 'Your panel is empty'
                : 'This page is empty',
            onNewCard: newCard,
          )
        : ControlBarScroll(
            key: _body,
            controller: _scroll,
            children: editing
                ? [
                    PanelDropZone<PanelCardDrag>(
                      gap: ControlBarMetrics.cardGap,
                      ids: [for (final c in page.cards) c.id],
                      idOf: (d) => d.cardId,
                      onDrop: (d, index) => notifier.edit(
                        (p) => moveChristieCard(p, d.cardId, page.id, index),
                      ),
                      builder: (context, keyFor, _) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: ControlBarMetrics.cardGap,
                        children: [
                          for (final card in page.cards)
                            KeyedSubtree(
                              key: keyFor(card.id),
                              child: FocusTraversalGroup(
                                child: _ChristieEditCard(card: card),
                              ),
                            ),
                        ],
                      ),
                    ),
                    PanelDashedButton(
                      key: const ValueKey('panel-new-card'),
                      label: 'New card',
                      icon: Icons.add_box_outlined,
                      height: 40,
                      onPressed: newCard,
                    ),
                  ]
                : [
                    if (widget.nodes.length > 1 && node != null)
                      Row(
                        children: [
                          Expanded(
                            child: AppDropdown<String>(
                              value: node.id,
                              height: ControlBarMetrics.commandButtonHeight,
                              radius: commandButtonRadius,
                              valueInset: pillDropdownValueInset,
                              semanticLabel: 'Reference projector',
                              items: [
                                for (final n in widget.nodes)
                                  AppDropdownItem(
                                    value: n.id,
                                    label: '${n.name} (${n.ipAddress})',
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
                    if (_loading || _busy)
                      const LinearProgressIndicator(minHeight: 2),
                    if (_message != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: cs.error.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: cs.error.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Text(
                          _message!,
                          style: t.caption.copyWith(color: cs.error),
                        ),
                      ),
                    for (final card in page.cards)
                      FocusTraversalGroup(
                        child: _ChristieCardView(
                          card: card,
                          itemBuilder: _buildItemWidget,
                        ),
                      ),
                  ],
          );

    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(secondary: WidgetOrderTraversalPolicy()),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FocusTraversalOrder(
            order: const NumericFocusOrder(0),
            child: PanelFindSlot(
              open: widget.searching,
              onClosed: _onSlotClosed,
              child: PanelFindBar(
                controller: _query,
                focusNode: _field,
                count: showResults ? panelSearchCountLabel(resultCount) : null,
                onChanged: _onQueryChanged,
                onClose: () => widget.onCloseSearch?.call(),
              ),
            ),
          ),
          if (panel.pages.length > 1 && !showResults)
            FocusTraversalOrder(
              order: const NumericFocusOrder(1),
              child: FocusTraversalGroup(
                child: _ChristiePageSwitcher(panel: panel),
              ),
            ),
          Expanded(
            child: FocusTraversalOrder(
              order: const NumericFocusOrder(2),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Visibility(
                    visible: !showResults,
                    maintainState: true,
                    child: pageBody,
                  ),
                  if (showResults)
                    PanelMarkScope(
                      words: words,
                      child: results.isEmpty
                          ? _ChristieNoResults(
                              query: _query.text.trim(),
                              onOpenLibrary: () => showChristieCommandLibrary(
                                context,
                                initialQuery: _query.text.trim(),
                              ),
                            )
                          : ControlBarScroll(
                              controller: _resultsScroll,
                              children: [
                                for (final r in results)
                                  FocusTraversalGroup(
                                    child: _ChristieFoundCard(
                                      key: ValueKey(
                                        'panel-result-${r.card.id}',
                                      ),
                                      result: r,
                                      itemBuilder: _buildItemWidget,
                                    ),
                                  ),
                              ],
                            ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChristieCardView extends ConsumerWidget {
  const _ChristieCardView({required this.card, required this.itemBuilder});

  final ChristiePanelCard card;
  final Widget Function(BuildContext context, ChristiePanelItem item)
  itemBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppText.of(context);
    void toggle() => ref
        .read(christiePanelProvider.notifier)
        .edit((p) => setChristieCardCollapsed(p, card.id, !card.collapsed));
    final count = card.items.length;
    return DialogCard(
      key: ValueKey('panel-card-${card.id}'),
      padding: const EdgeInsets.all(ControlBarMetrics.cardPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _ChristieFoldHeader(
            key: ValueKey('panel-fold-${card.id}'),
            onTap: toggle,
            child: Row(
              children: [
                DialogIconTile(panelIconData(card.icon), size: 30),
                const SizedBox(width: 10),
                Expanded(child: PanelCutText(card.title, style: t.cardTitle)),
                if (card.collapsed) ...[
                  Text(
                    count == 1 ? '1 item' : '$count items',
                    style: t.caption,
                  ),
                  const SizedBox(width: 6),
                ],
                SizedBox(
                  width: PanelCardView.chevronSize,
                  child: OverflowBox(
                    maxHeight: PanelCardView.chevronSize,
                    child: PanelFoldButton(
                      key: ValueKey('panel-chevron-${card.id}'),
                      folded: card.collapsed,
                      onPressed: toggle,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (!card.collapsed) ...[
            const SizedBox(height: ControlBarMetrics.headerGap),
            if (card.items.isEmpty)
              Text(
                'No commands',
                key: ValueKey('panel-card-empty-${card.id}'),
                style: t.description,
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: ControlBarMetrics.settingGap,
                children: [
                  for (final item in card.items)
                    KeyedSubtree(
                      key: ValueKey('panel-item-${item.id}'),
                      child: itemBuilder(context, item),
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }
}

class _ChristieFoundCard extends StatelessWidget {
  const _ChristieFoundCard({
    super.key,
    required this.result,
    required this.itemBuilder,
  });

  final ChristiePanelSearchResult result;
  final Widget Function(BuildContext context, ChristiePanelItem item)
  itemBuilder;

  @override
  Widget build(BuildContext context) {
    final t = AppText.of(context);
    final card = result.card;
    return DialogCard(
      key: ValueKey('panel-found-card-${card.id}'),
      padding: const EdgeInsets.all(ControlBarMetrics.cardPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 30,
            child: Row(
              children: [
                DialogIconTile(panelIconData(card.icon), size: 30),
                const SizedBox(width: 10),
                Expanded(
                  child: PanelCutText(
                    card.title,
                    key: ValueKey('panel-found-title-${card.id}'),
                    style: t.cardTitle,
                    placement: TooltipPlacement.bottom,
                    lead: '${result.page.name} / ',
                    leadStyle: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: t.secondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: ControlBarMetrics.headerGap),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: ControlBarMetrics.settingGap,
            children: [
              for (final item in result.items)
                KeyedSubtree(
                  key: ValueKey('panel-item-${item.id}'),
                  child: itemBuilder(context, item),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ChristieFoldHeader extends StatefulWidget {
  const _ChristieFoldHeader({
    super.key,
    required this.onTap,
    required this.child,
  });

  final VoidCallback onTap;
  final Widget child;

  @override
  State<_ChristieFoldHeader> createState() => _ChristieFoldHeaderState();
}

class _ChristieFoldHeaderState extends State<_ChristieFoldHeader> {
  var _hovered = false;
  var _pressed = false;

  @override
  Widget build(BuildContext context) {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final fill = _pressed
        ? onSurface.withValues(alpha: 0.12)
        : _hovered
        ? onSurface.withValues(alpha: 0.08)
        : Colors.transparent;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(8),
          ),
          child: SizedBox(height: 30, child: widget.child),
        ),
      ),
    );
  }
}

class _ChristieEditCard extends ConsumerStatefulWidget {
  const _ChristieEditCard({required this.card});

  final ChristiePanelCard card;

  @override
  ConsumerState<_ChristieEditCard> createState() => _ChristieEditCardState();
}

class _ChristieEditCardState extends ConsumerState<_ChristieEditCard> {
  final _title = FocusNode(debugLabel: 'christie card title');
  final _more = FocusNode(debugLabel: 'christie card menu button');
  var _dragging = false;

  @override
  void dispose() {
    _title.dispose();
    _more.dispose();
    super.dispose();
  }

  ChristiePanelCard get card => widget.card;

  Future<void> _delete() async {
    if (card.items.isNotEmpty) {
      final confirmed = await confirmDestructive(
        context,
        title: 'Delete "${card.title}"?',
        subtitle:
            'This removes the card and its ${card.items.length} '
            '${card.items.length == 1 ? 'item' : 'items'} from the Christie panel.',
        confirmLabel: 'Delete',
      );
      if (!confirmed) return;
    }
    if (!mounted) return;
    ref
        .read(christiePanelProvider.notifier)
        .edit((p) => deleteChristieCard(p, card.id));
  }

  @override
  Widget build(BuildContext context) {
    final panel = ref.watch(christiePanelProvider);
    final notifier = ref.read(christiePanelProvider.notifier);
    final t = AppText.of(context);
    final currentPage = panel.pages.firstWhere(
      (p) => p.cards.any((c) => c.id == card.id),
      orElse: () => panel.currentPage,
    );
    final otherPages = [
      for (final p in panel.pages)
        if (p.id != currentPage.id) p,
    ];

    return Opacity(
      opacity: _dragging ? kDragSourceOpacity : 1,
      child: DialogCard(
        key: ValueKey('panel-card-${card.id}'),
        padding: const EdgeInsets.all(ControlBarMetrics.cardPadding),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: PanelEditCard.headerHeight,
              child: Row(
                children: [
                  PanelDragHandle<PanelCardDrag>(
                    key: ValueKey('panel-card-handle-${card.id}'),
                    data: PanelCardDrag(card.id, card.title),
                    label: card.title,
                    height: PanelEditCard.headerHeight,
                    onDraggingChanged: (on) {
                      if (mounted) setState(() => _dragging = on);
                    },
                  ),
                  const SizedBox(width: 4),
                  _ChristieIconTileButton(card: card),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OverflowBox(
                      maxHeight: PanelInlineField.height,
                      child: PanelInlineField(
                        key: ValueKey('panel-card-title-${card.id}'),
                        text: card.title,
                        style: t.cardTitle,
                        focusNode: _title,
                        onKeyClosed: _more.requestFocus,
                        onCommit: (name) => notifier.edit(
                          (p) => renameChristieCard(p, card.id, name),
                        ),
                      ),
                    ),
                  ),
                  if (card.collapsed) ...[
                    const SizedBox(width: 10),
                    Text(
                      card.items.length == 1
                          ? '1 item'
                          : '${card.items.length} items',
                      key: ValueKey('panel-card-count-${card.id}'),
                      style: t.caption,
                    ),
                  ],
                  const SizedBox(width: 4),
                  SizedBox(
                    width: PanelCardView.chevronSize,
                    child: OverflowBox(
                      maxHeight: PanelCardView.chevronSize,
                      child: PanelFoldButton(
                        key: ValueKey('panel-chevron-${card.id}'),
                        folded: card.collapsed,
                        onPressed: () => notifier.edit(
                          (p) => setChristieCardCollapsed(
                            p,
                            card.id,
                            !card.collapsed,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  SizedBox(
                    width: PanelMoreButton.size,
                    child: OverflowBox(
                      maxHeight: PanelMoreButton.size,
                      child: PanelMenu(
                        buttonFocusNode: _more,
                        keyPrefix: 'panel-card-menu-${card.id}',
                        firstFocusId: 'rename',
                        contentWidth: 164,
                        entries: [
                          PanelMenuRow(
                            id: 'rename',
                            icon: Icons.edit_outlined,
                            label: 'Rename',
                            onPressed: () => _title.requestFocus(),
                          ),
                          PanelMenuRow(
                            id: 'move',
                            icon: Icons.drive_file_move_outlined,
                            label: 'Move to Page',
                            submenu: [
                              for (final p in otherPages)
                                PanelMenuRow(
                                  id: 'move-${p.id}',
                                  icon: kPanelPageIcon,
                                  label: p.name,
                                  onPressed: () => notifier.edit(
                                    (x) => moveChristieCard(
                                      x,
                                      card.id,
                                      p.id,
                                      p.cards.length,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const PanelMenuDivider(),
                          PanelMenuRow(
                            id: 'delete',
                            icon: Icons.delete_outline,
                            label: 'Delete Card',
                            destructive: true,
                            onPressed: _delete,
                          ),
                        ],
                        buttonBuilder: (context, state) => PanelMoreButton(
                          key: state.key,
                          tooltip: 'Card menu',
                          state: state,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (!card.collapsed) ...[
              const SizedBox(height: ControlBarMetrics.headerGap),
              PanelDropZone<PanelItemDrag>(
                gap: ControlBarMetrics.settingGap,
                ids: [for (final i in card.items) i.id],
                idOf: (d) => d.itemId,
                onDrop: (d, index) => notifier.edit(
                  (p) => moveChristieItem(p, d.itemId, card.id, index),
                ),
                builder: (context, keyFor, highlight) => DecoratedBox(
                  key: ValueKey('panel-card-drop-${card.id}'),
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: highlight
                        ? Border.all(
                            color: Theme.of(context).colorScheme.primary,
                            width: 2,
                          )
                        : null,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (card.items.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(
                            bottom: ControlBarMetrics.settingGap,
                          ),
                          child: Text(
                            'No commands',
                            key: ValueKey('panel-card-empty-${card.id}'),
                            style: t.description,
                          ),
                        )
                      else
                        Padding(
                          padding: const EdgeInsets.only(
                            bottom: ControlBarMetrics.settingGap,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8,
                            children: [
                              for (final item in card.items)
                                KeyedSubtree(
                                  key: keyFor(item.id),
                                  child: _ChristieEditItem(
                                    key: ValueKey('panel-item-${item.id}'),
                                    item: item,
                                    cardId: card.id,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      PanelDashedButton(
                        key: ValueKey('panel-add-command-${card.id}'),
                        label: 'Add command',
                        icon: Icons.add,
                        onPressed: () => showChristieCommandLibrary(
                          context,
                          cardId: card.id,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChristieEditItem extends ConsumerStatefulWidget {
  const _ChristieEditItem({
    super.key,
    required this.item,
    required this.cardId,
  });

  final ChristiePanelItem item;
  final String cardId;

  @override
  ConsumerState<_ChristieEditItem> createState() => _ChristieEditItemState();
}

class _ChristieEditItemState extends ConsumerState<_ChristieEditItem> {
  final _more = FocusNode(debugLabel: 'christie item menu button');
  var _renaming = false;
  var _dragging = false;

  @override
  void dispose() {
    _more.dispose();
    super.dispose();
  }

  ChristiePanelItem get item => widget.item;

  @override
  Widget build(BuildContext context) {
    final panel = ref.watch(christiePanelProvider);
    final notifier = ref.read(christiePanelProvider.notifier);
    final t = AppText.of(context);
    final otherCards = [
      for (final c in panel.currentPage.cards)
        if (c.id != widget.cardId) c,
    ];
    final iconKey = item.libraryEntry?.icon ?? 'command';

    return Opacity(
      opacity: _dragging ? kDragSourceOpacity : 1,
      child: Row(
        children: [
          PanelDragHandle<PanelItemDrag>(
            key: ValueKey('panel-item-handle-${item.id}'),
            data: PanelItemDrag(item.id, item.displayName),
            label: item.displayName,
            height: 36,
            onDraggingChanged: (on) {
              if (mounted) setState(() => _dragging = on);
            },
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _renaming
                ? PanelInlineField(
                    key: ValueKey('panel-item-name-${item.id}'),
                    text: item.displayName,
                    style: t.body,
                    autofocus: true,
                    allowEmpty: !item.isRaw,
                    onClosed: () {
                      if (mounted) setState(() => _renaming = false);
                    },
                    onKeyClosed: _more.requestFocus,
                    onCommit: (name) => notifier.edit(
                      (p) => renameChristieItem(p, item.id, name),
                    ),
                  )
                : Opacity(
                    opacity: PanelEditItem.inertOpacity,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: DialogSurfaces.of(context).soft,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            panelIconData(iconKey),
                            size: 16,
                            color: t.secondary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                PanelCutText(item.displayName, style: t.body),
                                if (item.raw != null)
                                  Text(
                                    item.raw!.command,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: t.monoSmall,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
          const SizedBox(width: 4),
          PanelMenu(
            buttonFocusNode: _more,
            keyPrefix: 'panel-item-menu-${item.id}',
            firstFocusId: 'rename',
            contentWidth: 164,
            entries: [
              PanelMenuRow(
                id: 'rename',
                icon: Icons.edit_outlined,
                label: 'Rename',
                onPressed: () => setState(() => _renaming = true),
              ),
              PanelMenuRow(
                id: 'move',
                icon: Icons.drive_file_move_outlined,
                label: 'Move to Card',
                submenu: [
                  for (final c in otherCards)
                    PanelMenuRow(
                      id: 'move-${c.id}',
                      icon: panelIconData(c.icon),
                      label: c.title,
                      onPressed: () => notifier.edit(
                        (p) =>
                            moveChristieItem(p, item.id, c.id, c.items.length),
                      ),
                    ),
                ],
              ),
              const PanelMenuDivider(),
              PanelMenuRow(
                id: 'remove',
                icon: Icons.delete_outline,
                label: 'Remove',
                destructive: true,
                onPressed: () =>
                    notifier.edit((p) => deleteChristieItem(p, item.id)),
              ),
            ],
            buttonBuilder: (context, state) => PanelMoreButton(
              key: state.key,
              tooltip: 'Item menu',
              state: state,
            ),
          ),
        ],
      ),
    );
  }
}

class _ChristieIconTileButton extends ConsumerStatefulWidget {
  const _ChristieIconTileButton({required this.card});

  final ChristiePanelCard card;

  @override
  ConsumerState<_ChristieIconTileButton> createState() =>
      _ChristieIconTileButtonState();
}

class _ChristieIconTileButtonState
    extends ConsumerState<_ChristieIconTileButton> {
  final _menu = MenuController();
  final _tile = FocusNode(debugLabel: 'christie card icon button');
  var _open = false;

  static const double size = 30;
  static const double gap = 8;
  static final double formHeight =
      20 + 8 + PanelIconGrid.heightFor(kPanelIcons.length);

  @override
  void dispose() {
    _tile.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final card = widget.card;
    return PanelPopover(
      controller: _menu,
      restoreFocus: _tile,
      onOpen: () => setState(() => _open = true),
      onClose: () {
        if (mounted) setState(() => _open = false);
      },
      width: PanelIconGrid.width,
      height: formHeight,
      placement: (tile) => Offset(
        tile.left - gap - PanelIconGrid.width - 2 * PanelPopover.padding,
        tile.top - 8,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text('Card icon', style: t.label)),
              Text('${kPanelIcons.length} icons', style: t.caption),
            ],
          ),
          const SizedBox(height: 8),
          PanelIconGrid(
            selected: card.icon,
            autofocus: true,
            onPick: (key) {
              ref
                  .read(christiePanelProvider.notifier)
                  .edit((p) => setChristieCardIcon(p, card.id, key));
              _menu.close();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) restoreFocusInPlace(_tile);
              });
            },
          ),
        ],
      ),
      builder: (context, controller) => CustomTooltip(
        message: 'Card icon',
        enabled: !_open,
        child: RingFocus(
          radius: 9,
          child: InkWell(
            key: ValueKey('panel-card-icon-${card.id}'),
            focusNode: _tile,
            borderRadius: BorderRadius.circular(9),
            splashFactory: NoSplash.splashFactory,
            onTap: () =>
                controller.isOpen ? controller.close() : controller.open(),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: _open ? cs.primary : dialogFieldNeutralBorder(cs),
                  width: _open ? 2 : 1,
                ),
              ),
              child: DialogIconTile(panelIconData(card.icon), size: size),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChristiePageSwitcher extends ConsumerWidget {
  const _ChristiePageSwitcher({required this.panel});

  final ChristiePanel panel;

  static const double height = 44;
  static const String _prefix = 'Page: ';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SizedBox(
      height: height,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          ControlBarMetrics.gutter,
          8,
          ControlBarMetrics.gutter,
          0,
        ),
        child: AppDropdown<String>(
          key: const ValueKey('panel-page-switcher'),
          items: [
            for (final p in panel.pages)
              AppDropdownItem(
                value: p.id,
                label: '$_prefix${p.name}',
                menuTitle: p.name,
                fieldPrefix: _prefix,
              ),
          ],
          value: panel.currentPage.id,
          height: ControlBarMetrics.commandButtonHeight,
          radius: commandButtonRadius,
          valueInset: pillDropdownValueInset,
          onChanged: (id) => ref
              .read(christiePanelProvider.notifier)
              .edit((p) => selectChristiePage(p, id)),
        ),
      ),
    );
  }
}

class _ChristieNoResults extends StatelessWidget {
  const _ChristieNoResults({required this.query, required this.onOpenLibrary});

  final String query;
  final VoidCallback onOpenLibrary;

  @override
  Widget build(BuildContext context) {
    final t = AppText.of(context);
    return Padding(
      key: const ValueKey('panel-no-results'),
      padding: const EdgeInsets.fromLTRB(24, 48, 24, 0),
      child: Align(
        alignment: Alignment.topCenter,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const DialogIconTile(Icons.search_off, size: 48),
            const SizedBox(height: 14),
            PanelCutText(
              'No commands match "$query"',
              marked: false,
              style: t.cardTitle,
            ),
            const SizedBox(height: 6),
            Text(
              'The search looks at setting, card and page names on every page '
              'of the Christie panel.',
              textAlign: TextAlign.center,
              style: t.description.copyWith(height: 18 / 12.5),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: 272,
              child: CommandButton(
                key: const ValueKey('panel-find-library'),
                label: 'Search Christie library',
                icon: Icons.dashboard_customize_outlined,
                tonal: true,
                height: 40,
                onPressed: onOpenLibrary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChristieEmptyPanel extends StatelessWidget {
  const _ChristieEmptyPanel({required this.title, required this.onNewCard});

  final String title;
  final VoidCallback onNewCard;

  @override
  Widget build(BuildContext context) {
    final t = AppText.of(context);
    return DialogScrollBody(
      key: const ValueKey('panel-empty'),
      padding: const EdgeInsets.fromLTRB(24, 64, 24, ControlBarMetrics.gutter),
      child: FocusClearOfFade(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const DialogIconTile(Icons.view_agenda_outlined, size: 48),
            const SizedBox(height: 14),
            Text(title, style: t.cardTitle),
            const SizedBox(height: 6),
            Text(
              'Add Christie settings or TCP 3002 commands from the library, '
              'or make a card and fill it.',
              textAlign: TextAlign.center,
              style: t.description.copyWith(height: 18 / 12.5),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: 236,
              child: CommandButton(
                key: const ValueKey('panel-empty-open-library'),
                label: 'Open command library',
                icon: Icons.dashboard_customize_outlined,
                tonal: true,
                height: 40,
                onPressed: () => showChristieCommandLibrary(context),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: 236,
              child: CommandButton(
                key: const ValueKey('panel-new-card'),
                label: 'New card',
                icon: Icons.add_box_outlined,
                height: 40,
                onPressed: onNewCard,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
