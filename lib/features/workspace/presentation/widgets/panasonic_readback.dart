import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';

class PanasonicReadback extends ConsumerStatefulWidget {
  const PanasonicReadback({
    super.key,
    required this.nodes,
    required this.queries,
    required this.interval,
    required this.builder,
  });

  final List<ProjectorNode> nodes;
  final List<String> queries;
  final Duration interval;
  final Widget Function(
    Map<String, Map<String, String?>> readings,
    bool busy,
    VoidCallback refresh,
    Future<void> Function(Map<String, String> commands) send,
  )
  builder;

  @override
  ConsumerState<PanasonicReadback> createState() => _PanasonicReadbackState();
}

class _PanasonicReadbackState extends ConsumerState<PanasonicReadback> {
  late final int _session;
  Timer? _timer;
  Future<void>? _reading;
  Map<String, Map<String, String?>> _readings = {};
  int _generation = 0;
  bool _sending = false;

  Object _endpoint(ProjectorNode n) =>
      (n.id, n.ipAddress, n.port, n.login, n.password, n.connectionStatus);

  @override
  void initState() {
    super.initState();
    _session = ref.read(workspaceProvider.notifier).sessionId;
    _refresh();
  }

  @override
  void didUpdateWidget(covariant PanasonicReadback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(
          oldWidget.nodes.map(_endpoint).toList(),
          widget.nodes.map(_endpoint).toList(),
        ) ||
        !listEquals(oldWidget.queries, widget.queries)) {
      _generation++;
      _readings = {};
      _sending = false;
      _refresh();
    }
  }

  Future<void> _refresh() async {
    _timer?.cancel();
    final generation = _generation;
    await _reading;
    if (!mounted ||
        generation != _generation ||
        _sending ||
        ref.read(workspaceProvider.notifier).sessionId != _session) {
      return;
    }
    if (_reading != null) return;

    final pending = _read(generation);
    _reading = pending;
    try {
      await pending;
    } finally {
      if (identical(_reading, pending)) _reading = null;
      if (mounted && generation == _generation && !_sending) {
        _timer = Timer(widget.interval, _refresh);
      }
    }
  }

  Future<void> _read(int generation) async {
    final api = ref.read(workspaceProvider.notifier);
    final nodes = widget.nodes;
    final queries = widget.queries;
    final readings = <String, Map<String, String?>>{};
    const parallel = 6;
    for (var start = 0; start < nodes.length; start += parallel) {
      final replies = await Future.wait(
        nodes.skip(start).take(parallel).map((node) async {
          final values = <String, String?>{};
          for (final query in queries) {
            if (!mounted ||
                generation != _generation ||
                api.sessionId != _session) {
              break;
            }
            try {
              values[query] = await api.readPanasonicSetting(node, query);
            } on Exception {
              values[query] = null;
            }
          }
          return MapEntry(node.id, values);
        }),
      );
      if (!mounted || generation != _generation || api.sessionId != _session) {
        return;
      }
      readings.addEntries(replies);
    }
    final changed =
        _readings.length != readings.length ||
        readings.entries.any(
          (item) => !mapEquals(_readings[item.key], item.value),
        );
    if (mounted && generation == _generation && changed) {
      setState(() => _readings = readings);
    }
  }

  Future<void> _send(Map<String, String> commands) async {
    if (_sending || commands.isEmpty) return;
    _timer?.cancel();
    final generation = ++_generation;
    final api = ref.read(workspaceProvider.notifier);
    final grouped = <String, List<ProjectorNode>>{};
    for (final node in widget.nodes) {
      final command = commands[node.id];
      if (command != null) grouped.putIfAbsent(command, () => []).add(node);
    }
    setState(() => _sending = true);
    try {
      await _reading;
      if (!mounted || generation != _generation || api.sessionId != _session) {
        return;
      }
      await Future.wait(
        grouped.entries.map(
          (entry) => api.sendCommandToConfirmedNodes(entry.value, entry.key),
        ),
      );
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _sending = false);
        await _refresh();
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(_readings, _sending, _refresh, _send);
}
