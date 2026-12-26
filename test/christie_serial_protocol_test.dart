import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/core/services/christie_serial_protocol.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';

void main() {
  group('ChristieSerialProtocol framing & serialization', () {
    test('builds queries, commands, login, and raw frames', () {
      expect(ChristieSerialProtocol.query('pwr'), '(PWR?)');
      expect(ChristieSerialProtocol.query('sin', suffix: 'L'), '(SIN?L)');
      expect(ChristieSerialProtocol.command('pwr', 1), '(PWR 1)');
      expect(ChristieSerialProtocol.command('osd', true), '(OSD 1)');
      expect(ChristieSerialProtocol.command('osd', false), '(OSD 0)');
      expect(ChristieSerialProtocol.command('lcb+home'), '(LCB+HOME)');
      expect(ChristieSerialProtocol.command('lmv+hstp', '+10'), '(LMV+HSTP +10)');
      expect(
        ChristieSerialProtocol.command('net+eth0', '192.168.0.50'),
        '(NET+ETH0 "192.168.0.50")',
      );
      expect(
        ChristieSerialProtocol.command('msg', 'Hello World'),
        '(MSG "Hello World")',
      );
      expect(
        ChristieSerialProtocol.loginCommand('admin', 'pass123'),
        '(UID "admin" "pass123")',
      );
      expect(ChristieSerialProtocol.normalizeRaw('PWR 1'), '(PWR 1)');
      expect(ChristieSerialProtocol.normalizeRaw(' (PWR 1) '), '(PWR 1)');
    });

    test('extractFrames handles pipelined bursts, chunked streams, and quoted parens', () {
      const chunk1 =
          '(PWR!001 "On")(SST+SYST!000 000 "668:51 (Std:Min)" "Betriebsstunden")(SHU!00';
      final first = ChristieSerialProtocol.extractFrames(chunk1);
      expect(first.frames, hasLength(2));
      expect(first.frames[0].code, 'PWR');
      expect(first.frames[0].firstInt, 1);
      expect(first.frames[1].code, 'SST+SYST');
      expect(first.frames[1].tokens, ['000', '000', '668:51 (Std:Min)', 'Betriebsstunden']);
      expect(first.remainder, '(SHU!00');

      final second = ChristieSerialProtocol.extractFrames('${first.remainder}0)');
      expect(second.frames, hasLength(1));
      expect(second.frames.single.code, 'SHU');
      expect(second.frames.single.firstInt, 0);
      expect(second.remainder, isEmpty);
    });

    test('parses 5-digit projector address prefixes and error frames', () {
      final prefixed = ChristieSerialProtocol.parseFrame('(00001 PWR!001)');
      expect(prefixed.kind, ChristieFrameKind.reply);
      expect(prefixed.code, 'PWR');
      expect(prefixed.firstInt, 1);

      final err1 = ChristieSerialProtocol.parseFrame('(ERR001 "Invalid Parameter")');
      expect(err1.isError, isTrue);
      expect(ChristieSerialProtocol.isAuthError(err1), isFalse);

      final errAuth = ChristieSerialProtocol.parseFrame('(ERR011 "Access Denied")');
      expect(errAuth.isError, isTrue);
      expect(ChristieSerialProtocol.isAuthError(errAuth), isTrue);

      final errInline = ChristieSerialProtocol.parseFrame('(PWR!ERR012 "Login Required")');
      expect(errInline.isError, isTrue);
      expect(ChristieSerialProtocol.isAuthError(errInline), isTrue);
    });
  });

  group('ChristieSerialProtocol value & status parsers', () {
    test('parses power, shutter, bool, and list options', () {
      expect(
        ChristieSerialProtocol.parsePower(ChristieSerialProtocol.parseFrame('(PWR!000)')),
        PowerStatus.standby,
      );
      expect(
        ChristieSerialProtocol.parsePower(ChristieSerialProtocol.parseFrame('(PWR!001)')),
        PowerStatus.on,
      );
      expect(
        ChristieSerialProtocol.parsePower(ChristieSerialProtocol.parseFrame('(PWR!010)')),
        PowerStatus.cooling,
      );
      expect(
        ChristieSerialProtocol.parsePower(ChristieSerialProtocol.parseFrame('(PWR!011)')),
        PowerStatus.turningOn,
      );
      expect(
        ChristieSerialProtocol.parseShutter(ChristieSerialProtocol.parseFrame('(SHU!000)')),
        ShutterStatus.open,
      );
      expect(
        ChristieSerialProtocol.parseShutter(ChristieSerialProtocol.parseFrame('(SHU!001)')),
        ShutterStatus.closed,
      );
      expect(
        ChristieSerialProtocol.parseBool(ChristieSerialProtocol.parseFrame('(OSD!001)')),
        isTrue,
      );
      expect(
        ChristieSerialProtocol.parseBool(ChristieSerialProtocol.parseFrame('(OSD!000)')),
        isFalse,
      );

      final opt1 = ChristieSerialProtocol.parseListOption(
        ChristieSerialProtocol.parseFrame('(SIN!L001 "One-Port HDMI0")'),
      );
      expect(opt1?.index, 1);
      expect(opt1?.label, 'One-Port HDMI0');

      final opt2 = ChristieSerialProtocol.parseListOption(
        ChristieSerialProtocol.parseFrame('(ITP!015 "Square Grid")'),
      );
      expect(opt2?.index, 15);
      expect(opt2?.label, 'Square Grid');
    });

    test('parseStatusEntry supports both TruLife (with condition) and legacy formats', () {
      final truLife = ChristieSerialProtocol.parseStatusEntry(
        ChristieSerialProtocol.parseFrame(
          '(SST+TEMP!002 001 "45 C" "Lufteinlasstemperatur")',
        ),
      );
      expect(truLife, isNotNull);
      expect(truLife!.group, 'TEMP');
      expect(truLife.index, 2);
      expect(truLife.condition, 1);
      expect(truLife.value, '45 C');
      expect(truLife.description, 'Lufteinlasstemperatur');

      final legacy = ChristieSerialProtocol.parseStatusEntry(
        ChristieSerialProtocol.parseFrame('(SST+SYST!000 "668:51" "Projector Hours")'),
      );
      expect(legacy, isNotNull);
      expect(legacy!.condition, 0);
      expect(legacy.value, '668:51');
      expect(legacy.description, 'Projector Hours');

      final quotedNum = ChristieSerialProtocol.parseStatusEntry(
        ChristieSerialProtocol.parseFrame('(SST+SYST!000 "0" "Count")'),
      );
      expect(quotedNum, isNotNull);
      expect(quotedNum!.condition, 0);
      expect(quotedNum.value, '0');
    });

    test('parseSignal handles standard, multi-port, and no-signal entries', () {
      expect(
        ChristieSerialProtocol.parseSignal(const [
          ChristieStatusEntry(group: 'SIGN', index: 0, condition: 0, value: '1920x1080'),
          ChristieStatusEntry(group: 'SIGN', index: 2, condition: 0, value: '67.5 kHz'),
          ChristieStatusEntry(group: 'SIGN', index: 3, condition: 0, value: '60.00 Hz'),
        ]),
        '1920x1080 60.00Hz',
      );

      expect(
        ChristieSerialProtocol.parseSignal(const [
          ChristieStatusEntry(group: 'SIGN', index: 5001, condition: 0, value: '3840x2160 59.94Hz'),
        ]),
        '3840x2160 59.94Hz',
      );

      expect(
        ChristieSerialProtocol.parseSignal(const [
          ChristieStatusEntry(group: 'SIGN', index: 0, condition: 0, value: 'No Signal'),
        ]),
        'NO SIGNAL',
      );

      expect(ChristieSerialProtocol.parseSignal(const []), 'SIGNAL UNKNOWN');
    });

    test('buildTelemetry reads indexed fields in any projector language and reports faults', () {
      final telemetry = ChristieSerialProtocol.buildTelemetry(
        powerStatus: PowerStatus.on,
        shutterStatus: ShutterStatus.open,
        shutterKnown: true,
        connectionStatus: ConnectionStatus.connected,
        input: 'One-Port HDMI0',
        conf: const [
          ChristieStatusEntry(
            group: 'CONF',
            index: 0,
            condition: 0,
            value: 'Griffyn 4K35-RGB',
            description: 'プロジェクターモデル',
          ),
          ChristieStatusEntry(
            group: 'CONF',
            index: 1,
            condition: 0,
            value: 'SN-123456',
            description: 'シリアル番号',
          ),
        ],
        syst: const [
          ChristieStatusEntry(
            group: 'SYST',
            index: 0,
            condition: 0,
            value: '668:51',
            description: '稼働時間',
          ),
          ChristieStatusEntry(
            group: 'SYST',
            index: 27,
            condition: 0,
            value: '227.0V',
            description: '入力電圧',
          ),
          ChristieStatusEntry(
            group: 'SYST',
            index: 29,
            condition: 0,
            value: '1.45 - 2.0:1',
            description: 'レンズID',
          ),
        ],
        temp: const [
          ChristieStatusEntry(
            group: 'TEMP',
            index: 2,
            condition: 1,
            value: '41 °C',
            description: 'Intake',
          ),
          ChristieStatusEntry(
            group: 'TEMP',
            index: 3,
            condition: 0,
            value: '52 °C',
            description: 'Exhaust',
          ),
        ],
        sign: const [
          ChristieStatusEntry(group: 'SIGN', index: 0, condition: 0, value: '3840x2160'),
          ChristieStatusEntry(group: 'SIGN', index: 3, condition: 0, value: '60.0Hz'),
        ],
        alrm: const [
          ChristieStatusEntry(
            group: 'ALRM',
            index: 4,
            condition: 2,
            value: 'Fault',
            description: 'Intake Fan 1',
          ),
        ],
      );

      expect(telemetry.modelName, 'Griffyn 4K35-RGB');
      expect(telemetry.serialNumber, 'SN-123456');
      expect(telemetry.runtime, '668:51');
      expect(telemetry.acVoltage, '227.0V');
      expect(telemetry.lensThrowRatio, '1.45–2.0:1');
      expect(telemetry.intakeTemp, '41 °C');
      expect(telemetry.exhaustTemp, '52 °C');
      expect(telemetry.signal, '3840x2160 60.0Hz');
      expect(telemetry.errors, 'ERROR: Intake Fan 1; WARNING: Temperature · Intake');
    });

    test('parses TruLife+ 4-field ?L, ?M min/max, ?E enabled, 2-prefix errors, escapes & Russian no-signal', () {
      final optDisabled = ChristieSerialProtocol.parseListOption(
        ChristieSerialProtocol.parseFrame('(SIN!L001 000 00000 "None")'),
      );
      expect(optDisabled?.index, 0);
      expect(optDisabled?.enabled, isFalse);
      expect(optDisabled?.label, 'None');

      final optEnabled = ChristieSerialProtocol.parseListOption(
        ChristieSerialProtocol.parseFrame('(SIN!L001 001 00013 "Christie Link [B]")'),
      );
      expect(optEnabled?.index, 13);
      expect(optEnabled?.enabled, isTrue);
      expect(optEnabled?.label, 'Christie Link [B]');

      final optEnd = ChristieSerialProtocol.parseFrame('(SIN!L111 "--END--")');
      expect(ChristieSerialProtocol.isListEnd(optEnd), isTrue);
      expect(ChristieSerialProtocol.parseListOption(optEnd), isNull);

      final bounds = ChristieSerialProtocol.parseMinMax(
        ChristieSerialProtocol.parseFrame('(ZOM!M-1022 1040)'),
      );
      expect(bounds?.min, -1022);
      expect(bounds?.max, 1040);

      expect(
        ChristieSerialProtocol.parseEnabled(ChristieSerialProtocol.parseFrame('(SHU!E000)')),
        isTrue,
      );
      expect(
        ChristieSerialProtocol.parseEnabled(ChristieSerialProtocol.parseFrame('(LAS+REDP!E001)')),
        isFalse,
      );

      final err116 = ChristieSerialProtocol.parseFrame('(65535 00000 ERR00116 "Access Denied")');
      expect(err116.isError, isTrue);
      expect(ChristieSerialProtocol.isAuthError(err116), isTrue);

      final errNoAlarms = ChristieSerialProtocol.parseFrame('(65535 00000 ERR00009 "No status items")');
      expect(errNoAlarms.isNoStatusItems, isTrue);

      final asyncWarn = ChristieSerialProtocol.parseFrame(
        r'(65535 00000 ERR00000 "System Warning: \(SST+TEMP?002\) Air Intake = 41 °C")',
      );
      expect(asyncWarn.isAsyncNotification, isTrue);
      expect(ChristieSerialProtocol.isAuthError(asyncWarn), isFalse);

      final escaped = ChristieSerialProtocol.extractFrames(
        r'(SST+SIGN!5001 000 "HDMI, 3840x2160 @ 60.00Hz \(Good signal\)" "HDMI Port 1")',
      );
      expect(escaped.frames, hasLength(1));
      final entry = ChristieSerialProtocol.parseStatusEntry(escaped.frames.single)!;
      expect(entry.value, 'HDMI, 3840x2160 @ 60.00Hz (Good signal)');
      expect(ChristieSerialProtocol.parseSignal([entry]), '3840x2160 60.00Hz');

      expect(
        ChristieSerialProtocol.parseSignal(const [
          ChristieStatusEntry(group: 'SIGN', index: 5001, condition: 0, value: 'HDMI, (нет сигнала)'),
        ]),
        'NO SIGNAL',
      );

      expect(ChristieSerialProtocol.isForbidden('LAS+EBLU'), isTrue);
      expect(ChristieSerialProtocol.isForbidden('(LAS+ERED 1)'), isTrue);
      expect(ChristieSerialProtocol.isForbidden('LAS+POWR'), isFalse);
    });
  });
}
