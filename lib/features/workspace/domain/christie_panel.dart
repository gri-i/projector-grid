/// Customizable Panel data model, built-in Christie command catalog, and pure
/// edit/search operations for Christie projectors (persisted in
/// `christie_panel.json`), mirroring Panasonic's `CommandPanel` UX.
library;

import 'dart:convert';

import '../../../core/services/app_log_file.dart';
import '../../../core/services/lenient_json.dart';
import 'custom_command.dart';
import 'panel_icons.dart';

/// Categories shown in the Christie Command Library dialog.
enum ChristieLibraryCategory {
  light('Light & color'),
  menus('Projector menus'),
  lens('Lens'),
  device('Device & network');

  const ChristieLibraryCategory(this.label);
  final String label;
}

/// Built-in Christie control/setting entry that can be placed on any Christie
/// Panel card.
class ChristiePanelEntry {
  final String id;
  final String name;
  final String description;
  final ChristieLibraryCategory category;
  final String icon;

  const ChristiePanelEntry({
    required this.id,
    required this.name,
    required this.description,
    required this.category,
    required this.icon,
  });
}

/// All built-in Christie controls/settings available in the Christie Command
/// Library. IDs are stable because saved `christie_panel.json` files reference
/// them.
const List<ChristiePanelEntry> kChristiePanelEntries = [
  // Light & color
  ChristiePanelEntry(
    id: 'light-output',
    name: 'Light output',
    description: 'Switch between LiteLOC and Manual RGB laser mode.',
    category: ChristieLibraryCategory.light,
    icon: 'brightness',
  ),
  ChristiePanelEntry(
    id: 'master-brightness',
    name: 'Master brightness',
    description: 'Adjust overall laser or lamp output level.',
    category: ChristieLibraryCategory.light,
    icon: 'brightness',
  ),
  ChristiePanelEntry(
    id: 'color-levels',
    name: 'Color levels',
    description: 'Adjust individual Red, Green, and Blue laser levels.',
    category: ChristieLibraryCategory.light,
    icon: 'palette',
  ),

  // Projector menus
  ChristiePanelEntry(
    id: 'menu-image',
    name: 'Image',
    description: 'Open Christie Image settings menu.',
    category: ChristieLibraryCategory.menus,
    icon: 'image',
  ),
  ChristiePanelEntry(
    id: 'menu-color',
    name: 'Color',
    description: 'Open Christie Color & gamut settings menu.',
    category: ChristieLibraryCategory.menus,
    icon: 'palette',
  ),
  ChristiePanelEntry(
    id: 'menu-laser',
    name: 'Laser',
    description: 'Open Christie Laser / lamp settings menu.',
    category: ChristieLibraryCategory.menus,
    icon: 'brightness',
  ),
  ChristiePanelEntry(
    id: 'warp-twist',
    name: 'Warp / Twist',
    description: 'Open Christie live Twist warp editor (single or wall).',
    category: ChristieLibraryCategory.menus,
    icon: 'grid',
  ),
  ChristiePanelEntry(
    id: 'menu-convergence',
    name: 'Convergence',
    description: 'Open Christie Convergence menu.',
    category: ChristieLibraryCategory.menus,
    icon: 'blend',
  ),
  ChristiePanelEntry(
    id: 'menu-system',
    name: 'System',
    description: 'Open Christie System menu.',
    category: ChristieLibraryCategory.menus,
    icon: 'settings',
  ),
  ChristiePanelEntry(
    id: 'menu-orientation',
    name: 'Orientation / inputs',
    description: 'Open Christie orientation and input settings.',
    category: ChristieLibraryCategory.menus,
    icon: 'desktop',
  ),
  ChristiePanelEntry(
    id: 'menu-lens',
    name: 'Precise lens',
    description: 'Open Christie precise lens motor dialog.',
    category: ChristieLibraryCategory.lens,
    icon: 'lens',
  ),

  // Lens actions
  ChristiePanelEntry(
    id: 'lens-lock',
    name: 'Lens lock',
    description: 'Lock or unlock Christie motorized lens axes.',
    category: ChristieLibraryCategory.lens,
    icon: 'lens',
  ),
  ChristiePanelEntry(
    id: 'lens-calibration',
    name: 'Lens calibration',
    description: 'Run full motorized lens calibration (LCB).',
    category: ChristieLibraryCategory.lens,
    icon: 'tune',
  ),
  ChristiePanelEntry(
    id: 'lens-home',
    name: 'Lens home',
    description: 'Move Christie lens motors to home position.',
    category: ChristieLibraryCategory.lens,
    icon: 'lens',
  ),

  // Device & network
  ChristiePanelEntry(
    id: 'change-ip',
    name: 'Change IP address',
    description: 'Configure static IPv4 settings on the selected projector.',
    category: ChristieLibraryCategory.device,
    icon: 'lan',
  ),
  ChristiePanelEntry(
    id: 'web-ui',
    name: 'Web interface',
    description: 'Open the projector web interface in the browser.',
    category: ChristieLibraryCategory.device,
    icon: 'desktop',
  ),
  ChristiePanelEntry(
    id: 'factory-reset',
    name: 'Factory reset',
    description: 'Reset projector settings to factory defaults.',
    category: ChristieLibraryCategory.device,
    icon: 'power',
  ),
];

