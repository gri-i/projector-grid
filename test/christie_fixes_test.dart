import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/alert_rule.dart';
import 'package:projector_grid/features/workspace/domain/command_source.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/domain/signal_watch.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_telemetry.dart';
import 'package:projector_grid/features/workspace/presentation/providers/alignment_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/app_settings_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/panel_reader_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/selection_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/signal_watch_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';

import 'helpers/fake_protocol_service.dart';
import 'helpers/test_config_dir.dart';
import 'support/christie_http.dart';

/// Minimal local Christie C4J mock server for driver & provider integration tests.
class _MockChristieServer {
  late final HttpServer server;
  final List<(String code, Object? value)> sets = [];
  int pwr = 1;
  int shu = 0;
  bool osd = false;
  int itp = 0;
  int sin = 1;
  int lho = 100;
  int lasMode = 1;
  bool signalPresent = true;
  bool? _lastNotifiedSignal;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.serveChristie((request) async {
      final body = await utf8.decoder.bind(request).join();
      final data = jsonDecode(body) as Map;
      final method = data['method'] as String;
      final params = data['params'] is Map ? data['params'] as Map : const {};
      Object? result = true;
      switch (method) {
        case 'session:connect':
          result = '/cgi-bin/c4jweb?SessionId=test';
        case 'status:getGroups':
          result = [];
        case 'session:getNotifications':
          await Future<void>.delayed(const Duration(milliseconds: 20));
          final notifications = <Map<String, Object?>>[
            {
              'method': 'control:notify',
              'params': {'code': 'PWR', 'value': pwr},
            },
            {
              'method': 'control:notify',
              'params': {'code': 'SHU', 'value': shu},
            },
          ];
          if (_lastNotifiedSignal != signalPresent) {
            _lastNotifiedSignal = signalPresent;
            notifications.add({
              'method': 'video:notifyInputInfo',
              'params': [
                {
                  'idx': sin,
                  'name': 'One-Port HDMI0',
                  'active': true,
                  'imageType': signalPresent ? 0 : 3,
                  'res': '1920x1080',
                  'vFreq': '60.00Hz',
                  'subImages': [
                    {'present': signalPresent},
                  ],
                },
              ],
            });
          }
          result = notifications;
        case 'video:getInputInfo':
          result = [
            {
              'idx': sin,
              'name': 'One-Port HDMI0',
              'active': true,
              'imageType': signalPresent ? 0 : 3,
              'res': '1920x1080',
              'vFreq': '60.00Hz',
              'subImages': [
                {'present': signalPresent},
              ],
            },
          ];
        case 'control:get':
          final code = params['code'] as String?;
          result = switch (code) {
            'PWR' => {'code': 'PWR', 'value': pwr},
            'SHU' => {'code': 'SHU', 'value': shu},
            'ITP' => {'code': 'ITP', 'value': itp},
            'SIN' => {'code': 'SIN', 'value': sin},
            _ => {'code': code, 'value': 0},
          };
        case 'control:getAttributes':
          result = _attributes(params['code'] as String? ?? '');
        case 'control:getProperties':
          result = _properties(params['code'] as String? ?? '');
        case 'control:set':
          final code = params['code'] as String;
          final value = params['value'];
          sets.add((code, value));
          switch (code) {
            case 'PWR':
              pwr = value as int;
            case 'SHU':
              shu = value as int;
            case 'OSD':
              osd = value as bool;
            case 'ITP':
              itp = value as int;
            case 'SIN':
              sin = value as int;
            case 'LHO':
              lho = (value as num).round();
            case 'LAS+MODE':
              lasMode = value as int;
          }
          result = true;
      }
      request.response.write(
        jsonEncode({'jsonrpc': '2.0', 'id': data['id'], 'result': result}),
      );
      await request.response.close();
    });
  }

  Map<String, Object?> _attributes(String code) => switch (code) {
    'PWR' => {
      'code': 'PWR',
      'type': 400,
      'list': [
        {'idx': 0, 'text': 'Standby'},
        {'idx': 1, 'text': 'On'},
      ],
    },
    'OSD' => {'code': 'OSD', 'type': 100},
    'ITP' => {
      'code': 'ITP',
      'type': 410,
      'list': [
        {'idx': 0, 'text': 'Off'},
        {'idx': 1, 'text': 'Grid'},
        {'idx': 3, 'text': 'White'},
        {'idx': 5, 'text': 'Black'},
        {'idx': 9, 'text': 'Color Bars'},
        {'idx': 15, 'text': 'Square Grid'},
        {'idx': 21, 'text': 'Boresight'},
      ],
    },
    'SIN' => {
      'code': 'SIN',
      'type': 400,
      'list': [
        {'idx': 0, 'text': 'None', 'enabled': false},
        {'idx': 1, 'text': 'One-Port HDMI0'},
        {'idx': 2, 'text': 'One-Port HDMI1'},
        {'idx': 6, 'text': 'One-Port DP0'},
        {'idx': 8, 'text': 'One-Port SDI0'},
      ],
    },
    'LHO' => {'code': 'LHO', 'type': 200, 'min': -2050, 'max': 2050},
    'LCB+HOME' => {'code': 'LCB+HOME', 'type': 500},
    'LAS+MODE' => {
      'code': 'LAS+MODE',
      'type': 400,
      'list': [
        {'idx': 1, 'text': 'Manual RGB'},
        {'idx': 3, 'text': 'LiteLOC'},
      ],
    },
    _ => {'code': code, 'type': 200, 'min': 0, 'max': 100},
  };

  Map<String, Object?> _properties(String code) => switch (code) {
    'PWR' => {'enabled': true, 'access': 2, 'value': pwr},
    'OSD' => {'enabled': true, 'access': 2, 'value': osd},
    'ITP' => {'enabled': true, 'access': 2, 'value': itp},
    'SIN' => {'enabled': true, 'access': 2, 'value': sin},
    'LHO' => {'enabled': true, 'access': 2, 'value': lho},
    'LCB+HOME' => {'enabled': true, 'access': 2, 'value': null},
    'LAS+MODE' => {'enabled': true, 'access': 2, 'value': lasMode},
    _ => {'enabled': false, 'access': 0, 'value': null},
  };

  Future<void> close() => server.close(force: true);
}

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

  test('SignalWatch and PanelReader send zero NTCONTROL queries to Christie, while SignalWatch tracks Christie dropouts passively', () async {
    final mock = _MockChristieServer();
    await mock.start();
    addTearDown(mock.close);

    final fake = FakeProtocolService();
    final container = ProviderContainer(
      overrides: [protocolServiceProvider.overrideWithValue(fake)],
    );
    addTearDown(container.dispose);

    // Enable signalLost alerts and start watchers.
    container.read(appSettingsProvider.notifier).setAlertSettings(
      const AlertSettings(enabled: {AlertRule.signalLost}),
    );
    final watchSub = container.listen(signalWatchProvider, (_, _) {});
    final panelSub = container.listen(panelReaderProvider, (_, _) {});
    addTearDown(watchSub.close);
    addTearDown(panelSub.close);

    final christieNode = ProjectorNode(
      id: 'c1',
      name: 'Griffyn',
      brand: ProjectorBrand.christie,
      ipAddress: '127.0.0.1',
      port: mock.server.port,
      x: 0,
      y: 0,
      connectionStatus: ConnectionStatus.connected,
      powerStatus: PowerStatus.on,
      input: 'One-Port HDMI0',
      signal: '1920x1080 60.00Hz',
    );
    container.read(workspaceProvider.notifier).setNodes([christieNode]);
    container.read(selectionProvider.notifier).selectOnly('c1');

    // Wait long enough that NTCONTROL 2s polling would have fired if misconfigured.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(fake.sentQuick, isEmpty);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);

    // Simulate live Christie dropout push (without replacing the project).
    mock.signalPresent = false;
    container.read(workspaceProvider.notifier).applyPolledSignal(
      'c1',
      'NO SIGNAL',
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // Zero NTCONTROL queries sent (even for confirmation!), yet SignalLoss opened.
    expect(fake.sentQuick, isEmpty);
    expect(container.read(signalWatchProvider)['c1']?.open, isTrue);

    // Signal recovers via Christie's live video:notifyInputInfo push.
    mock.signalPresent = true;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(container.read(signalWatchProvider)['c1']?.open, isFalse);
    expect(fake.sentQuick, isEmpty);
  });

  test('AlignmentMode controls Christie via ChristieDriver with zero NTCONTROL traffic', () async {
    final mock = _MockChristieServer()..shu = 0..itp = 0;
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
      ProjectorNode(
        id: 'c1',
        name: 'M4K25',
        brand: ProjectorBrand.christie,
        ipAddress: '127.0.0.1',
        port: mock.server.port,
        x: 0,
        y: 0,
        connectionStatus: ConnectionStatus.connected,
        powerStatus: PowerStatus.on,
        shutterStatus: ShutterStatus.open,
      ),
    ]);

    await container.read(alignmentProvider.notifier).enter();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(container.read(alignmentProvider).active, isTrue);
    // Geometry preset puts focused pattern OTS:07 -> Christie ITP=1 (Grid).
    expect(mock.itp, 1);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);

    await container.read(alignmentProvider.notifier).exit();
    expect(container.read(alignmentProvider).active, isFalse);
    // Restored to original pattern Off (ITP=0) and open shutter (SHU=0).
    expect(mock.itp, 0);
    expect(mock.shu, 0);
    expect(fake.sentRaw, isEmpty);
    expect(fake.sentCommands, isEmpty);
  });

  test('WorkspaceNotifier.sendCommandToNodes dispatches OSD, patterns, inputs, lens and direct Christie commands', () async {
    final mock = _MockChristieServer();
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
      ProjectorNode(
        id: 'c1',
        name: 'M4K25',
        brand: ProjectorBrand.christie,
        ipAddress: '127.0.0.1',
        port: mock.server.port,
        x: 0,
        y: 0,
        connectionStatus: ConnectionStatus.connected,
        powerStatus: PowerStatus.on,
      ),
    ]);

    final ws = container.read(workspaceProvider.notifier);

    final rOsd = await ws.sendCommandToNodes(['c1'], 'OOS:1', source: CommandSource.osc);
    expect(rOsd.ok, 1);
    expect(mock.osd, isTrue);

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

    final rHome = await ws.sendCommandToNodes(['c1'], 'VXX:LNSI1=+00001', source: CommandSource.osc);
    expect(rHome.ok, 1);
    expect(mock.sets.any((e) => e.$1 == 'LCB+HOME'), isTrue);

    final rDirect = await ws.sendCommandToNodes(['c1'], 'CHRISTIE:LAS+MODE=3', source: CommandSource.controlBar);
    expect(rDirect.ok, 1);
    expect(mock.lasMode, 3);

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
}
