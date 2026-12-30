import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_theme.dart';
import '../../../domain/christie_panel.dart';
import '../../providers/christie_panel_provider.dart';
import '../common/app_dropdown.dart';
import '../common/dialog_parts.dart';
import '../common/segmented_tabs.dart';
import '../dialog_title_bar.dart';
import '../panel/new_card_dialog.dart';
import '../panel/panel_icon_data.dart';

/// Opens the Christie Command Library dialog, allowing the user to add any
/// built-in Christie setting/control or a custom TCP 3002 command to a card on
/// the Christie Panel.
Future<void> showChristieCommandLibrary(
  BuildContext context, {
  String? cardId,
  String? initialQuery,
}) => showDialog<void>(
  context: context,
  builder: (_) =>
      ChristieCommandLibraryDialog(cardId: cardId, initialQuery: initialQuery),
);

class ChristieCommandLibraryDialog extends ConsumerStatefulWidget {
  const ChristieCommandLibraryDialog({
    super.key,
    this.cardId,
    this.initialQuery,
  });

  final String? cardId;
  final String? initialQuery;

  @override
  ConsumerState<ChristieCommandLibraryDialog> createState() =>
      _ChristieCommandLibraryDialogState();
}

class _ChristieCommandLibraryDialogState
    extends ConsumerState<ChristieCommandLibraryDialog> {
  late final _search = TextEditingController(text: widget.initialQuery);
  final _customName = TextEditingController();
  final _customCommand = TextEditingController();

  /// 0 = Built-in Library, 1 = Custom TCP 3002 Command.
  int _mode = 0;
  ChristieLibraryCategory? _category;
  String? _targetCardId;
  String? _addedBanner;

  @override
  void initState() {
    super.initState();
    final panel = ref.read(christiePanelProvider);
    final cards = panel.currentPage.cards;
    _targetCardId = widget.cardId ?? (cards.isNotEmpty ? cards.first.id : null);
  }

  @override
  void dispose() {
    _search.dispose();
    _customName.dispose();
    _customCommand.dispose();
    super.dispose();
  }

  Future<String?> _ensureTargetCard() async {
    final panel = ref.read(christiePanelProvider);
    final page = panel.currentPage;
    if (_targetCardId != null && page.cards.any((c) => c.id == _targetCardId)) {
      return _targetCardId;
    }
    if (page.cards.isNotEmpty) {
      setState(() => _targetCardId = page.cards.first.id);
      return page.cards.first.id;
    }
    final made = await showNewCardDialog(context, pageName: page.name);
    if (made == null || !mounted) return null;
    ref
        .read(christiePanelProvider.notifier)
        .edit((p) => addChristieCard(p, page.id, made.title, icon: made.icon));
    final created = ref.read(christiePanelProvider).currentPage.cards.last.id;
    setState(() => _targetCardId = created);
    return created;
  }

  Future<void> _addEntry(ChristiePanelEntry entry) async {
    final cardId = await _ensureTargetCard();
    if (cardId == null || !mounted) return;
    ref
        .read(christiePanelProvider.notifier)
        .edit((p) => addChristieEntryItem(p, cardId, entry.id));
    setState(() => _addedBanner = 'Added "${entry.name}"');
  }

  Future<void> _addCustom() async {
    final name = _customName.text.trim();
    final cmd = _customCommand.text.trim();
    if (name.isEmpty || cmd.isEmpty) return;
    final cardId = await _ensureTargetCard();
    if (cardId == null || !mounted) return;
    ref
        .read(christiePanelProvider.notifier)
        .edit((p) => addChristieRawItem(p, cardId, name: name, command: cmd));
    _customName.clear();
    _customCommand.clear();
    setState(() => _addedBanner = 'Added "$name"');
  }

  List<ChristiePanelEntry> _filteredEntries() {
    final query = _search.text.trim().toLowerCase();
    return [
      for (final e in kChristiePanelEntries)
        if ((_category == null || e.category == _category) &&
            (query.isEmpty ||
                e.name.toLowerCase().contains(query) ||
                e.description.toLowerCase().contains(query)))
          e,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final panel = ref.watch(christiePanelProvider);
    final cards = panel.currentPage.cards;
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    final sc = AppStatusColors.of(context);
    final surfaces = DialogSurfaces.of(context);

    final activeCardId =
        (_targetCardId != null && cards.any((c) => c.id == _targetCardId))
        ? _targetCardId
        : (cards.isNotEmpty ? cards.first.id : null);

    return Dialog(
      clipBehavior: Clip.antiAlias,
      backgroundColor: surfaces.body,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 620),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const DialogTitleBar(
              icon: Icons.library_add_outlined,
              title: 'Christie Command Library',
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10,
                children: [
                  SegmentedTabs<int>(
                    selected: _mode,
                    onChanged: (v) => setState(() => _mode = v),
                    tabs: const [
                      SegmentedTab(value: 0, label: 'Built-in settings'),
                      SegmentedTab(value: 1, label: 'Custom TCP 3002 command'),
                    ],
                  ),
                  Row(
                    spacing: 10,
                    children: [
                      Text('Target card', style: t.label),
                      Expanded(
                        child: AppDropdown<String>(
                          key: ValueKey('christie-lib-target-$activeCardId'),
                          value: activeCardId,
                          hintText: 'No cards yet',
                          items: [
                            for (final c in cards)
                              AppDropdownItem(value: c.id, label: c.title),
                          ],
                          onChanged: (id) => setState(() => _targetCardId = id),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          final made = await showNewCardDialog(
                            context,
                            pageName: panel.currentPage.name,
                          );
                          if (made == null || !mounted) return;
                          ref
                              .read(christiePanelProvider.notifier)
                              .edit(
                                (p) => addChristieCard(
                                  p,
                                  panel.currentPage.id,
                                  made.title,
                                  icon: made.icon,
                                ),
                              );
                          final created = ref
                              .read(christiePanelProvider)
                              .currentPage
                              .cards
                              .last
                              .id;
                          setState(() => _targetCardId = created);
                        },
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('New card'),
                      ),
                    ],
                  ),
                  if (_addedBanner != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: sc.success.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: sc.success.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.check_circle_outline,
                            size: 16,
                            color: sc.success,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _addedBanner!,
                              style: t.description.copyWith(color: sc.success),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: _mode == 0
                  ? _builtInBody(context, t, cs)
                  : _customBody(context),
            ),
            DialogFooter(
              actionLabel: _mode == 1 ? 'Add command' : 'Done',
              widestActionLabel: 'Add command',
              onAction: _mode == 1
                  ? (_customName.text.trim().isNotEmpty &&
                            _customCommand.text.trim().isNotEmpty
                        ? _addCustom
                        : null)
                  : () => Navigator.of(context).pop(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _builtInBody(BuildContext context, AppText t, ColorScheme cs) {
    final entries = _filteredEntries();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          TextField(
            controller: _search,
            style: plainFieldStyle,
            onChanged: (_) => setState(() {}),
            decoration: dialogFieldDecoration(
              context,
              hintText: 'Search Christie settings',
              prefixIcon: Icons.search,
              pill: true,
            ),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              ChoiceChip(
                label: const Text('All'),
                selected: _category == null,
                onSelected: (_) => setState(() => _category = null),
              ),
              for (final cat in ChristieLibraryCategory.values)
                ChoiceChip(
                  label: Text(cat.label),
                  selected: _category == cat,
                  onSelected: (_) => setState(() => _category = cat),
                ),
            ],
          ),
          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: Text(
                      'No matching Christie settings',
                      style: t.description,
                    ),
                  )
                : ListView.separated(
                    itemCount: entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (context, i) {
                      final entry = entries[i];
                      return DialogCard(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            DialogIconTile(panelIconData(entry.icon), size: 30),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 2,
                                children: [
                                  Text(
                                    entry.name,
                                    style: t.body.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(entry.description, style: t.description),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            FilledButton.tonal(
                              key: ValueKey('christie-lib-add-${entry.id}'),
                              onPressed: () => _addEntry(entry),
                              child: const Text('Add'),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _customBody(BuildContext context) {
    return DialogScrollBody(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: DialogCard(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14,
          children: [
            LabeledField(
              label: 'Command name',
              child: TextField(
                controller: _customName,
                style: plainFieldStyle,
                onChanged: (_) => setState(() {}),
                decoration: dialogFieldDecoration(context),
              ),
            ),
            LabeledField(
              label: 'Christie TCP 3002 command',
              help: const FieldHelp(
                'Raw Christie TCP 3002 frame such as (LAS+MODE 3)',
              ),
              child: TextField(
                controller: _customCommand,
                style: monoFieldStyle,
                onChanged: (_) => setState(() {}),
                decoration: dialogFieldDecoration(
                  context,
                  hintText: '(LAS+MODE 3)',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
