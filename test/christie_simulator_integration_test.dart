import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/core/services/christie_discovery_service.dart';
import 'package:projector_grid/core/services/projector_probe_result.dart';
import 'package:projector_grid/features/workspace/domain/alert_rule.dart';
import 'package:projector_grid/features/workspace/domain/command_source.dart';
import 'package:projector_grid/features/workspace/domain/projector_command.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_driver.dart';
import 'package:projector_grid/features/workspace/presentation/providers/alignment_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/app_settings_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/signal_watch_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';

import '../tool/christie_simulator.dart';
import 'helpers/fake_protocol_service.dart';
import 'helpers/test_config_dir.dart';

/// End-to-end integration tests running our Christie TCP 3002 driver and
/// Riverpod providers directly against upstream's official TruLife+ simulator
/// (`tool/christie_simulator.dart`).
void main() {
  useTempConfigDir();

  Future<(SimChristie, ChristieSimServer)> startSim({
    String model = 'M 4K25 RGB',
    int language = 0,
    String? login,
    String? password,
  }) async {
    final sim = SimChristie(1, '127.0.0.1', model: model, language: language);
    if (login != null && password != null) {
      sim
        ..login = login
        ..password = password
        ..setValue('RAL', 1);
    }
    final server = ChristieSimServer(sim, 0);
    await server.start();
    addTearDown(() async {
      await server.stop();
      sim.dispose();
    });
    return (sim, server);
  }

  ProjectorNode nodeFor(
    int port, {
    String id = 'sim-1',
    String login = '',
    String password = '',
  }) => ProjectorNode(
    id: id,
    name: 'Christie',
    brand: ProjectorBrand.christie,
    ipAddress: '127.0.0.1',
    port: port,
    login: login,
    password: password,
    x: 0,
    y: 0,
    connectionStatus: ConnectionStatus.connected,
    powerStatus: PowerStatus.on,
    shutterStatus: ShutterStatus.closed,
  );

  test('English TruLife+ simulator: zero-login probe, poll, controls, bounds, ?L list, ?E enabled, lens & alarms', () async {
    final (sim, server) = await startSim(model: 'Griffyn 4K35-RGB', language: 0);
    final driver = ChristieDriver();
    addTearDown(driver.dispose);

    final node = nodeFor(server.boundPort);
    expect(await driver.probe(node), ProbeResult.online);

    final telemetry = await driver.poll(node);
    expect(telemetry, isNotNull);
    expect(telemetry!.modelName, 'Griffyn 4K35-RGB');
    expect(telemetry.serialNumber, isNot('-'));
    expect(telemetry.runtime, '668:51 (h:m)');
    expect(telemetry.acVoltage, '227.00V');
    expect(telemetry.intakeTemp, '19 °C');
    expect(telemetry.input, 'One-Port HDMI0');
    expect(telemetry.signal, '3840x2160 60.00Hz');
    expect(telemetry.shutterStatus, ShutterStatus.closed);
    expect(telemetry.errors, 'NO ERRORS');

    // Discovery probe without credentials
    final discovered = await ChristieDiscoveryService().probe(
      '127.0.0.1',
      server.boundPort,
    );
    expect(discovered?['status'], 'online');
    expect(discovered?['name'], 'Griffyn 4K35-RGB');

    // ?L 4-field list parsing (skips --END--, respects enabled flag on None)
    final sin = await driver.readControl(node, 'SIN');
    final sinList = (sin['list'] as List).cast<Map<String, dynamic>>();
    expect(sinList.any((o) => o['text'] == '--END--'), isFalse);
    expect(sinList.firstWhere((o) => o['idx'] == 0)['enabled'], isFalse);
    expect(
      sinList.firstWhere((o) => o['idx'] == 1)['text'],
      'One-Port HDMI0',
    );
    expect(sinList.firstWhere((o) => o['idx'] == 1)['enabled'], isTrue);

    // ?M combined min/max parsing on TruLife+
    final zom = await driver.readControl(node, 'ZOM');
    expect(zom['min'], -1022);
    expect(zom['max'], 1040);

    // ?E enabled check: LAS+REDP disabled in LiteLOC, enabled in Manual RGB
    final redLocked = await driver.readControl(node, 'LAS+REDP');
    expect(redLocked['enabled'], isFalse);
    expect(await driver.setControl(node, 'LAS+MODE', 1), isTrue);
    final redReady = await driver.readControl(node, 'LAS+REDP');
    expect(redReady['enabled'], isTrue);
    expect(await driver.setControl(node, 'LAS+REDP', 500), isTrue);
    expect(sim.valueOf('LAS+REDP'), 500);

    // Shutter open & close
    expect(await driver.sendCommand(node, ProjectorCommand.shutterOpen), isTrue);
    expect(sim.valueOf('SHU'), 0);
    expect(await driver.sendCommand(node, ProjectorCommand.shutterClose), isTrue);
    expect(sim.valueOf('SHU'), 1);

    // Native relative step (LMV+HSTP) & continuous run (LMV+VRUN)
    final beforeH = sim.valueOf('LHO');
    expect(await driver.stepLens(node, 'LHO', -45), isTrue);
    expect(sim.valueOf('LHO'), beforeH - 45);

    final beforeV = sim.valueOf('LVO');
    expect(await driver.startContinuousLens(node, 'LVO', 1), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(await driver.stopContinuousLens(node, 'LVO'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(sim.valueOf('LVO'), greaterThan(beforeV));

    // Hardware-unsafe diffuser commands are blocked client-side and never sent.
    expect(await driver.setControl(node, 'LAS+EBLU', 0), isFalse);
    expect(await driver.sendLegacyCommand(node, '(LAS+ERED 1)'), isFalse);

    // Trigger warning via simulator (also emits async EME ERR00000 broadcast)
    expect(sim.setStatus('TEMP', 2, 1, value: '45'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final alarmTelemetry = await driver.poll(node);
    expect(alarmTelemetry, isNotNull);
    expect(alarmTelemetry!.intakeTemp, '45 °C');
    expect(alarmTelemetry.errors, contains('WARNING: Temperature · Air Intake Temperature'));
  });

  test('Russian TruLife+ simulator: language-independent telemetry and NO SIGNAL detection', () async {
    final (sim, server) = await startSim(model: 'M 4K25 RGB', language: 8);
    final driver = ChristieDriver();
    addTearDown(driver.dispose);

    final node = nodeFor(server.boundPort);
    final t1 = await driver.poll(node);
    expect(t1, isNotNull);
    expect(t1!.modelName, 'Christie M 4K25 RGB');
    expect(t1.runtime, '1583:28 (ч:м)');
    expect(t1.acVoltage, '229.00V');
    expect(t1.intakeTemp, '12 °C');
    expect(t1.signal, '3840x2160 60.00Hz');
    expect(t1.errors, 'NO ERRORS');

    // Russian "(нет сигнала)" is detected as NO SIGNAL.
    sim.signal = false;
    final t2 = await driver.poll(node);
    expect(t2?.signal, 'NO SIGNAL');
  });

  test('TruLife+ RAL 1 login enforcement: unauthorized without/wrong login, online & writable with valid login', () async {
    final (sim, server) = await startSim(
      model: 'M 4K25 RGB',
      login: 'user',
      password: 'secret',
    );
    final driver = ChristieDriver();
    addTearDown(driver.dispose);

    expect(
      await driver.probe(nodeFor(server.boundPort, id: 'no-auth')),
      ProbeResult.unauthorized,
    );
    expect(
      await driver.probe(
        nodeFor(server.boundPort, id: 'bad-auth', login: 'user', password: 'wrong'),
      ),
      ProbeResult.unauthorized,
    );

    final authed = nodeFor(
      server.boundPort,
      id: 'good-auth',
      login: 'user',
      password: 'secret',
    );
    expect(await driver.probe(authed), ProbeResult.online);
    expect(await driver.sendCommand(authed, ProjectorCommand.shutterOpen), isTrue);
    expect(sim.valueOf('SHU'), 0);
  });

  test('WorkspaceNotifier shutter toggle (P), SignalWatch & Alignment work against TruLife+ simulator with zero NTCONTROL traffic', () async {
    final (sim, server) = await startSim(model: 'M 4K25 RGB');
    sim.setValue('SHU', 0);

    final fake = FakeProtocolService();
    final container = ProviderContainer(
      overrides: [protocolServiceProvider.overrideWithValue(fake)],
    );
    addTearDown(container.dispose);

    container.read(appSettingsProvider.notifier).setAlertSettings(
      const AlertSettings(enabled: {AlertRule.signalLost}),
    );
    final wsSub = container.listen(workspaceProvider, (_, _) {});
    final swSub = container.listen(signalWatchProvider, (_, _) {});
    final alSub = container.listen(alignmentProvider, (_, _) {});
    addTearDown(wsSub.close);
    addTearDown(swSub.close);
    addTearDown(alSub.close);

    container.read(workspaceProvider.notifier).setNodes([
      nodeFor(server.boundPort).copyWith(shutterStatus: ShutterStatus.open),
    ]);

    // P shortcut (`OSH` toggle) closes open shutter, then opens it again.
    final ws = container.read(workspaceProvider.notifier);
    final r1 = await ws.sendCommandToNodes(
      ['sim-1'],
      'OSH',
      source: CommandSource.shortcut,
    );
    expect(r1.ok, 1);
    expect(sim.valueOf('SHU'), 1);

    final r2 = await ws.sendCommandToNodes(
      ['sim-1'],
      'OSH',
      source: CommandSource.shortcut,
    );
    expect(r2.ok, 1);
    expect(sim.valueOf('SHU'), 0);

    // Alignment enter & exit
    await container.read(alignmentProvider.notifier).enter();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(container.read(alignmentProvider).active, isTrue);
    expect(sim.valueOf('ITP'), 1);
    await container.read(alignmentProvider.notifier).exit();
    expect(container.read(alignmentProvider).active, isFalse);
    expect(sim.valueOf('ITP'), 0);
    expect(sim.valueOf('SHU'), 0);

    // Zero NTCONTROL traffic sent to Christie simulator
    expect(fake.sentCommands, isEmpty);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentQuick, isEmpty);
  });
}
