import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/core/services/christie_serial_protocol.dart';
import 'package:projector_grid/features/workspace/domain/christie_input_info.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/presentation/providers/project_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';

import 'helpers/fake_protocol_service.dart';
import 'helpers/test_config_dir.dart';

void main() {
  final tempDir = useTempConfigDir();

  group('ChristieInputInfo', () {
    test('formats hardware labels by connector type and port count', () {
      expect(ChristieInputInfo.formatHardwareLabel('One-Port HDMI0'), 'HDMI 0');
      expect(ChristieInputInfo.formatHardwareLabel('One-Port SDI3'), 'SDI 3');
      expect(
        ChristieInputInfo.formatHardwareLabel('One-Port VOM-DP0'),
        'VOM DP 0',
      );
      expect(
        ChristieInputInfo.formatHardwareLabel('Two-Port HDMI'),
        'HDMI (2-Port)',
      );
      expect(
        ChristieInputInfo.formatHardwareLabel('Four-Port SDI'),
        'SDI (4-Port)',
      );
      expect(
        ChristieInputInfo.formatHardwareLabel('Christie Link [A]'),
        'Christie Link A',
      );
      // Numeric-only firmware labels fall back to connector type (DVI/HDMI/DP/SDI)
      expect(
        ChristieInputInfo.formatHardwareLabel('001', signalType: 'DVI'),
        'DVI 1',
      );
      expect(
        ChristieInputInfo.formatHardwareLabel('Input 2', signalType: 'HDMI'),
        'HDMI 2',
      );
      expect(
        ChristieInputInfo.formatHardwareLabel(
          '3',
          signalType: 'DisplayPort',
          portCount: 2,
        ),
        'DP 3 (2-Port)',
      );

      // 3-token TruLife (SIN!L001 001 "One-Port DVI0") parses label instead of "001"
      final frame = ChristieSerialProtocol.parseFrame(
        'SIN!L001 001 "One-Port DVI0"',
      );
      final opt = ChristieSerialProtocol.parseListOption(frame)!;
      expect(opt.index, 1);
      expect(opt.enabled, isTrue);
      expect(opt.label, 'One-Port DVI0');

      // Merging numeric SIN?L options keeps descriptive video:getInputInfo connector name
      final merged = ChristieInputInfo.mergeWithSinOptions(
        [
          const ChristieInputInfo(
            idx: 1,
            rawName: '001',
            signalType: 'DVI',
            signalState: ChristieInputSignalState.locked,
            resolution: '1920x1080',
            vFreq: '60.00Hz',
          ),
          const ChristieInputInfo(
            idx: 2,
            rawName: 'One-Port HDMI0',
            signalType: 'HDMI',
            signalState: ChristieInputSignalState.noSignal,
          ),
        ],
        const [
          {'idx': 1, 'text': '001', 'enabled': true},
          {'idx': 2, 'text': '002', 'enabled': true},
        ],
        activeIdx: 1,
      );
      expect(merged[0].hardwareLabel, 'DVI 1');
      expect(merged[0].connectorBadge, 'DVI');
      expect(merged[1].hardwareLabel, 'HDMI 0');
      expect(merged[1].connectorBadge, 'HDMI');
    });

    test('parses real recorded Griffyn 4K35-RGB video:notifyInputInfo fixture', () {
      final fixture = jsonDecode(
        File('test/fixtures/christie/griffyn_4k35_rgb_ru.json')
            .readAsStringSync(),
      ) as List;
      final videoEvent = fixture
          .whereType<Map>()
          .firstWhere((e) => e['method'] == 'video:notifyInputInfo');
      final inputs = ChristieInputInfo.parseVideoInputList(videoEvent['params']);
      expect(inputs.length, greaterThanOrEqualTo(10));
      expect(inputs.first.idx, 1);
      expect(inputs.first.hardwareLabel, 'HDMI 0');
      expect(inputs.first.active, isTrue);
      expect(inputs.first.signalState, ChristieInputSignalState.noSignal);
      expect(inputs.first.signalSummary, 'No signal');

      final sdi3 = inputs.firstWhere((i) => i.rawName == 'One-Port SDI3');
      expect(sdi3.hardwareLabel, 'SDI 3');
      expect(sdi3.slotBadge, 'Slot 1');
    });

    test('distinguishes locked, partial multi-port, and inactive backup signals', () {
      final parsed = ChristieInputInfo.parseVideoInputList([
        {
          'idx': 1,
          'name': 'One-Port HDMI0',
          'active': true,
          'imageType': 0,
          'portConfig': 1,
          'res': '3840x2160',
          'vFreq': '60.00Hz',
          'signalTypeStr': 'HDMI',
          'subImages': [
            {'input': 1, 'present': true, 'slot': 0},
          ],
        },
        {
          'idx': 2,
          'name': 'Four-Port SDI',
          'active': false,
          'imageType': 0,
          'portConfig': 4,
          'res': '4096x2160',
          'vFreq': '59.94Hz',
          'signalTypeStr': 'SDI',
          'subImages': [
            {'input': 1, 'present': true, 'slot': 1},
            {'input': 2, 'present': true, 'slot': 1},
            {'input': 3, 'present': true, 'slot': 1},
            {'input': 4, 'present': false, 'slot': 1},
          ],
        },
        {
          'idx': 3,
          'name': 'One-Port DP0',
          'active': false,
          'imageType': 0,
          'portConfig': 1,
          'res': '1920x1080',
          'vFreq': '50.00Hz',
          'signalTypeStr': 'DisplayPort',
          'subImages': [
            {'input': 1, 'present': true, 'slot': 2},
          ],
        },
      ]);

      expect(parsed, hasLength(3));
      expect(parsed[0].signalState, ChristieInputSignalState.locked);
      expect(parsed[0].signalSummary, '3840x2160 · 60 Hz');
      expect(parsed[0].portBadge, '1P');

      expect(parsed[1].signalState, ChristieInputSignalState.partial);
      expect(parsed[1].portCount, 4);
      expect(parsed[1].portBadge, '4P');
      expect(parsed[1].slotBadge, 'Slot 1');
      expect(parsed[1].signalSummary, 'Partial (3/4) · 4096x2160');

      // Inactive backup input still reports locked signal!
      expect(parsed[2].active, isFalse);
      expect(parsed[2].hasSignal, isTrue);
      expect(parsed[2].signalSummary, '1920x1080 · 50 Hz');
    });
  });

  test('ProjectStateNotifier persists christieInputLabels in .pgrid', () async {
    final path = '${tempDir().path}/christie_inputs.pgrid';
    final container = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
        projectSaveDialogProvider.overrideWithValue(
          ({
            required title,
            required defaultName,
            required filterLabel,
            required extension,
            initialDirectory,
          }) async => path,
        ),
      ],
    );
    addTearDown(container.dispose);

    final ws = container.read(workspaceProvider.notifier);
    ws.setNodes([
      const ProjectorNode(
        id: 'c1',
        name: 'M 4K+25',
        brand: ProjectorBrand.christie,
        ipAddress: '192.168.0.59',
        port: 3002,
        login: '',
        password: '',
        x: 0,
        y: 0,
      ),
      const ProjectorNode(
        id: 'p1',
        name: 'PT-RQ25K',
        ipAddress: '192.168.0.10',
        x: 200,
        y: 0,
      ),
    ]);
    ws.setChristieInputLabel('c1', 1, 'Main Watchout');
    ws.setChristieInputLabel('c1', 8, 'Backup SDI');

    expect(
      await container.read(projectStateProvider.notifier).saveProjectAs(),
      isTrue,
    );

    final raw = jsonDecode(await File(path).readAsString()) as Map;
    final rawNodes = (raw['nodes'] as List).cast<Map>();
    expect(rawNodes[0]['christieInputLabels'], {
      '1': 'Main Watchout',
      '8': 'Backup SDI',
    });
    expect(rawNodes[1].containsKey('christieInputLabels'), isFalse);

    final reopen = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
      ],
    );
    addTearDown(reopen.dispose);
    await reopen.read(projectStateProvider.notifier).openProject(path);
    final loaded = reopen.read(workspaceProvider);
    expect(loaded[0].christieInputLabels, {1: 'Main Watchout', 8: 'Backup SDI'});
    expect(loaded[1].christieInputLabels, isEmpty);
  });
}
