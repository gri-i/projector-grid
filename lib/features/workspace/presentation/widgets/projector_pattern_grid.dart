import 'package:material_ui/material_ui.dart';

class ProjectorPatternGrid extends StatelessWidget {
  const ProjectorPatternGrid({super.key, required this.patterns});

  final List<
    ({
      String label,
      Widget preview,
      bool active,
      VoidCallback? onPressed,
      GestureTapDownCallback? onSecondaryTapDown,
    })
  >
  patterns;

  @override
  Widget build(BuildContext context) => GridView.count(
    crossAxisCount: 3,
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    mainAxisSpacing: 6,
    crossAxisSpacing: 6,
    childAspectRatio: 1.4,
    children: [
      for (final pattern in patterns)
        GestureDetector(
          onSecondaryTapDown: pattern.onSecondaryTapDown,
          child: Tooltip(
            message: pattern.label,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.all(4),
                backgroundColor: pattern.active
                    ? Theme.of(context).colorScheme.primaryContainer
                    : null,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: pattern.onPressed,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  pattern.preview,
                  const SizedBox(height: 3),
                  Text(
                    pattern.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 9, height: 1.05),
                  ),
                ],
              ),
            ),
          ),
        ),
    ],
  );
}
