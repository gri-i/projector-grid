import '../../../../core/services/panasonic_protocol_service.dart';
import '../../../../core/services/panasonic_inputs.dart';
import '../../domain/projector_command.dart';
import '../../domain/projector_node.dart';
import '../../domain/projector_telemetry.dart';
import 'projector_driver.dart';

class PanasonicDriver implements ProjectorDriver, FourLampCapableDriver {
  PanasonicDriver({PanasonicProtocolService? service})
    : _service = service ?? PanasonicProtocolService();

  final PanasonicProtocolService _service;

  // Native control dialogs use the same request lifetime as the driver.
  PanasonicProtocolService get controls => _service;

  void dispose() => _service.dispose();

  @override
  ProjectorBrand get brand => ProjectorBrand.panasonic;

  @override
  Future<ProbeResult> probe(ProjectorNode node) {
    return _service.probeProjectorStatus(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
    );
  }

  @override
  Future<ProjectorTelemetry?> poll(ProjectorNode node) async {
    final (probe, telemetry) = await _service.pollProjectorTelemetry(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
    );
    if (telemetry == null) {
      if (probe == ProbeResult.unauthorized) {
        return const ProjectorTelemetry(
          connectionStatus: ConnectionStatus.unauthorized,
        );
      }
      return null;
    }
    return _normalizeTelemetry(
      telemetry,
      node.shutterStatus,
      connectionStatus: probe == ProbeResult.unprotected
          ? ConnectionStatus.unprotected
          : ConnectionStatus.connected,
    );
  }

  Future<({PowerStatus? power, String errors, String input, String signal})>
  pollHealth(ProjectorNode node) async {
    final (power, errors) = await (
      queryLegacyCommand(node, 'QPW'),
      _service.queryPjlinkErrors(node.ipAddress, node.password),
    ).wait;
    final status = _parsePower(power);
    if (_service.disposed || status != PowerStatus.on) {
      return (
        power: status,
        errors: errors,
        input: '-',
        signal: 'SIGNAL UNKNOWN',
      );
    }
    final input = await queryLegacyCommand(node, 'QIN');
    if (_service.disposed) {
      return (power: null, errors: '-', input: '-', signal: '-');
    }
    final signal = await _service.querySignal(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
    );
    return (
      power: status,
      errors: errors,
      input: _normalizeInput(input),
      signal: _normalizeSignal(signal),
    );
  }

  PowerStatus? _parsePower(Object? value) {
    final s = (value as String?)?.trim() ?? '';
    return switch (s) {
      '000' || 'POWI1=+00001' || '+00001' => PowerStatus.standby,
      '001' || 'POWI1=+00003' || '+00003' => PowerStatus.on,
      'POWI1=+00002' || '+00002' => PowerStatus.turningOn,
      'POWI1=+00004' || '+00004' => PowerStatus.cooling,
      _ => null,
    };
  }

  Future<PanasonicInputs?> readInputs(ProjectorNode node) =>
      _service.queryInputs(node.ipAddress, node.password);

  Future<({bool accepted, String? current})> selectInput(
    ProjectorNode node,
    int protocolClass,
    String id,
  ) async {
    final accepted = await _service.selectInput(
      node.ipAddress,
      node.password,
      protocolClass,
      id,
    );
    if (_service.disposed || !accepted) return (accepted: false, current: null);
    final current = await _service.readInput(
      node.ipAddress,
      node.password,
      protocolClass,
    );
    return (accepted: true, current: current);
  }

  @override
  Future<bool> sendCommand(ProjectorNode node, ProjectorCommand command) {
    return sendLegacyCommand(node, panasonicCommandFor(command));
  }

  @override
  Future<bool> sendLegacyCommand(ProjectorNode node, String command) {
    return _service.sendCommand(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
      command,
    );
  }

  @override
  Future<String?> queryLegacyCommand(ProjectorNode node, String command) {
    return _service.sendRawCommand(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
      command,
    );
  }

