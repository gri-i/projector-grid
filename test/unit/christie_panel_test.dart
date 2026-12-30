import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/christie_panel.dart';

void main() {
  test('buildDefaultChristiePanel includes Light, Projector menus, and Device & network', () {
    final panel = buildDefaultChristiePanel();
    expect(panel.pages, hasLength(1));
    final cards = panel.currentPage.cards;
    expect(cards.map((c) => c.title), [
      'Light',
      'Projector menus',
      'Device & network',
    ]);
    expect(cards[0].items.map((i) => i.entry), [
      'light-output',
      'master-brightness',
      'color-levels',
    ]);
    expect(cards[1].items.map((i) => i.entry), contains('warp-twist'));
    expect(cards[2].items.map((i) => i.entry), [
      'change-ip',
      'web-ui',
      'factory-reset',
    ]);
  });

  test('ChristiePanel JSON round-trips built-in and raw commands', () {
    var panel = buildDefaultChristiePanel();
    panel = addChristieCard(panel, 'cp-1', 'Custom show', icon: 'command');
    final customCardId = panel.currentPage.cards.last.id;
    panel = addChristieRawItem(
      panel,
      customCardId,
      name: 'LiteLOC raw',
      command: '(LAS+MODE 3)',
    );
    panel = setChristieCardCollapsed(panel, 'cc-1', true);

    final decoded = ChristiePanel.fromJson(
      jsonDecode(panel.toJsonString()),
      source: 'test',
    );
    expect(decoded.currentPage.cards, hasLength(4));
    expect(decoded.currentPage.cards.first.collapsed, isTrue);
    final customCard = decoded.currentPage.cards.last;
    expect(customCard.title, 'Custom show');
    expect(customCard.icon, 'command');
    expect(customCard.items, hasLength(1));
    expect(customCard.items.single.isRaw, isTrue);
    expect(customCard.items.single.raw?.command, '(LAS+MODE 3)');
  });

  test('page, card, and item edit operations update state purely', () {
    var panel = buildDefaultChristiePanel();
    panel = addChristiePage(panel, 'Show');
    expect(panel.pages, hasLength(2));
    expect(panel.currentPage.name, 'Show');

    final showPageId = panel.currentPage.id;
    panel = renameChristiePage(panel, showPageId, 'Main Show');
    expect(panel.currentPage.name, 'Main Show');

    panel = addChristieCard(panel, showPageId, 'Quick', icon: 'tune');
    final quickId = panel.currentPage.cards.single.id;
    panel = renameChristieCard(panel, quickId, 'Quick Controls');
    panel = setChristieCardIcon(panel, quickId, 'lens');
    panel = addChristieEntryItem(panel, quickId, 'lens-lock');
    panel = addChristieEntryItem(panel, quickId, 'lens-home');

    var quick = panel.currentPage.cards.single;
    expect(quick.title, 'Quick Controls');
    expect(quick.icon, 'lens');
    expect(quick.items.map((i) => i.entry), ['lens-lock', 'lens-home']);

    // Reorder items inside card
    panel = moveChristieItem(panel, quick.items.last.id, quickId, 0);
    quick = panel.currentPage.cards.single;
    expect(quick.items.map((i) => i.entry), ['lens-home', 'lens-lock']);

    // Rename item
    panel = renameChristieItem(panel, quick.items.first.id, 'Reset lens');
    expect(
      panel.currentPage.cards.single.items.first.displayName,
      'Reset lens',
    );

    // Delete item
    panel = deleteChristieItem(panel, quick.items.first.id);
    expect(panel.currentPage.cards.single.items, hasLength(1));

    // Move card back to page 1 and delete Show page
    panel = moveChristieCard(panel, quickId, 'cp-1', 0);
    panel = deleteChristiePage(panel, showPageId);
    expect(panel.pages, hasLength(1));
    expect(panel.currentPage.cards.first.id, quickId);

    // Collapse all / expand all
    panel = setAllChristieCollapsed(panel, 'cp-1', true);
    expect(panel.currentPage.cards.every((c) => c.collapsed), isTrue);
    panel = setAllChristieCollapsed(panel, 'cp-1', false);
    expect(panel.currentPage.cards.every((c) => !c.collapsed), isTrue);
  });

  test('searchChristiePanel matches card titles, item names, descriptions, and raw commands', () {
    var panel = buildDefaultChristiePanel();
    panel = addChristieRawItem(
      panel,
      'cc-1',
      name: 'Macro 1',
      command: '(PWR 1)',
    );

    final warpResults = searchChristiePanel(panel, 'twist');
    expect(warpResults, hasLength(1));
    expect(warpResults.single.card.title, 'Projector menus');
    expect(warpResults.single.items.single.entry, 'warp-twist');

    final rawResults = searchChristiePanel(panel, 'pwr');
    expect(rawResults, hasLength(1));
    expect(rawResults.single.items.single.displayName, 'Macro 1');

    expect(searchChristiePanel(panel, '   '), isEmpty);
  });
}
