import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../../core/services/app_config_dir.dart';
import '../../../../core/services/atomic_file.dart';
import '../../domain/christie_panel.dart';
import '../../domain/projector_node.dart';
import 'selection_provider.dart';
import 'workspace_provider.dart';

part 'christie_panel_provider.g.dart';

/// Selected Christie projectors when the selection is non-empty and consists
/// exclusively of Christie projectors; empty otherwise.
@riverpod
List<ProjectorNode> selectedChristieNodes(Ref ref) {
  final selectedIds = ref.watch(selectionProvider);
  if (selectedIds.isEmpty) return const [];
  final nodes = ref.watch(workspaceProvider);
  final selected = [
    for (final n in nodes)
      if (selectedIds.contains(n.id)) n,
  ];
  if (selected.isEmpty) return const [];
  if (selected.any((n) => n.brand != ProjectorBrand.christie)) {
    return const [];
  }
  return selected;
}

/// Customizable Christie panel: pages of cards of built-in Christie controls
/// and custom raw TCP 3002 commands, saved to `christie_panel.json`.
@Riverpod(keepAlive: true)
class ChristiePanelNotifier extends _$ChristiePanelNotifier {
  static String get _filePath => appConfigFilePath('christie_panel.json');

  @override
  ChristiePanel build() {
    final saved = readJsonConfigOrQuarantine(
      _filePath,
      'Christie panel',
      (json) => ChristiePanel.fromJson(json, source: _filePath),
    );
    if (saved != null) return saved;
    final initial = buildDefaultChristiePanel();
    _save(initial);
    return initial;
  }

  void _save(ChristiePanel panel) {
    saveConfigFileSync(_filePath, 'Christie panel', panel.toJsonString());
  }

  void edit(ChristiePanel Function(ChristiePanel panel) change) {
    final next = change(state);
    state = next;
    _save(next);
  }

  void resetToDefault() {
    final next = buildDefaultChristiePanel();
    state = next;
    _save(next);
  }
}
