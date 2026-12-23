import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'hold_step_button.dart';

class ProjectorLensStep extends StatelessWidget {
  const ProjectorLensStep({
    super.key,
    required this.direction,
    required this.speed,
    required this.label,
    required this.enabled,
    required this.onStep,
  });

  final String direction;
  final String speed;
  final String label;
  final bool enabled;
  final Future<bool> Function() onStep;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 40,
    height: 36,
    child: HoldStepButton(
      label: label,
      enabled: enabled,
      onStep: onStep,
      child: SvgPicture.asset(
        'assets/icons/lens_shift/${direction}_$speed.svg',
        width: 24,
        height: 24,
        colorFilter: ColorFilter.mode(
          Theme.of(context).colorScheme.onSurface,
          BlendMode.srcIn,
        ),
      ),
    ),
  );
}
