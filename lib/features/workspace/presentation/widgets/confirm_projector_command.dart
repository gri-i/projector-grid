import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/command_source.dart';
import '../../domain/projector_command.dart';
import '../../domain/projector_node.dart';
import '../providers/selection_provider.dart';
import '../providers/workspace_provider.dart';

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
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.power_settings_new),
      title: Text(
        targets.length == 1
            ? 'Turn off projector?'
            : 'Turn off ${targets.length} projectors?',
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Are you sure you want to turn off the following projectors? They will enter standby and the image will disappear.',
              ),
              const SizedBox(height: 16),
              for (final node in targets)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('${node.name}\n${node.ipAddress}'),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Turn off'),
        ),
      ],
    ),
  );
  if (confirmed == true && context.mounted && notifier.sessionId == session) {
    await notifier.sendCommandToConfirmedNodes(targets, command);
  }
}
