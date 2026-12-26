import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../../core/theme/app_theme.dart';
import 'control_bar/control_bar_parts.dart';
import 'hold_step_button.dart';

class ProjectorLensStep extends StatelessWidget {
  const ProjectorLensStep({
    super.key,
    required this.direction,
    required this.speed,
    required this.label,
    required this.enabled,
    required this.onStep,
    this.onHoldStart,
    this.onHoldStop,
    this.size = 38,
  });

  final String direction;
  final String speed;
  final String label;
  final bool enabled;
  final Future<bool> Function() onStep;
  final Future<bool> Function()? onHoldStart;
  final Future<void> Function()? onHoldStop;
  final double size;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final borderColor = enabled
        ? cs.outline.withValues(alpha: 0.6)
        : commandDisabledBorderColor(cs);
    return SizedBox.square(
      dimension: size,
      child: HoldStepButton(
        label: label,
        enabled: enabled,
        onStep: onStep,
        onHoldStart: onHoldStart,
        onHoldStop: onHoldStop,
        borderRadius: size / 2,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: borderColor),
          ),
          child: Center(
            child: SvgPicture.asset(
              'assets/icons/lens_shift/${direction}_$speed.svg',
              width: 20,
              height: 20,
              colorFilter: ColorFilter.mode(
                enabled ? t.primary : t.disabled,
                BlendMode.srcIn,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