final Map<String, ChristiePanelEntry> _entryById = {
  for (final e in kChristiePanelEntries) e.id: e,
};

ChristiePanelEntry? christiePanelEntryById(String id) => _entryById[id];

/// One row inside a [ChristiePanelCard]: either a built-in [entry] or a
/// user-defined [raw] Christie TCP 3002 command.
class ChristiePanelItem {
  final String id;
  final String? entry;
  final CustomCommand? raw;
  final String? label;

  const ChristiePanelItem({required this.id, this.entry, this.raw, this.label});

  bool get isRaw => raw != null;

  ChristiePanelEntry? get libraryEntry =>
      entry == null ? null : christiePanelEntryById(entry!);

  String get displayName =>
      label ?? raw?.name ?? libraryEntry?.name ?? entry ?? 'Unknown';

  ChristiePanelItem copyWith({Object? label = _keep, CustomCommand? raw}) =>
      ChristiePanelItem(
        id: id,
        entry: entry,
        raw: raw ?? this.raw,
        label: identical(label, _keep) ? this.label : label as String?,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (entry != null) 'entry': entry,
    if (raw != null) 'raw': raw!.toJson(),
    if (label != null) 'label': label,
  };
}

const Object _keep = Object();

class ChristiePanelCard {
  final String id;
  final String title;
  final String icon;
  final bool collapsed;
  final List<ChristiePanelItem> items;

  const ChristiePanelCard({
    required this.id,
    required this.title,
    this.icon = kDefaultPanelIcon,
    this.collapsed = false,
    this.items = const [],
  });

  ChristiePanelCard copyWith({
    String? title,
    String? icon,
    bool? collapsed,
    List<ChristiePanelItem>? items,
  }) => ChristiePanelCard(
    id: id,
    title: title ?? this.title,
    icon: icon ?? this.icon,
    collapsed: collapsed ?? this.collapsed,
    items: items ?? this.items,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'icon': icon,
    'collapsed': collapsed,
    'items': [for (final i in items) i.toJson()],
  };
}

class ChristiePanelPage {
  final String id;
  final String name;
  final List<ChristiePanelCard> cards;

  const ChristiePanelPage({
    required this.id,
    required this.name,
    this.cards = const [],
  });

  Iterable<ChristiePanelItem> get items => cards.expand((c) => c.items);

  ChristiePanelPage copyWith({String? name, List<ChristiePanelCard>? cards}) =>
      ChristiePanelPage(
        id: id,
        name: name ?? this.name,
        cards: cards ?? this.cards,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'cards': [for (final c in cards) c.toJson()],
  };
}

class ChristiePanel {
  static const int version = 1;
  static const String _what = 'Christie panel';

  final String page;
  final List<ChristiePanelPage> pages;

  const ChristiePanel({required this.page, required this.pages});

  ChristiePanelPage get currentPage =>
      pages.firstWhere((p) => p.id == page, orElse: () => pages.first);

  bool get isBlank => pages.length == 1 && pages.single.cards.isEmpty;

  ChristiePanel copyWith({String? page, List<ChristiePanelPage>? pages}) =>
      ChristiePanel(page: page ?? this.page, pages: pages ?? this.pages);

  String toJsonString() => jsonEncode(toJson());

  Map<String, dynamic> toJson() => {
    'version': version,
    'page': page,
    'pages': [for (final p in pages) p.toJson()],
  };

