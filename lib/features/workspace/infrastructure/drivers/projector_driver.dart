import '../../../../core/services/projector_probe_result.dart';
import '../../domain/projector_command.dart';
import '../../domain/projector_node.dart';
import '../../domain/projector_telemetry.dart';

abstract class ProjectorDriver {
  ProjectorBrand get brand;

  Future<ProbeResult> probe(ProjectorNode node);

  Future<ProjectorTelemetry?> poll(ProjectorNode node);

  Future<bool> sendCommand(ProjectorNode node, ProjectorCommand command);

  Future<bool> sendLegacyCommand(ProjectorNode node, String command);

  Future<String?> queryLegacyCommand(ProjectorNode node, String command);
}

abstract class FourLampCapableDriver {
  Future<void> igniteAllLamps(
    ProjectorNode node, {
    required String servicePassword,
    void Function(String message)? onProgress,
  });
}
