import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/command_source.dart';
import '../../domain/projector_command.dart';
import '../../domain/projector_node.dart';
import '../providers/selection_provider.dart';
import '../providers/workspace_provider.dart';
import 'common/confirm_dialog.dart';

/// Manual UI commands only. Automation retains its explicitly configured flow.
Future<void> sendSelectedCommand(
  BuildContext context,
  WidgetRef ref,
  String command,
) async {
  final notifier = ref.read(workspaceProvider.notifier);
  if (projectorCommandFromLegacy(command) != ProjectorCommand.powerOff) {
    await notifier.sendCommandToSelected(
      command,
      source: CommandSource.controlBar,
    );
    return;
  }
  final session = notifier.sessionId;
  final selected = ref.read(selectionProvider);
  final targets = ref
      .read(workspaceProvider)
      .where(
        (n) =>
            selected.contains(n.id) &&
            (n.connectionStatus == ConnectionStatus.connected ||
                n.connectionStatus == ConnectionStatus.unprotected),
      )
      .toList();
  if (targets.isEmpty) return;
  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ConfirmDialog<bool>(
      icon: Icons.power_settings_new,
      destructive: true,
      escapeValue: false,
      guardPresses: true,
      title: targets.length == 1
          ? 'Turn off projector?'
          : 'Turn off ${targets.length} projectors?',
      subtitle:
          'They will enter standby and the image will disappear.',
      targets: [
        for (final node in targets)
          ConfirmTarget(model: node.name, address: node.ipAddress),
      ],
      actions: const [
        ConfirmAction(label: 'Cancel', value: false),
        ConfirmAction(
          label: 'Turn off',
          value: true,
          kind: ConfirmActionKind.destructive,
        ),
      ],
    ),
  );
  if (confirmed == true && context.mounted && notifier.sessionId == session) {
    await notifier.sendCommandToConfirmedNodes(targets, command);
  }
}