  @override
  Future<void> igniteAllLamps(
    ProjectorNode node, {
    required String servicePassword,
    void Function(String message)? onProgress,
  }) {
    return _service.igniteAllLamps(
      node.ipAddress,
      node.port,
      node.login,
      node.password,
      servicePassword: servicePassword,
      onProgress: onProgress,
    );
  }

  String _normalizeInput(String? input) => switch (input) {
    'HD1' => 'HDMI 1',
    'HD2' => 'HDMI 2',
    'SD1' => 'SDI 1',
    'SD2' => 'SDI 2',
    'DL1' => 'DIGITAL LINK',
    'DVI' => 'DVI-D',
    'DP1' => 'DISPLAY PORT',
    null => '-',
    _ when PanasonicProtocolService.isFailureResponse(input) => '-',
    _ => input,
  };

  String _normalizeSignal(String? raw) {
    final signal = (raw ?? '')
        .trim()
        .replaceFirst(RegExp(r'^NSGS1='), '')
        .trim();
    final status = signal.toUpperCase();
    if (status == 'ER401' || status == 'NO SIGNAL') return 'NO SIGNAL';
    if (status == 'TIMEOUT' ||
        PanasonicProtocolService.isFailureResponse(signal)) {
      return 'SIGNAL UNKNOWN';
    }
    return signal;
  }

  ProjectorTelemetry _normalizeTelemetry(
    Map<String, dynamic> telemetry,
    ShutterStatus previousShutter, {
    ConnectionStatus connectionStatus = ConnectionStatus.connected,
  }) {
    String? value(String key, [String? prefix]) {
      var raw = (telemetry[key] as String? ?? '').trim();
      if (prefix != null && raw.startsWith(prefix)) {
        raw = raw.substring(prefix.length).trim();
      }
      return PanasonicProtocolService.isFailureResponse(raw) ? null : raw;
    }

    final runtimeRaw = value('runtime', 'RTMS1=');
    final runtime = runtimeRaw == null ? '-' : '${runtimeRaw}H';

    String temperature(Object? raw) {
      if (raw is! String) return '-';
      final match = RegExp(r'^([+-]?\d+)/[+-]?\d+$').firstMatch(raw.trim());
      final degrees = int.tryParse(match?.group(1) ?? '');
      return degrees == null ? '-' : '$degrees°C';
    }

    final intake = temperature(telemetry['intakeTemp']);
    final exhaust = temperature(telemetry['exhaustTemp']);

    final voltageRaw = value('acVoltage', 'VMOI2=') ?? '';
    var voltage = '-';
    if (voltageRaw.length > 3) {
      voltage = '${voltageRaw.substring(3)}V';
    } else if (voltageRaw.length == 3) {
      voltage = '${voltageRaw}V';
    }

    final errorsRaw = ((telemetry['errors'] as String?) ?? '')
        .replaceAll('ERRS2=', '')
        .trim();
    final errors = errorsRaw.isEmpty ? 'N/A' : errorsRaw;

    final shutter = switch (telemetry['shutter']) {
      '0' => ShutterStatus.open,
      '1' => ShutterStatus.closed,
      _ => null,
    };
    return ProjectorTelemetry(
      modelName: telemetry['modelName'] as String?,
      serialNumber: value('serialNumber') ?? '-',
      powerStatus: _parsePower(telemetry['power']) ?? PowerStatus.unknown,
      shutterStatus: shutter ?? previousShutter,
      shutterKnown: shutter != null,
      connectionStatus: connectionStatus,
      input: _normalizeInput(telemetry['input'] as String?),
      signal: _normalizeSignal(telemetry['signal'] as String?),
      runtime: runtime,
      intakeTemp: intake,
      exhaustTemp: exhaust,
      acVoltage: voltage,
      errors: errors,
      activeLamps: (telemetry['activeLamps'] as int?) ?? -1,
    );
  }
}
