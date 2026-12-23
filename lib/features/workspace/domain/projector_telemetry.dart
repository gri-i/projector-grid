import 'projector_node.dart';

class ProjectorTelemetry {
  const ProjectorTelemetry({
    this.modelName,
    this.serialNumber = '-',
    this.powerStatus = PowerStatus.standby,
    this.shutterStatus = ShutterStatus.closed,
    this.shutterKnown = true,
    this.connectionStatus = ConnectionStatus.connected,
    this.input = '-',
    this.signal = 'NO SIGNAL',
    this.runtime = '-',
    this.intakeTemp = '-',
    this.exhaustTemp = '-',
    this.acVoltage = '-',
    this.errors = '-',
    this.activeLamps = -1,
    this.lensThrowRatio,
  });

  final String? modelName;
  final String serialNumber;
  final PowerStatus powerStatus;
  final ShutterStatus shutterStatus;
  final bool shutterKnown;
  final ConnectionStatus connectionStatus;
  final String input;
  final String signal;
  final String runtime;
  final String intakeTemp;
  final String exhaustTemp;
  final String acVoltage;
  final String errors;
  final int activeLamps;
  final String? lensThrowRatio;
}
