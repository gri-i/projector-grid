/// Panasonic laser models explicitly verified against manufacturer specs.
bool isPanasonicLaserModel(String model) {
  final normalized = model.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
  return RegExp(
    r'^(?:PT)?(?:HTQ20J?|RZ21K[LUJE]{0,2}|RZ31K[A-Z]{0,3})$',
  ).hasMatch(normalized);
}

bool isPanasonicRz21k(String model) {
  final normalized = model.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
  return RegExp(r'^(?:PT)?RZ21K[LUJE]{0,2}$').hasMatch(normalized);
}