  factory ChristiePanel.fromJson(Object? json, {required String source}) {
    if (json is! Map) throw const FormatException('the root is not an object');
    final root = LenientJson(json.cast<String, dynamic>(), _what);
    final pageId = root.readStringOrNull('page');
    final rawPages = root.readList('pages') ?? const [];
    final pages = <ChristiePanelPage>[];
    for (var i = 0; i < rawPages.length; i++) {
      try {
        pages.add(_readPage(rawPages[i]));
      } catch (cause) {
        AppLog.error(
          'Christie panel load',
          'page ${i + 1} dropped in $source ($cause)',
          null,
        );
      }
    }
    if (pages.isEmpty) return buildDefaultChristiePanel();
    final shown = pages.any((p) => p.id == pageId) ? pageId! : pages.first.id;
    return ChristiePanel(page: shown, pages: pages);
  }

  static ChristiePanelPage _readPage(Object? json) {
    final map = (json as Map).cast<String, dynamic>();
    final reader = LenientJson(map, _what);
    final rawCards = reader.readList('cards') ?? const [];
    final cards = <ChristiePanelCard>[];
    for (final rawCard in rawCards) {
      try {
        cards.add(_readCard(rawCard));
      } catch (_) {}
    }
    return ChristiePanelPage(
      id: map['id'] as String,
      name: reader.readString('name', 'Panel'),
      cards: cards,
    );
  }

  static ChristiePanelCard _readCard(Object? json) {
    final map = (json as Map).cast<String, dynamic>();
    final reader = LenientJson(map, _what);
    final rawItems = reader.readList('items') ?? const [];
    final items = <ChristiePanelItem>[];
    for (final rawItem in rawItems) {
      try {
        items.add(_readItem(rawItem));
      } catch (_) {}
    }
    return ChristiePanelCard(
      id: map['id'] as String,
      title: reader.readString('title', ''),
      icon: reader.readString('icon', kDefaultPanelIcon),
      collapsed: reader.readBool('collapsed', false),
      items: items,
    );
  }

  static ChristiePanelItem _readItem(Object? json) {
    final map = (json as Map).cast<String, dynamic>();
    final reader = LenientJson(map, _what);
    final id = map['id'] as String;
    final entry = map['entry'];
    final raw = map['raw'];
    if ((entry == null) == (raw == null)) {
      throw const FormatException('item needs exactly one of entry and raw');
    }
    if (raw != null) {
      return ChristiePanelItem(
        id: id,
        raw: CustomCommand.fromJson((raw as Map).cast<String, dynamic>()),
        label: reader.readStringOrNull('label'),
      );
    }
    final entryId = entry as String;
    if (christiePanelEntryById(entryId) == null) {
      throw FormatException('unknown Christie entry: $entryId');
    }
    return ChristiePanelItem(
      id: id,
      entry: entryId,
      label: reader.readStringOrNull('label'),
    );
  }
}

/// Default customizable Christie panel containing all Light, Menu, and Device
/// settings previously split across the fixed Light and Settings tabs.
ChristiePanel buildDefaultChristiePanel() {
  var item = 0;
  ChristiePanelItem entry(String id) =>
      ChristiePanelItem(id: 'ci-${++item}', entry: id);

  return ChristiePanel(
    page: 'cp-1',
    pages: [
      ChristiePanelPage(
        id: 'cp-1',
        name: 'Panel',
        cards: [
          ChristiePanelCard(
            id: 'cc-1',
            title: 'Light',
            icon: 'brightness',
            items: [
              entry('light-output'),
              entry('master-brightness'),
              entry('color-levels'),
            ],
          ),
          ChristiePanelCard(
            id: 'cc-2',
            title: 'Projector menus',
            icon: 'tune',
            items: [
              entry('menu-image'),
              entry('menu-color'),
              entry('menu-laser'),
              entry('warp-twist'),
              entry('menu-convergence'),
              entry('menu-system'),
              entry('menu-orientation'),
            ],
          ),
          ChristiePanelCard(
            id: 'cc-3',
            title: 'Device & network',
            icon: 'lan',
            items: [
              entry('change-ip'),
              entry('web-ui'),
              entry('factory-reset'),
            ],
          ),
        ],
      ),
    ],
  );
}

// ── Pure Edit Operations ────────────────────────────────────────────────────

String _nextId(String prefix, Iterable<String> used) {
  final set = used.toSet();
  for (var i = 1; ; i++) {
    final candidate = '$prefix-$i';
    if (!set.contains(candidate)) return candidate;
  }
}

ChristiePanel selectChristiePage(ChristiePanel panel, String pageId) {
  if (!panel.pages.any((p) => p.id == pageId)) return panel;
  return panel.copyWith(page: pageId);
}

