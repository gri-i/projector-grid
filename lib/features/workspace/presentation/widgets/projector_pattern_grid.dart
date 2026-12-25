import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import 'control_bar/control_bar_parts.dart';
import 'custom_tooltip.dart';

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
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final dark = cs.brightness == Brightness.dark;
    final idleBorder = cs.outline.withValues(alpha: 0.6);
    final disabledBorder = commandDisabledBorderColor(cs);

    return GridView.count(
      crossAxisCount: 3,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 6,
      crossAxisSpacing: 6,
      childAspectRatio: 1.35,
      children: [
        for (final pattern in patterns)
          GestureDetector(
            onSecondaryTapDown: pattern.onSecondaryTapDown,
            child: CustomTooltip(
              message: pattern.label,
              child: OutlinedButton(
                style:
                    OutlinedButton.styleFrom(
                      padding: const EdgeInsets.all(6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: t.primary,
                      disabledForegroundColor: t.disabled,
                      backgroundColor: pattern.active
                          ? cs.primary.withValues(alpha: dark ? 0.12 : 0.1)
                          : null,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ).copyWith(
                      side: WidgetStateProperty.resolveWith((states) {
                        if (pattern.active) {
                          return BorderSide(color: cs.primary, width: 2);
                        }
                        if (states.contains(WidgetState.disabled)) {
                          return BorderSide(color: disabledBorder);
                        }
                        return BorderSide(color: idleBorder);
                      }),
                    ),
                onPressed: pattern.onPressed,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    pattern.preview,
                    const SizedBox(height: 4),
                    Text(
                      pattern.label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: t.caption.copyWith(
                        fontSize: 10,
                        height: 1.1,
                        color: pattern.onPressed == null
                            ? t.disabled
                            : pattern.active
                            ? t.primary
                            : t.secondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
