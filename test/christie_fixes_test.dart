import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:projector_grid/core/services/christie_discovery_service.dart';
import 'package:projector_grid/core/services/christie_serial_protocol.dart';
import 'package:projector_grid/core/services/projector_probe_result.dart';
import 'package:projector_grid/core/theme/app_theme.dart';
import 'package:projector_grid/features/workspace/domain/alert_rule.dart';
import 'package:projector_grid/features/workspace/domain/christie_network.dart';
import 'package:projector_grid/features/workspace/domain/command_source.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/domain/signal_watch.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_driver.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_telemetry.dart';
import 'package:projector_grid/features/workspace/presentation/providers/alignment_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/app_settings_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/panel_reader_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/selection_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/signal_watch_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/hold_step_button.dart';

import 'helpers/fake_protocol_service.dart';
import 'helpers/test_config_dir.dart';

/// Mock Christie ASCII Serial Protocol (TCP port 3002) server for integration tests.
class _MockChristieTcpServer {
  late final ServerSocket server;
  final List<Socket> _clients = [];
  final List<String> received = [];

  int pwr = 1;
  int shu = 0;
  int osd = 0;
  int itp = 0;
  int sin = 1;
  int lho = 100;
  int lvo = 0;
  int fcs = 0;
  int zom = 0;
  int lasMode = 1;
  bool signalPresent = true;

  bool requireAuth = false;
  String expectedUser = 'operator';
  String expectedPass = 'secret';

  bool supportRelativeStep = true;
  bool supportContinuousRun = true;

  String ip = '192.168.0.50';
  String netmask = '255.255.255.0';
  String gateway = '192.168.0.1';

