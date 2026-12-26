import 'dart:async';
import 'dart:io';

import '../../features/workspace/domain/projector_node.dart';
import '../../features/workspace/infrastructure/drivers/christie_driver.dart';
import 'projector_probe_result.dart';

class ChristieDiscoveryService {
  Stream<Map<String, dynamic>> scanNetwork(
    String subnet,
    int port, {
    String login = '',
    String password = '',
  }) {
    const parallelism = 32;
    var nextAddress = 1;
    var cancelled = false;
    late final StreamController<Map<String, dynamic>> results;

    Future<void> worker() async {
      while (!cancelled && nextAddress <= 254) {
        final ip = '$subnet.${nextAddress++}';
        final result = await probe(ip, port, login: login, password: password);
        if (!cancelled && result != null) results.add(result);
      }
    }

    Future<void> scan() async {
      try {
        await Future.wait(List.generate(parallelism, (_) => worker()));
      } catch (error, stack) {
        if (!cancelled) results.addError(error, stack);
      } finally {
        await results.close();
      }
    }

    results = StreamController(
      onListen: () => unawaited(scan()),
      onCancel: () {
        cancelled = true;
      },
    );
    return results.stream;
  }

  Future<Map<String, dynamic>?> probe(
    String ip,
    int port, {
    String login = '',
    String password = '',
  }) async {
    Socket? socket;
    final driver = ChristieDriver(discoveryOnly: true);
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 800),
      );
      socket.destroy();
      final node = ProjectorNode(
        id: ip,
        name: 'Christie',
        ipAddress: ip,
        port: port,
        login: login,
        password: password,
        brand: ProjectorBrand.christie,
        x: 0,
        y: 0,
      );
      final status = await driver
          .probe(node)
          .timeout(const Duration(seconds: 4));
      if (status != ProbeResult.online && status != ProbeResult.unauthorized) {
        return null;
      }
      final telemetry = status == ProbeResult.online
          ? await driver.poll(node).timeout(const Duration(seconds: 4))
          : null;
      return {
        'ip': ip,
        'port': port,
        'brand': 'christie',
        'name': telemetry?.modelName ?? 'Christie',
        'status': status == ProbeResult.unauthorized ? 'auth_error' : 'online',
      };
    } catch (_) {
      return null;
    } finally {
      socket?.destroy();
      driver.dispose();
    }
  }
}