ChristiePanel addChristiePage(ChristiePanel panel, String name) {
  final clean = name.trim();
  if (clean.isEmpty) return panel;
  final id = _nextId('cp', panel.pages.map((p) => p.id));
  return ChristiePanel(
    page: id,
    pages: [
      ...panel.pages,
      ChristiePanelPage(id: id, name: clean),
    ],
  );
}

ChristiePanel renameChristiePage(
  ChristiePanel panel,
  String pageId,
  String name,
) {
  final clean = name.trim();
  if (clean.isEmpty) return panel;
  return panel.copyWith(
    pages: [
      for (final p in panel.pages) p.id == pageId ? p.copyWith(name: clean) : p,
    ],
  );
}

ChristiePanel deleteChristiePage(ChristiePanel panel, String pageId) {
  if (panel.pages.length <= 1) return panel;
  final remaining = [
    for (final p in panel.pages)
      if (p.id != pageId) p,
  ];
  final shown = remaining.any((p) => p.id == panel.page)
      ? panel.page
      : remaining.first.id;
  return ChristiePanel(page: shown, pages: remaining);
}

ChristiePanel addChristieCard(
  ChristiePanel panel,
  String pageId,
  String title, {
  String icon = kDefaultPanelIcon,
}) {
  final clean = title.trim();
  if (clean.isEmpty) return panel;
  final allCardIds = panel.pages.expand((p) => p.cards).map((c) => c.id);
  final id = _nextId('cc', allCardIds);
  final card = ChristiePanelCard(id: id, title: clean, icon: icon);
  return panel.copyWith(
    pages: [
      for (final p in panel.pages)
        p.id == pageId ? p.copyWith(cards: [...p.cards, card]) : p,
    ],
  );
}

ChristiePanel _mapCard(
  ChristiePanel panel,
  String cardId,
  ChristiePanelCard Function(ChristiePanelCard) update,
) => panel.copyWith(
  pages: [
    for (final p in panel.pages)
      p.copyWith(
        cards: [for (final c in p.cards) c.id == cardId ? update(c) : c],
      ),
  ],
);

ChristiePanel renameChristieCard(
  ChristiePanel panel,
  String cardId,
  String title,
) {
  final clean = title.trim();
  if (clean.isEmpty) return panel;
  return _mapCard(panel, cardId, (c) => c.copyWith(title: clean));
}

ChristiePanel setChristieCardIcon(
  ChristiePanel panel,
  String cardId,
  String icon,
) => _mapCard(panel, cardId, (c) => c.copyWith(icon: icon));

ChristiePanel setChristieCardCollapsed(
  ChristiePanel panel,
  String cardId,
  bool collapsed,
) => _mapCard(panel, cardId, (c) => c.copyWith(collapsed: collapsed));

ChristiePanel setAllChristieCollapsed(
  ChristiePanel panel,
  String pageId,
  bool collapsed,
) => panel.copyWith(
  pages: [
    for (final p in panel.pages)
      p.id == pageId
          ? p.copyWith(
              cards: [
                for (final c in p.cards) c.copyWith(collapsed: collapsed),
              ],
            )
          : p,
  ],
);

ChristiePanel deleteChristieCard(ChristiePanel panel, String cardId) =>
    panel.copyWith(
      pages: [
        for (final p in panel.pages)
          p.copyWith(
            cards: [
              for (final c in p.cards)
                if (c.id != cardId) c,
            ],
          ),
      ],
    );

ChristiePanel moveChristieCard(
  ChristiePanel panel,
  String cardId,
  String toPageId,
  int index,
) {
  ChristiePanelCard? moving;
  final stripped = <ChristiePanelPage>[];
  for (final p in panel.pages) {
    final cards = <ChristiePanelCard>[];
    for (final c in p.cards) {
      if (c.id == cardId) {
        moving = c;
      } else {
        cards.add(c);
      }
    }
    stripped.add(p.copyWith(cards: cards));
  }
  if (moving == null) return panel;
  return panel.copyWith(
    pages: [
      for (final p in stripped)
        if (p.id == toPageId)
          p.copyWith(
            cards: [
              ...p.cards.take(index.clamp(0, p.cards.length)),
              moving,
              ...p.cards.skip(index.clamp(0, p.cards.length)),
            ],
          )
        else
          p,
    ],
  );
}