  int get port => server.port;

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handleClient);
  }

  void _handleClient(Socket socket) {
    _clients.add(socket);
    var buffer = '';
    var authed = !requireAuth;
    socket.listen(
      (chunk) {
        buffer += utf8.decode(chunk, allowMalformed: true);
        while (true) {
          final start = buffer.indexOf('(');
          if (start == -1) {
            buffer = '';
            break;
          }
          final end = buffer.indexOf(')', start);
          if (end == -1) break;
          final raw = buffer.substring(start, end + 1);
          buffer = buffer.substring(end + 1);
          received.add(raw);
          authed = _processFrame(socket, raw, authed);
        }
      },
      onError: (_) {},
      onDone: () => _clients.remove(socket),
    );
  }

  bool _processFrame(Socket socket, String raw, bool authed) {
    final inner = raw.substring(1, raw.length - 1).trim();
    final tokens = ChristieSerialProtocol.tokenize(inner);
    if (tokens.isEmpty) return authed;
    final head = tokens.first.toUpperCase();

    if (head == 'UID') {
      final user = tokens.length > 1 ? tokens[1] : '';
      final pass = tokens.length > 2 ? tokens[2] : '';
      if (!requireAuth || (user == expectedUser && pass == expectedPass)) {
        return true;
      }
      socket.write('(ERR011 "Access Denied")');
      return false;
    }

    if (!authed) {
      socket.write('(ERR011 "Access Denied")');
      return false;
    }

    // Queries
    if (head.endsWith('?')) {
      final code = head.substring(0, head.length - 1);
      switch (code) {
        case 'PWR':
          socket.write('(PWR!${pwr.toString().padLeft(3, '0')})');
        case 'SHU':
          socket.write('(SHU!${shu.toString().padLeft(3, '0')})');
        case 'OSD':
          socket.write('(OSD!${osd.toString().padLeft(3, '0')})');
        case 'ITP':
          socket.write('(ITP!${itp.toString().padLeft(3, '0')})');
        case 'SIN':
          socket.write('(SIN!${sin.toString().padLeft(3, '0')})');
        case 'LHO':
          socket.write('(LHO!$lho)');
        case 'LVO':
          socket.write('(LVO!$lvo)');
        case 'FCS':
          socket.write('(FCS!$fcs)');
        case 'ZOM':
          socket.write('(ZOM!$zom)');
        case 'LAS+MODE':
          socket.write('(LAS+MODE!${lasMode.toString().padLeft(3, '0')})');
        case 'NET+ETH0':
          socket.write('(NET+ETH0!"$ip")');
        case 'NET+SUB0':
          socket.write('(NET+SUB0!"$netmask")');
        case 'NET+GATE':
          socket.write('(NET+GATE!"$gateway")');
        case 'SST+CONF':
          socket.write(
            '(SST+CONF!000 000 "Griffyn 4K35-RGB" "Projektor-Modell")'
            '(SST+CONF!001 000 "CH-9988" "Seriennummer")',
          );
        case 'SST+SYST':
          socket.write(
            '(SST+SYST!000 000 "668:51 (Std:Min)" "Betriebsstunden")'
            '(SST+SYST!027 000 "227.00V" "Eingangsspannung")'
            '(SST+SYST!029 000 "1.45 - 2.0:1" "Objektiv-ID")',
          );
        case 'SST+TEMP':
          socket.write(
            '(SST+TEMP!002 000 "21 °C" "Lufteinlasstemperatur")'
            '(SST+TEMP!003 000 "34 °C" "Ablufttemperatur")',
          );
        case 'SST+SIGN':
          if (signalPresent) {
            socket.write(
              '(SST+SIGN!000 000 "1920x1080" "Auflösung")'
              '(SST+SIGN!003 000 "60.0Hz" "Vertikalfrequenz")',
            );
          } else {
            socket.write('(SST+SIGN!000 000 "No Signal" "Auflösung")');
          }
        case 'SST+ALRM':
          socket.write('(SST+ALRM!000 000 "OK" "System")');
        default:
          socket.write('(ERR001 "Unsupported")');
      }
      return authed;
    }

    if (head.endsWith('?L')) {
      final code = head.substring(0, head.length - 2);
      switch (code) {
        case 'SIN':
          socket.write(
            '(SIN!L001 "One-Port HDMI0")'
            '(SIN!L002 "One-Port HDMI1")'
            '(SIN!L006 "One-Port DP0")'
            '(SIN!L008 "One-Port SDI0")',
          );
        case 'ITP':
          socket.write(
            '(ITP!L000 "Off")'
            '(ITP!L001 "Grid")'
            '(ITP!L003 "White")'
            '(ITP!L005 "Black")'
            '(ITP!L009 "Color Bars")'
            '(ITP!L015 "Square Grid")'
            '(ITP!L021 "Boresight")',
          );
        case 'LAS+MODE':
          socket.write('(LAS+MODE!L001 "Manual RGB")(LAS+MODE!L003 "LiteLOC")');
      }
      return authed;
    }

    if (head.endsWith('?M')) {
      final code = head.substring(0, head.length - 2);
      final min = (code == 'LHO' || code == 'LVO') ? -2050 : -1050;
      socket.write('($code!$min)');
      return authed;
    }

    if (head.endsWith('?X')) {
      final code = head.substring(0, head.length - 2);
      final max = (code == 'LHO' || code == 'LVO') ? 2050 : 1050;
      socket.write('($code!$max)');
      return authed;
    }

    // Set / action commands (silent on success, `(ERR...)` on rejection)
    final arg = tokens.length > 1 ? tokens[1] : null;
    switch (head) {
      case 'PWR':
        pwr = int.tryParse(arg ?? '') ?? pwr;
      case 'SHU':
        shu = int.tryParse(arg ?? '') ?? shu;
      case 'OSD':
        osd = int.tryParse(arg ?? '') ?? osd;
      case 'ITP':
        itp = int.tryParse(arg ?? '') ?? itp;
      case 'SIN':
        sin = int.tryParse(arg ?? '') ?? sin;
      case 'LAS+MODE':
        lasMode = int.tryParse(arg ?? '') ?? lasMode;
      case 'LHO':
        if (arg != 'K0' && arg != 'K2' && arg != 'K3') {
          lho = int.tryParse(arg ?? '') ?? lho;
        }
      case 'LVO':
        if (arg != 'K0' && arg != 'K2' && arg != 'K3') {
          lvo = int.tryParse(arg ?? '') ?? lvo;
        }
      case 'FCS':
        if (arg != 'K0' && arg != 'K2' && arg != 'K3') {
          fcs = int.tryParse(arg ?? '') ?? fcs;
        }
      case 'ZOM':
        if (arg != 'K0' && arg != 'K2' && arg != 'K3') {
          zom = int.tryParse(arg ?? '') ?? zom;
        }
      case 'LMV+HSTP':
        if (!supportRelativeStep) {
          socket.write('(ERR001 "Unsupported")');
        } else {
          lho += int.tryParse(arg ?? '') ?? 0;
        }
      case 'LMV+VSTP':
        if (!supportRelativeStep) {
          socket.write('(ERR001 "Unsupported")');
        } else {
          lvo += int.tryParse(arg ?? '') ?? 0;
        }
      case 'LMV+FSTP':
        if (!supportRelativeStep) {
          socket.write('(ERR001 "Unsupported")');
        } else {
          fcs += int.tryParse(arg ?? '') ?? 0;
        }
      case 'LMV+ZSTP':
        if (!supportRelativeStep) {
          socket.write('(ERR001 "Unsupported")');
        } else {
          zom += int.tryParse(arg ?? '') ?? 0;
        }
      case 'LMV+HRUN':
      case 'LMV+VRUN':
      case 'LMV+FRUN':
      case 'LMV+ZRUN':
        if (!supportContinuousRun) {
          socket.write('(ERR001 "Unsupported")');
        }
      case 'LCB+HOME':
        lho = 0;
        lvo = 0;
      case 'NET+DHCP':
        break;
      case 'NET+SUB0':
        if (arg != null) netmask = arg;
      case 'NET+GATE':
        if (arg != null) gateway = arg;
      case 'NET+ETH0':
        if (arg != null) ip = arg;
      case 'DEF':
        break;
      default:
        socket.write('(ERR001 "Unknown")');
    }
    return authed;
  }

  Future<void> close() async {
    for (final c in List<Socket>.of(_clients)) {
      c.destroy();
    }
    _clients.clear();
    await server.close();
  }
}

