import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/services/panasonic_inputs.dart';
import '../../../../core/theme/app_theme.dart';
import '../../domain/panel_item_face.dart';
import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';
import 'control_bar/control_bar_parts.dart';
import 'control_bar/control_bar_tab_row.dart' show PanelRoundButton;

class PanasonicInputSelector extends ConsumerStatefulWidget {
  const PanasonicInputSelector({super.key, required this.nodes});

  final List<ProjectorNode> nodes;

  @override
  ConsumerState<PanasonicInputSelector> createState() =>
      _PanasonicInputSelectorState();
}

class _PanasonicInputSelectorState
    extends ConsumerState<PanasonicInputSelector> {
  var _generation = 0;
  var _loading = true;
  var _switching = false;
  var _ports = <String, PanasonicInputs>{};
  var _current = <String, String?>{};
  String? _message;

  static bool _online(ProjectorNode node) =>
      node.connectionStatus == ConnectionStatus.connected ||
      node.connectionStatus == ConnectionStatus.unprotected;

  List<Object> _endpoints(List<ProjectorNode> nodes) => [
    for (final n in nodes)
      (
        n.id,
        n.effectiveModel,
        n.ipAddress,
        n.port,
        n.login,
        n.password,
        _online(n),
      ),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PanasonicInputSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(_endpoints(oldWidget.nodes), _endpoints(widget.nodes))) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final nodes = widget.nodes.where(_online).toList();
    final api = ref.read(workspaceProvider.notifier);
    final session = api.sessionId;
    setState(() {
      _loading = true;
      _switching = false;
      _ports = {};
      _current = {};
      _message = null;
    });
    final ports = <String, PanasonicInputs>{};
    for (var start = 0; start < nodes.length; start += 6) {
      final replies = await Future.wait(
        nodes.skip(start).take(6).map((node) async {
          final reply = await api.readPanasonicInputs(node);
          return (node.id, reply);
        }),
      );
      if (!mounted || generation != _generation || api.sessionId != session) {
        return;
      }
      for (final (id, reply) in replies) {
        if (reply != null) ports[id] = reply;
      }
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _ports = ports;
      _current = ports.map((id, snapshot) => MapEntry(id, snapshot.current));
      _loading = false;
    });
  }

  Map<String, PanasonicInput>? _targets(PanasonicInput first) {
    final firstNode = widget.nodes.first;
    final result = {firstNode.id: first};
    for (final node in widget.nodes.skip(1)) {
      final matches = _ports[node.id]!.inputs
          .where(
            (input) => first.named && input.named
                ? input.groupKey == first.groupKey
                : !first.named &&
                      !input.named &&
                      firstNode.effectiveModel == node.effectiveModel &&
                      input.id == first.id,
          )
          .toList();
      if (matches.length != 1) return null;
      result[node.id] = matches.single;
    }
    return result;
  }

  Future<void> _select(Map<String, PanasonicInput> targets) async {
    final generation = _generation;
    final api = ref.read(workspaceProvider.notifier);
    setState(() {
      _switching = true;
      _message = null;
    });
    final results = await Future.wait(
      widget.nodes.map((node) async {
        final target = targets[node.id]!;
        final result = await api.selectPanasonicInput(
          node,
          _ports[node.id]!.protocolClass,
          target,
        );
        return (node, target, result);
      }),
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _switching = false;
      for (final (node, _, result) in results) {
        if (result.current != null) _current[node.id] = result.current;
      }
      if (results.any((entry) => !entry.$3.accepted)) {
        _message = 'Input switch failed. See the event log.';
      } else if (results.any((entry) => entry.$3.current != entry.$2.id)) {
        _message = 'Input change sent. Refresh to check the active input.';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final choices = <(PanasonicInput, Map<String, PanasonicInput>)>[];
    if (_ports.length == widget.nodes.length) {
      final first = _ports[widget.nodes.first.id]!.inputs;
      for (final input in first) {
        if (widget.nodes.length > 1 &&
            input.named &&
            first
                    .where((candidate) => candidate.groupKey == input.groupKey)
                    .length !=
                1) {
          continue;
        }
        final targets = _targets(input);
        if (targets != null) choices.add((input, targets));
      }
    }
    final status = _loading
        ? 'Reading inputs…'
        : _ports.length != widget.nodes.length
        ? 'Input list unavailable. Check that the selected projectors are online and PJLink is enabled.'
        : choices.isEmpty
        ? 'The selected projectors have no matching inputs.'
        : _message;
    final t = AppText.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        Row(
          children: [
            Expanded(child: Text('Available inputs', style: t.cardTitle)),
            PanelRoundButton(
              icon: Icons.refresh,
              tooltip: 'Refresh inputs',
              onPressed: _loading || _switching ? null : _load,
            ),
          ],
        ),
        if (choices.isNotEmpty)
          GridView.count(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisCount: 2,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            mainAxisExtent: ControlBarMetrics.commandButtonHeight,
            children: [
              for (final (input, targets) in choices)
                CommandButton(
                  label: input.name,
                  icon: Icons.cable,
                  alignStart: true,
                  tooltipWhenCut: true,
                  mark: targets.entries.every(
                    (entry) => _current[entry.key] == entry.value.id,
                  )
                      ? PanelButtonMark.current
                      : null,
                  onPressed: _switching ? null : () => _select(targets),
                ),
            ],
          ),
        if (status != null) Text(status, style: t.description),
      ],
    );
  }
}