ChristiePanel addChristieEntryItem(
  ChristiePanel panel,
  String cardId,
  String entryId, {
  String? label,
}) {
  if (christiePanelEntryById(entryId) == null) return panel;
  final allItemIds = panel.pages.expand((p) => p.items).map((item) => item.id);
  final id = _nextId('ci', allItemIds);
  final item = ChristiePanelItem(id: id, entry: entryId, label: label);
  return _mapCard(
    panel,
    cardId,
    (c) => c.copyWith(collapsed: false, items: [...c.items, item]),
  );
}

ChristiePanel addChristieRawItem(
  ChristiePanel panel,
  String cardId, {
  required String name,
  required String command,
}) {
  final cleanName = name.trim();
  final cleanCmd = command.trim();
  if (cleanName.isEmpty || cleanCmd.isEmpty) return panel;
  final allItemIds = panel.pages.expand((p) => p.items).map((item) => item.id);
  final id = _nextId('ci', allItemIds);
  final raw = CustomCommand(id: id, name: cleanName, command: cleanCmd);
  return _mapCard(
    panel,
    cardId,
    (c) => c.copyWith(
      collapsed: false,
      items: [
        ...c.items,
        ChristiePanelItem(id: id, raw: raw),
      ],
    ),
  );
}

ChristiePanel renameChristieItem(
  ChristiePanel panel,
  String itemId,
  String label,
) {
  final clean = label.trim();
  return panel.copyWith(
    pages: [
      for (final p in panel.pages)
        p.copyWith(
          cards: [
            for (final c in p.cards)
              c.copyWith(
                items: [
                  for (final i in c.items)
                    if (i.id == itemId)
                      i.raw != null
                          ? i.copyWith(
                              raw: CustomCommand(
                                id: i.raw!.id,
                                name: clean.isEmpty ? i.raw!.name : clean,
                                command: i.raw!.command,
                              ),
                              label: null,
                            )
                          : i.copyWith(label: clean.isEmpty ? null : clean)
                    else
                      i,
                ],
              ),
          ],
        ),
    ],
  );
}

ChristiePanel deleteChristieItem(ChristiePanel panel, String itemId) =>
    panel.copyWith(
      pages: [
        for (final p in panel.pages)
          p.copyWith(
            cards: [
              for (final c in p.cards)
                c.copyWith(
                  items: [
                    for (final i in c.items)
                      if (i.id != itemId) i,
                  ],
                ),
            ],
          ),
      ],
    );

ChristiePanel moveChristieItem(
  ChristiePanel panel,
  String itemId,
  String toCardId,
  int index,
) {
  ChristiePanelItem? moving;
  final stripped = <ChristiePanelPage>[];
  for (final p in panel.pages) {
    final cards = <ChristiePanelCard>[];
    for (final c in p.cards) {
      final items = <ChristiePanelItem>[];
      for (final i in c.items) {
        if (i.id == itemId) {
          moving = i;
        } else {
          items.add(i);
        }
      }
      cards.add(c.copyWith(items: items));
    }
    stripped.add(p.copyWith(cards: cards));
  }
  if (moving == null) return panel;
  return panel.copyWith(
    pages: [
      for (final p in stripped)
        p.copyWith(
          cards: [
            for (final c in p.cards)
              if (c.id == toCardId)
                c.copyWith(
                  collapsed: false,
                  items: [
                    ...c.items.take(index.clamp(0, c.items.length)),
                    moving,
                    ...c.items.skip(index.clamp(0, c.items.length)),
                  ],
                )
              else
                c,
          ],
        ),
    ],
  );
}

class ChristiePanelSearchResult {
  final ChristiePanelPage page;
  final ChristiePanelCard card;
  final List<ChristiePanelItem> items;

  const ChristiePanelSearchResult({
    required this.page,
    required this.card,
    required this.items,
  });
}

List<ChristiePanelSearchResult> searchChristiePanel(
  ChristiePanel panel,
  String query,
) {
  final words = query
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return const [];

  bool matches(String text) {
    final lower = text.toLowerCase();
    return words.every(lower.contains);
  }

  final results = <ChristiePanelSearchResult>[];
  for (final page in panel.pages) {
    for (final card in page.cards) {
      final matched = [
        for (final item in card.items)
          if (matches(
            '${card.title} ${item.displayName} ${item.libraryEntry?.description ?? ''} ${item.raw?.command ?? ''}',
          ))
            item,
      ];
      if (matched.isNotEmpty) {
        results.add(
          ChristiePanelSearchResult(page: page, card: card, items: matched),
        );
      }
    }
  }
  return results;
}