ProjectorNode _christieNode(
  int port, {
  String id = 'c1',
  String login = '',
  String password = '',
}) => ProjectorNode(
  id: id,
  name: 'Griffyn',
  brand: ProjectorBrand.christie,
  ipAddress: '127.0.0.1',
  port: port,
  login: login,
  password: password,
  x: 0,
  y: 0,
  connectionStatus: ConnectionStatus.connected,
  powerStatus: PowerStatus.on,
  shutterStatus: ShutterStatus.open,
  input: 'One-Port HDMI0',
  signal: '1920x1080 60.0Hz',
);

void main() {
  useTempConfigDir();

  test('Christie telemetry reads runtime, intake temp and AC voltage by index in any language', () {
    final state = ChristieTelemetryState();
    state.apply({
      'method': 'status:notifyItems',
      'params': [
        {'group': 'CONF', 'idx': 0, 'desc': 'Projektor-Modell', 'value': 'Griffyn 4K35-RGB'},
        {'group': 'SYST', 'idx': 0, 'desc': 'Betriebsstunden Projektor', 'value': '668:51 (Std:Min)'},
        {'group': 'SYST', 'idx': 27, 'desc': 'Eingangsspannung Netzteil 1', 'value': ' 227.00V '},
        {'group': 'SYST', 'idx': 29, 'desc': 'Objektiv-ID', 'value': '1.45 - 2.0:1'},
        {'group': 'TEMP', 'idx': 2, 'desc': 'Lufteinlasstemperatur (Temp. 2)', 'value': '21 °C'},
      ],
    });
    final snap = state.snapshot();
    expect(snap.modelName, 'Griffyn 4K35-RGB');
    expect(snap.runtime, '668:51 (Std:Min)');
    expect(snap.acVoltage, '227.00V');
    expect(snap.intakeTemp, '21 °C');
    expect(snap.lensThrowRatio, '1.45–2.0:1');
  });

  test('signalReadingOf treats SIGNAL UNKNOWN as unknown and PARTIAL SIGNAL as absent', () {
    expect(signalReadingOf('SIGNAL UNKNOWN'), SignalReading.unknown);
    expect(signalReadingOf('PARTIAL SIGNAL (1/2)'), SignalReading.absent);
    expect(signalReadingOf('NO SIGNAL'), SignalReading.absent);
    expect(signalReadingOf('1920x1080 60Hz'), SignalReading.present);
    expect(isUnusableSignalValue('SIGNAL UNKNOWN'), isTrue);
  });

  test('ChristieDriver connects over TCP 3002 without credentials and reads language-independent telemetry', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final driver = ChristieDriver();
    addTearDown(driver.dispose);

    final node = _christieNode(mock.port);
    expect(await driver.probe(node), ProbeResult.online);
    final t = await driver.poll(node);
    expect(t, isNotNull);
    expect(t!.modelName, 'Griffyn 4K35-RGB');
    expect(t.serialNumber, 'CH-9988');
    expect(t.runtime, '668:51 (Std:Min)');
    expect(t.acVoltage, '227.00V');
    expect(t.intakeTemp, '21 °C');
    expect(t.exhaustTemp, '34 °C');
    expect(t.lensThrowRatio, '1.45–2.0:1');
    expect(t.input, 'One-Port HDMI0');
    expect(t.signal, '1920x1080 60.0Hz');
    expect(t.errors, 'NO ERRORS');

    // No login frame sent when login and password are empty.
    expect(mock.received.where((f) => f.startsWith('(UID')), isEmpty);
  });

  test('ChristieDriver supports optional TCP 3002 (UID) authentication and detects auth failures', () async {
    final mock = _MockChristieTcpServer()..requireAuth = true;
    await mock.start();
    addTearDown(mock.close);

    final driver = ChristieDriver();
    addTearDown(driver.dispose);

    expect(
      await driver.probe(_christieNode(mock.port, id: 'c-none')),
      ProbeResult.unauthorized,
    );
    expect(
      await driver.probe(
        _christieNode(mock.port, id: 'c-bad', login: 'operator', password: 'wrong'),
      ),
      ProbeResult.unauthorized,
    );
    expect(
      await driver.probe(
        _christieNode(mock.port, id: 'c-ok', login: 'operator', password: 'secret'),
      ),
      ProbeResult.online,
    );
    expect(mock.received, contains('(UID "operator" "secret")'));
  });

  test('ChristieDiscoveryService probes TCP 3002 without credentials', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final found = await ChristieDiscoveryService().probe('127.0.0.1', mock.port);
    expect(found, isNotNull);
    expect(found!['brand'], 'christie');
    expect(found['status'], 'online');
    expect(found['name'], 'Griffyn 4K35-RGB');
    expect(found['port'], mock.port);
  });

  test('ChristieDriver uses native relative lens step (LMV+*STP), continuous run (LMV+*RUN), and fallbacks', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final driver = ChristieDriver();
    addTearDown(driver.dispose);
    final node = _christieNode(mock.port);

    // Native relative step
    expect(await driver.stepLens(node, 'LHO', 10), isTrue);
    expect(mock.lho, 110);
    expect(mock.received, contains('(LMV+HSTP +10)'));

    // Absolute fallback when firmware rejects LMV+*STP
    mock.supportRelativeStep = false;
    expect(await driver.stepLens(node, 'LHO', -25), isTrue);
    expect(mock.lho, 85);
    expect(mock.received, contains('(LHO 85)'));

    // Native continuous hold start + stop
    expect(await driver.startContinuousLens(node, 'LVO', 1), isTrue);
    expect(mock.received, contains('(LMV+VRUN 1)'));
    expect(await driver.stopContinuousLens(node, 'LVO'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(mock.received, contains('(LMV+VRUN 0)'));

    // Keypad fallback when firmware rejects LMV+*RUN
    mock.supportContinuousRun = false;
    expect(await driver.startContinuousLens(node, 'FCS', -1), isTrue);
    expect(mock.received, contains('(FCS K2)'));
    expect(await driver.stopContinuousLens(node, 'FCS'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(mock.received, contains('(FCS K0)'));
  });

  test('ChristieDriver applies network settings and factory reset over TCP 3002', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final driver = ChristieDriver();
    addTearDown(driver.dispose);
    final node = _christieNode(mock.port);

    final netResult = await driver.changeNetwork(
      node,
      const ChristieNetworkSettings('10.0.0.42', '255.255.255.0', '10.0.0.1'),
    );
    expect(netResult, ChristieSettingsResult.accepted);
    expect(mock.ip, '10.0.0.42');
    expect(mock.netmask, '255.255.255.0');
    expect(mock.gateway, '10.0.0.1');
    expect(mock.received, contains('(NET+DHCP 0)'));

    final resetResult = await driver.factoryReset(node);
    expect(resetResult, ChristieSettingsResult.accepted);
    expect(mock.received, contains('(DEF 111)'));
  });

  test('SignalWatch actively polls Christie over TCP 3002 (SST+SIGN?) with zero NTCONTROL traffic', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final fake = FakeProtocolService();
    final container = ProviderContainer(
      overrides: [protocolServiceProvider.overrideWithValue(fake)],
    );
    addTearDown(container.dispose);

    container.read(appSettingsProvider.notifier).setAlertSettings(
      const AlertSettings(enabled: {AlertRule.signalLost}),
    );
    final watchSub = container.listen(signalWatchProvider, (_, _) {});
    final panelSub = container.listen(panelReaderProvider, (_, _) {});
    addTearDown(watchSub.close);
    addTearDown(panelSub.close);

    container.read(workspaceProvider.notifier).setNodes([
      _christieNode(mock.port),
    ]);
    container.read(selectionProvider.notifier).selectOnly('c1');

    // First 2s poll tick arms the signal watcher from live (SST+SIGN?).
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(mock.received, contains('(SST+SIGN?)'));
    expect(fake.sentQuick, isEmpty);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);

    // Drop signal on projector; next poll cycle (2s) detects NO SIGNAL and
    // confirms power over TCP 3002 (PWR?).
    mock.signalPresent = false;
    await Future<void>.delayed(const Duration(milliseconds: 2300));

    expect(container.read(signalWatchProvider)['c1']?.open, isTrue);
    expect(fake.sentQuick, isEmpty);
    expect(fake.sentRaw, isEmpty);

    // Signal returns; next poll recovers the dropout.
    mock.signalPresent = true;
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(container.read(signalWatchProvider)['c1']?.open, isFalse);
    expect(fake.sentQuick, isEmpty);
  });

  test('AlignmentMode controls Christie over TCP 3002 with zero NTCONTROL traffic', () async {
    final mock = _MockChristieTcpServer()
      ..shu = 0
      ..itp = 0;
    await mock.start();
    addTearDown(mock.close);

    final fake = FakeProtocolService();
    final container = ProviderContainer(
      overrides: [protocolServiceProvider.overrideWithValue(fake)],
    );
    addTearDown(container.dispose);

    final wsSub = container.listen(workspaceProvider, (_, _) {});
    final alignSub = container.listen(alignmentProvider, (_, _) {});
    addTearDown(wsSub.close);
    addTearDown(alignSub.close);

    container.read(workspaceProvider.notifier).setNodes([
      _christieNode(mock.port),
    ]);

    await container.read(alignmentProvider.notifier).enter();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(container.read(alignmentProvider).active, isTrue);
    expect(mock.itp, 1);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);

    await container.read(alignmentProvider.notifier).exit();
    expect(container.read(alignmentProvider).active, isFalse);
    expect(mock.itp, 0);
    expect(mock.shu, 0);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);
  });

  test('WorkspaceNotifier.sendCommandToNodes dispatches OSD, patterns, inputs, relative lens, direct and raw TCP 3002 commands', () async {
    final mock = _MockChristieTcpServer();
    await mock.start();
    addTearDown(mock.close);

    final fake = FakeProtocolService();
    final container = ProviderContainer(
      overrides: [protocolServiceProvider.overrideWithValue(fake)],
    );
    addTearDown(container.dispose);

    final sub = container.listen(workspaceProvider, (_, _) {});
    addTearDown(sub.close);

    container.read(workspaceProvider.notifier).setNodes([
      _christieNode(mock.port),
    ]);

    final ws = container.read(workspaceProvider.notifier);

    final rOsd = await ws.sendCommandToNodes(['c1'], 'OOS:1', source: CommandSource.osc);
    expect(rOsd.ok, 1);
    expect(mock.osd, 1);

    final rPat = await ws.sendCommandToNodes(
      ['c1'],
      'OTS:07',
      source: const CommandSource.web(ip: '127.0.0.1', role: 'operator'),
    );
    expect(rPat.ok, 1);
    expect(mock.itp, 1);

    final rIn = await ws.sendCommandToNodes(
      ['c1'],
      'IIS:HD2',
      source: const CommandSource.schedule('Show start'),
    );
    expect(rIn.ok, 1);
    expect(mock.sin, 2);

    final rLens = await ws.sendCommandToNodes(
      ['c1'],
      'VXX:LNSI2=+00100',
      source: const CommandSource.web(ip: '127.0.0.1', role: 'operator'),
    );
    expect(rLens.ok, 1);
    expect(mock.lho, 110);
    expect(mock.received, contains('(LMV+HSTP +10)'));

    final rHome = await ws.sendCommandToNodes(['c1'], 'VXX:LNSI1=+00001', source: CommandSource.osc);
    expect(rHome.ok, 1);
    expect(mock.received, contains('(LCB+HOME 1)'));

    final rDirect = await ws.sendCommandToNodes(['c1'], 'CHRISTIE:LAS+MODE=3', source: CommandSource.controlBar);
    expect(rDirect.ok, 1);
    expect(mock.lasMode, 3);

    final rRaw = await ws.sendCommandToNodes(['c1'], '(SHU 1)', source: CommandSource.controlBar);
    expect(rRaw.ok, 1);
    expect(mock.shu, 1);

    // Truly Panasonic-only commands are skipped without hitting NTCONTROL.
    final rUnsupported = await ws.sendCommandToNodes(
      ['c1'],
      'VXX:SEFS1=0.0',
      source: CommandSource.osc,
    );
    expect(rUnsupported.ok, 0);
    expect(rUnsupported.skipped, hasLength(1));
    expect(fake.sentCommands, isEmpty);
  });

  testWidgets('HoldStepButton fires single step on short click and continuous start/stop on hold', (
    tester,
  ) async {
    var steps = 0;
    var starts = 0;
    var stops = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: Center(
            child: SizedBox.square(
              dimension: 40,
              child: HoldStepButton(
                label: 'Shift right',
                enabled: true,
                onStep: () async {
                  steps++;
                  return true;
                },
                onHoldStart: () async {
                  starts++;
                  return true;
                },
                onHoldStop: () async {
                  stops++;
                },
                child: const Icon(Icons.chevron_right),
              ),
            ),
          ),
        ),
      ),
    );

    final center = tester.getCenter(find.byType(HoldStepButton));

    // Short click (< 300 ms): triggers single step, no continuous run.
    final tap = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 100));
    await tap.up();
    await tester.pump();
    expect(steps, 1);
    expect(starts, 0);
    expect(stops, 0);

    // Long hold (> 300 ms): starts continuous motor run and stops on release.
    final hold = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 350));
    expect(starts, 1);
    expect(stops, 0);
    await hold.up();
    await tester.pump();
    expect(stops, 1);
    expect(steps, 1);
  });
}
