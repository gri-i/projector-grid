import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../domain/projector_node.dart';
import '../../providers/selection_provider.dart';
import '../../providers/workspace_provider.dart';
import '../christie_control_panel.dart';
import 'control_bar_parts.dart';
import 'control_bar_scroll.dart';
import 'input_card.dart';
import 'lens_card.dart';
import 'power_card.dart';
import 'test_pattern_card.dart';

class GeneralTab extends ConsumerWidget {
  const GeneralTab({super.key});

  static const _cards = <Widget>[
    PowerCard(),
    InputCard(),
    LensCard(),
    TestPatternCard(),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selectedIds = ref.watch(selectionProvider);
    final selectedNodes = selectedIds.isEmpty
        ? const <ProjectorNode>[]
        : ref
              .watch(workspaceProvider)
              .where((n) => selectedIds.contains(n.id))
              .toList();
    final brands = {for (final n in selectedNodes) n.brand};
    final allChristie =
        selectedNodes.isNotEmpty &&
        brands.length == 1 &&
        brands.first == ProjectorBrand.christie;
    final mixedBrands = brands.length > 1;

    if (allChristie) {
      return ChristieControlBar(nodes: selectedNodes);
    }

    // The bar walks its focus in attach order, and a dropdown (built under a
    // LayoutBuilder), the Lens setup fold and a favourite slot that can be
    // picked again attach their stops late: they would come after the card's
    // other controls, or after the last card. A group of its own for each card
    // keeps the order the eye reads: card by card, the controls of a card in
    // reading order.
    return ControlBarScroll(
      children: [
        if (mixedBrands)
          ControlBarCard(
            icon: Icons.info_outline,
            title: 'Mixed brands selected',
            child: Text(
              'Common Power and Shutter commands apply to all selected projectors. '
              'Select Panasonic or Christie projectors separately for brand-specific controls.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        for (final card in _cards) FocusTraversalGroup(child: card),
      ],
    );
  }
}
