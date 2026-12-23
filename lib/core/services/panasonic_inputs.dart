class PanasonicInput {
  const PanasonicInput(this.id, this.name, {required this.named});

  final String id;
  final String name;
  final bool named;

  // Match named physical inputs even when models use different PJLink IDs.
  String get groupKey =>
      name.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
}

class PanasonicInputs {
  const PanasonicInputs({
    required this.protocolClass,
    required this.inputs,
    required this.current,
  });

  final int protocolClass;
  final List<PanasonicInput> inputs;
  final String? current;
}
