import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/core/services/christie_serial_protocol.dart';
import 'package:projector_grid/features/workspace/domain/lens_throw_ratio.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';

ProjectorNode _node(
  String id, {
  ProjectorBrand brand = ProjectorBrand.panasonic,
  String name = 'PT-RZ31K',
  ConnectionStatus status = ConnectionStatus.connected,
  String? throwRatio,
}) => ProjectorNode(
  id: id,
  name: name,
  brand: brand,
  ipAddress: '10.0.0.$id',
  x: 0,
  y: 0,
  connectionStatus: status,
  lensThrowRatio: throwRatio,
);

void main() {
  group('parseThrowRatio', () {
    test('parses zoom ranges and fixed lenses', () {
      expect(parseThrowRatio('1.45-2.0:1'), '1.45–2.0:1');
      expect(parseThrowRatio('1,45–2,0:1'), '1.45–2.0:1');
      expect(parseThrowRatio('ILS1 1.45 - 2.0:1 Zoom'), '1.45–2.0:1');
      expect(parseThrowRatio('0.67:1'), '0.67:1');
      expect(parseThrowRatio('0.38:1 UST'), '0.38:1');
      expect(parseThrowRatio('0,72:1 Fixed'), '0.72:1');
    });

    test('rejects non-lens ratios and status words', () {
      expect(parseThrowRatio('Detected'), isNull);
      expect(parseThrowRatio('Not Detected'), isNull);
      expect(parseThrowRatio('16:9'), isNull);
      expect(parseThrowRatio('2000:1'), isNull);
      expect(parseThrowRatio('10000:1'), isNull);
      expect(parseThrowRatio('2.0-1.4:1'), isNull);
      expect(parseThrowRatio(''), isNull);
      expect(parseThrowRatio(null), isNull);
    });
  });

  group('Panasonic lens parsing and lookup', () {
    test('parses QVX:LNES6 and QVX:LNEI1 replies', () {
      expect(parsePanasonicDetectedLens('LNES6=ET-D75LE20'), 'ET-D75LE20');
      expect(parsePanasonicDetectedLens('ET-D3LEW200'), 'ET-D3LEW200');
      expect(parsePanasonicDetectedLens('LNES6='), isNull);
      expect(parsePanasonicDetectedLens('ER401'), isNull);
      expect(panasonicLensCodeName('LNEI1=+00001'), 'ET-D75LE6');
      expect(panasonicLensCodeName('LNEI1=+00003'), 'ET-D75LE20');
      expect(panasonicLensCodeName('+00009'), 'ET-D75LE50');
      expect(panasonicLensCodeName('ER401'), isNull);
    });

    test('maps Panasonic lenses to throw ratios with body overrides', () {
      expect(
        panasonicLensThrowRatio('ET-D75LE20', projectorModel: 'PT-RZ31K'),
        '1.67–2.41:1',
      );
      expect(
        panasonicLensThrowRatio('ET-D75LE20', projectorModel: 'PT-DS20K2'),
        '1.80–2.61:1',
      );
      expect(
        panasonicLensThrowRatio('ET-D3LEW200', projectorModel: 'PT-RQ35K'),
        '0.65–0.85:1',
      );
      expect(
        panasonicLensThrowRatio('ET-D3LEW200', projectorModel: 'PT-RQ25K'),
        '0.78–1.02:1',
      );
      expect(
        panasonicLensThrowRatio('ET-D3LEU100', projectorModel: 'PT-RQ35K'),
        '0.37:1',
      );
      expect(
        panasonicLensThrowRatio('ET-DLE060', projectorModel: 'PT-RZ120'),
        '0.60–0.80:1',
      );
      expect(
        panasonicLensThrowRatio('ET-C1W400', projectorModel: 'PT-REQ15'),
        '0.68–0.95:1',
      );
      expect(panasonicLensThrowRatio('ET-UNKNOWN'), isNull);
    });
  });

  group('Christie telemetry throw ratio extraction', () {
    test('reads fixed lens from SYST #29 and falls back to other entries', () {
      final fixed = ChristieSerialProtocol.buildTelemetry(
        powerStatus: PowerStatus.on,
        shutterStatus: ShutterStatus.open,
        shutterKnown: true,
        connectionStatus: ConnectionStatus.connected,
        input: 'HDMI 1',
        conf: const [],
        syst: const [
          ChristieStatusEntry(
            group: 'SYST',
            index: 29,
            condition: 0,
            value: '0.67:1 Fixed',
            description: 'Lens ID',
          ),
        ],
        temp: const [],
        sign: const [],
        alrm: const [],
      );
      expect(fixed.lensThrowRatio, '0.67:1');

      final fallback = ChristieSerialProtocol.buildTelemetry(
        powerStatus: PowerStatus.on,
        shutterStatus: ShutterStatus.open,
        shutterKnown: true,
        connectionStatus: ConnectionStatus.connected,
        input: 'HDMI 1',
        conf: const [
          ChristieStatusEntry(
            group: 'CONF',
            index: 5,
            condition: 0,
            value: 'ILS1 1.13-1.31:1',
            description: 'Lens Type',
          ),
        ],
        syst: const [
          ChristieStatusEntry(
            group: 'SYST',
            index: 29,
            condition: 0,
            value: 'Detected',
            description: 'Lens ID',
          ),
        ],
        temp: const [],
        sign: const [],
        alrm: const [],
      );
      expect(fallback.lensThrowRatio, '1.13–1.31:1');
    });
  });

  group('selectedThrowRatioLabel', () {
    test('handles single, multi, offline, fallback, and mixed selections', () {
      expect(selectedThrowRatioLabel(const []), '-');
      expect(
        selectedThrowRatioLabel([_node('1', throwRatio: '1.67–2.41:1')]),
        '1.67–2.41:1',
      );
      expect(
        selectedThrowRatioLabel([
          _node(
            '1',
            status: ConnectionStatus.offline,
            throwRatio: '1.67–2.41:1',
          ),
        ]),
        '-',
      );
      expect(
        selectedThrowRatioLabel([
          _node('1', name: 'PT-RZ31K'),
        ], fallbackDetectedLens: 'ET-D75LE20'),
        '1.67–2.41:1',
      );
      expect(
        selectedThrowRatioLabel([
          _node('1', throwRatio: '1.45–2.0:1'),
          _node('2', throwRatio: '1.45–2.0:1'),
        ]),
        '1.45–2.0:1',
      );
      expect(
        selectedThrowRatioLabel([
          _node('1', throwRatio: '1.45–2.0:1'),
          _node('2', throwRatio: '0.67:1'),
        ]),
        'Mixed',
      );
      expect(
        selectedThrowRatioLabel([
          _node('1', throwRatio: '1.45–2.0:1'),
          _node('2'),
        ]),
        '-',
      );
    });
  });
}
