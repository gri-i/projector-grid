import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import '../providers/app_settings_provider.dart';
import '../providers/project_provider.dart';
import '../widgets/about_dialog.dart';
import '../widgets/common/dialog_parts.dart';
import '../widgets/preferences_dialog.dart';
import '../widgets/top_menu_bar.dart';

String projectDisplayName(String? path) =>
    path
        ?.split(RegExp(r'[/\\]'))
        .last
        .replaceFirst(RegExp(r'\.pgrid$', caseSensitive: false), '') ??
    'Untitled Project';

/// Start and project-switcher screen for `Projector Grid`.
class ProjectsScreen extends ConsumerStatefulWidget {
  const ProjectsScreen({
    super.key,
    required this.onOpen,
    required this.canResume,
  });

  final VoidCallback onOpen;
  final bool canResume;

  @override
  ConsumerState<ProjectsScreen> createState() => _ProjectsScreenState();
}

class _ProjectsScreenState extends ConsumerState<ProjectsScreen> {
  bool _opening = false;

  Future<void> _open({bool create = false, String? path}) async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      if (create) {
        await TopMenuBar.newProject(context, ref);
        if (mounted) widget.onOpen();
        return;
      }
      final ok = await TopMenuBar.confirmUnsavedChanges(context, ref);
      if (!ok || !mounted) return;
      final notifier = ref.read(projectStateProvider.notifier);
      if (path == null) {
        final picked = await notifier.pickAndOpenProject(
          confirmChanges: () async =>
              context.mounted &&
              await TopMenuBar.confirmUnsavedChanges(context, ref),
        );
        if (mounted && picked && ref.read(projectStateProvider).failure == null) {
          widget.onOpen();
        }
      } else {
        await notifier.openProject(
          path,
          confirmChanges: () async =>
              context.mounted &&
              await TopMenuBar.confirmUnsavedChanges(context, ref),
        );
        if (mounted && ref.read(projectStateProvider).currentFilePath == path) {
          widget.onOpen();
        }
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final projects = ref.watch(projectStateProvider);
    final settings = ref.watch(appSettingsProvider);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final text = AppText.of(context);
    final pinnedPath = settings.openProjectOnStartup
        ? settings.startupProjectPath
        : '';

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          padding: const EdgeInsets.all(32),
          children: [
            Row(
              children: [
                const DialogIconTile(Icons.grid_view_rounded, size: 36),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Projector Grid', style: theme.textTheme.headlineMedium),
                      Text(
                        'Open a recent project or start a new workspace',
                        style: text.description,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Settings',
                  icon: const Icon(Icons.tune),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const PreferencesDialog(),
                  ),
                ),
                IconButton(
                  tooltip: 'About Projector Grid',
                  icon: const Icon(Icons.info_outline),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AppAboutDialog(),
                  ),
                ),
                if (widget.canResume) ...[
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: _opening ? null : widget.onOpen,
                    icon: const Icon(Icons.arrow_forward, size: 18),
                    label: const Text('Back to project'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 24),
            DialogCard(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.folder_outlined, color: cs.primary),
                      const SizedBox(width: 10),
                      Text('Projects', style: text.cardTitle),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      FilledButton.icon(
                        onPressed: _opening ? null : () => _open(create: true),
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('New Project'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _opening ? null : () => _open(),
                        icon: const Icon(Icons.folder_open_outlined, size: 18),
                        label: const Text('Open File…'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  const Divider(),
                  const SizedBox(height: 12),
                  Text('Recent Projects', style: text.cardTitle),
                  const SizedBox(height: 8),
                  if (projects.recentProjects.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        'No recent projects yet.',
                        style: text.description,
                      ),
                    ),
                  for (final path in projects.recentProjects)
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      leading: Icon(
                        pinnedPath == path
                            ? Icons.push_pin
                            : Icons.description_outlined,
                        color: pinnedPath == path
                            ? cs.primary
                            : cs.onSurfaceVariant,
                      ),
                      title: Text(projectDisplayName(path)),
                      subtitle: Text(
                        path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        tooltip: pinnedPath == path
                            ? 'Unpin startup project'
                            : 'Open automatically on startup',
                        icon: Icon(
                          pinnedPath == path
                              ? Icons.push_pin
                              : Icons.push_pin_outlined,
                          size: 18,
                          color: pinnedPath == path
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                        onPressed: () {
                          final notifier = ref.read(
                            appSettingsProvider.notifier,
                          );
                          if (pinnedPath == path) {
                            notifier.setStartupProject(false, path);
                          } else {
                            notifier.setStartupProject(true, path);
                          }
                        },
                      ),
                      onTap: _opening ? null : () => _open(path: path),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
