import '../../features/workspace/domain/lens_throw_ratio.dart'
    as domain_throw_ratio;
import '../../features/workspace/domain/projector_node.dart';
import '../../features/workspace/domain/projector_telemetry.dart';

/// Standard documented TCP port for Christie ASCII serial commands.
const int kChristieSerialPort = 3002;

/// Standard HTTP port for Christie's web UI and optional Twist upload API.
const int kChristieHttpPort = 80;

/// Kind of frame received from a Christie projector on TCP port 3002.
enum ChristieFrameKind { reply, error, unknown }

/// One parsed `(...)` frame from the Christie ASCII serial protocol.
class ChristieFrame {
  const ChristieFrame({
    required this.raw,
    required this.code,
    required this.kind,
    required this.payload,
    required this.tokens,
  });

  final String raw;

  /// Full command code, upper-cased (e.g. `PWR`, `SST+CONF`, `LMV+HSTP`, `ERR`).
  final String code;
  final ChristieFrameKind kind;

  /// Raw text after `!` (or after `ERR` for error frames).
  final String payload;

  /// Tokenized payload: bare words and unquoted `"..."` strings.
  final List<String> tokens;

  bool get isError => kind == ChristieFrameKind.error;

  /// Unsolicited asynchronous status broadcast emitted by `EME 1`
  /// (`(65535 00000 ERR00000 "System Warning: ...")` or `FYI00000`).
  bool get isAsyncNotification => code == 'ERR00000' || code == 'FYI00000';

  /// Returned by `(SST+ALRM?)` on TruLife+ when there are zero active alarms.
  bool get isNoStatusItems => isError && RegExp(r'^ERR0*9$').hasMatch(code);

  int? get firstInt => tokens.isEmpty ? null : int.tryParse(tokens.first);
  double? get firstDouble =>
      tokens.isEmpty ? null : double.tryParse(tokens.first);

  @override
  String toString() => 'ChristieFrame($raw)';
}

/// One indexed entry parsed from an `(SST+<GROUP>!...)` status reply.
class ChristieStatusEntry {
  const ChristieStatusEntry({
    required this.group,
    required this.index,
    required this.condition,
    required this.value,
    this.description = '',
  });

  final String group;
  final int index;

  /// `0` = OK, `1` = Warning, `2` = Error.
  final int condition;
  final String value;
  final String description;
}

/// One selectable option parsed from a `(<CODE>?L)` list query.
class ChristieOption {
  const ChristieOption({
    required this.index,
    required this.label,
    this.enabled = true,
  });

  final int index;
  final String label;
  final bool enabled;
}

/// Pure framing, serialization, and parsing for the documented Christie ASCII
/// Serial Command Protocol (TCP port 3002).
abstract final class ChristieSerialProtocol {
  /// Codes Christie removed from the serial API because they can damage the
  /// optical diffuser (Service Bulletin 020-200567-01). Never send these.
  static const Set<String> forbiddenCodes = {
    'LAS+EBLU',
    'LAS+EGRN',
    'LAS+ERED',
  };

  /// True when a code or raw frame targets a hardware-unsafe command.
  static bool isForbidden(String codeOrFrame) {
    final upper = codeOrFrame.toUpperCase();
    for (final code in forbiddenCodes) {
      if (upper == code || upper.contains(code)) return true;
    }
    return false;
  }

  /// Builds a framed query: `(PWR?)`, `(SST+CONF?)`, `(SIN?L)`, `(LHO?M)`.
  static String query(String code, {String suffix = ''}) =>
      '(${code.toUpperCase()}?$suffix)';

  /// Builds a framed set/action command: `(PWR 1)`, `(NET+ETH0 "10.0.0.5")`.
  static String command(String code, [Object? value]) {
    final upper = code.toUpperCase();
    if (value == null) return '($upper)';
    if (value is bool) return '($upper ${value ? 1 : 0})';
    if (value is num) return '($upper $value)';
    final text = value.toString();
    if (text.isEmpty) return '($upper "")';
    if (text.startsWith('"') && text.endsWith('"')) return '($upper $text)';
    // Quote strings containing spaces or non-token characters.
    if (RegExp(r'[\s()"]').hasMatch(text) ||
        RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(text)) {
      return '($upper "${_escape(text)}")';
    }
    return '($upper $text)';
  }

  /// Builds an optional `(UID "user" "password")` authentication frame.
  static String loginCommand(String login, String password) =>
      '(UID "${_escape(login)}" "${_escape(password)}")';

  /// Normalizes a user-supplied Christie command string so it is always
  /// safely enclosed in `(...)`.
  static String normalizeRaw(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('(') && trimmed.endsWith(')')) return trimmed;
    return '($trimmed)';
  }

  static String _escape(String value) => value.replaceAll('"', '');

  /// Extracts all complete balanced `(...)` frames from [buffer] (handling
  /// double-quoted strings and `\"` / `\(` / `\)` escapes safely) and returns
  /// the parsed frames plus any incomplete trailing remainder.
  static ({List<ChristieFrame> frames, String remainder}) extractFrames(
    String buffer,
  ) {
    final frames = <ChristieFrame>[];
    var inQuotes = false;
    var escaped = false;
    var open = false;
    var start = -1;

    for (var i = 0; i < buffer.length; i++) {
      final ch = buffer[i];
      if (!open) {
        if (ch == '(') {
          open = true;
          start = i;
          inQuotes = false;
          escaped = false;
        }
        continue;
      }
      if (escaped) {
        escaped = false;
        continue;
      }
      if (ch == r'\') {
        escaped = true;
        continue;
      }
      if (ch == '"') {
        inQuotes = !inQuotes;
        continue;
      }
      if (inQuotes) continue;
      if (ch == '(') {
        // An unquoted opening bracket restarts the frame (drops noisy prefix).
        start = i;
      } else if (ch == ')') {
        final raw = buffer.substring(start, i + 1);
        frames.add(parseFrame(raw));
        open = false;
        start = -1;
      }
    }

    final remainder = open && start >= 0 ? buffer.substring(start) : '';
    return (frames: frames, remainder: remainder);
  }

  /// Parses a single `(...)` frame into a [ChristieFrame].
  static ChristieFrame parseFrame(String raw) {
    final trimmed = raw.trim();
    final inner = trimmed.startsWith('(') && trimmed.endsWith(')')
        ? trimmed.substring(1, trimmed.length - 1).trim()
        : trimmed;

    // Error / async frames with 0, 1, or 2 numeric address prefixes:
    // `(ERR001 ...)`, `(65535 00000 ERR00116 "...")`, `(65535 00000 FYI00000 "...")`
    final errMatch = RegExp(
      r'^(?:\d+\s+){0,2}(ERR\w*|FYI\w*)(.*)$',
      caseSensitive: false,
    ).firstMatch(inner);
    if (errMatch != null) {
      final code = errMatch.group(1)!.toUpperCase();
      final payload = errMatch.group(2)!.trim();
      final isInfo = code.startsWith('FYI');
      return ChristieFrame(
        raw: trimmed,
        code: code,
        kind: isInfo ? ChristieFrameKind.unknown : ChristieFrameKind.error,
        payload: payload,
        tokens: tokenize(payload),
      );
    }

    // Standard reply frame with 0, 1, or 2 numeric address prefixes (with or
    // without a space before the code, e.g. `(01001 00000ADR!000)`):
    // `(PWR!001 "On")`, `(SST+CONF!000 000 "Griffyn 4K35-RGB")`, `(SIN!L001 ...)`
    final replyMatch = RegExp(
      r'^(?:\d{1,5}(?:\s+\d{1,5})?\s*)?([A-Za-z][A-Za-z0-9_+]*)!([^]*)$',
    ).firstMatch(inner);
    if (replyMatch != null) {
      final code = replyMatch.group(1)!.toUpperCase();
      final payload = replyMatch.group(2)!.trim();
      final tokens = tokenize(payload);
      final isErrPayload =
          tokens.isNotEmpty &&
          RegExp(r'^ERR\d*$', caseSensitive: false).hasMatch(tokens.first);
      return ChristieFrame(
        raw: trimmed,
        code: code,
        kind: isErrPayload ? ChristieFrameKind.error : ChristieFrameKind.reply,
        payload: payload,
        tokens: tokens,
      );
    }

    return ChristieFrame(
      raw: trimmed,
      code: '',
      kind: ChristieFrameKind.unknown,
      payload: inner,
      tokens: tokenize(inner),
    );
  }

  /// Splits a Christie payload into tokens, preserving double-quoted strings
  /// without their enclosing quotes and unescaping `\"`, `\(`, `\)`, `\\`.
  static List<String> tokenize(String payload) {
    final result = <String>[];
    final buf = StringBuffer();
    var inQuotes = false;
    var hadQuotes = false;
    var escaped = false;

    void flush() {
      if (buf.isNotEmpty || hadQuotes) {
        result.add(buf.toString());
        buf.clear();
        hadQuotes = false;
      }
    }

    for (var i = 0; i < payload.length; i++) {
      final ch = payload[i];
      if (escaped) {
        buf.write(ch);
        escaped = false;
        continue;
      }
      if (inQuotes && ch == r'\') {
        escaped = true;
        continue;
      }
      if (ch == '"') {
        if (inQuotes) {
          inQuotes = false;
          flush();
        } else {
          flush();
          inQuotes = true;
          hadQuotes = true;
        }
      } else if (!inQuotes &&
          (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')) {
        flush();
      } else {
        buf.write(ch);
      }
    }
    flush();
    return result;
  }

  /// True when an error frame indicates authentication / login failure
  /// (TruLife+ `ERR00116`, legacy `ERR011`/`ERR012`, or auth error text).
  static bool isAuthError(ChristieFrame frame) {
    if (!frame.isError || frame.isAsyncNotification) return false;
    if (RegExp(r'^ERR0*(?:116|11|12)$').hasMatch(frame.code)) return true;
    final combined = '${frame.code} ${frame.payload}'.toLowerCase();
    return combined.contains('login') ||
        combined.contains('auth') ||
        combined.contains('password') ||
        combined.contains('access') ||
        combined.contains('permission') ||
        combined.contains('denied') ||
        combined.contains('uid');
  }

  /// Parses `(PWR!0|1|10|11)` into [PowerStatus].
  static PowerStatus? parsePower(ChristieFrame? frame) {
    if (frame == null || frame.isError) return null;
    return switch (frame.firstInt) {
      0 => PowerStatus.standby,
      1 => PowerStatus.on,
      10 => PowerStatus.cooling,
      11 => PowerStatus.turningOn,
      _ => null,
    };
  }

  /// Parses `(SHU!0|1)` into [ShutterStatus] (`0` = open, `1` = closed).
  static ShutterStatus? parseShutter(ChristieFrame? frame) {
    if (frame == null || frame.isError) return null;
    return switch (frame.firstInt) {
      0 => ShutterStatus.open,
      1 => ShutterStatus.closed,
      _ => null,
    };
  }

  /// Parses `(OSD!0|1)` or `(LCB+LOCK!0|1)` into a boolean.
  static bool? parseBool(ChristieFrame? frame) {
    if (frame == null || frame.isError) return null;
    final i = frame.firstInt;
    if (i == 0) return false;
    if (i == 1) return true;
    final raw = frame.tokens.firstOrNull?.toLowerCase();
    if (raw == 'true' || raw == 'on') return true;
    if (raw == 'false' || raw == 'off') return false;
    return null;
  }

  /// True when a `?L` reply is the TruLife+ list terminator (`L111 "--END--"`).
  static bool isListEnd(ChristieFrame frame) {
    if (frame.isError || frame.tokens.isEmpty) return false;
    return frame.tokens.first.toUpperCase() == 'L111' ||
        (frame.tokens.length >= 2 && frame.tokens[1] == '--END--');
  }

  /// Parses a `?L` list reply frame into a [ChristieOption].
  ///
  /// Handles documented Christie serial list formats:
  /// - TruLife+ 4-field format: `(SIN!L001 001 00001 "One-Port HDMI0")`
  ///   (list line marker, enabled `001`/`000`, option id, label) and skips
  ///   the terminator `(SIN!L111 "--END--")`.
  /// - TruLife 3-field format: `(SIN!L001 001 "One-Port DVI0")` or
  ///   `(SIN!L001 00600 "One-Port HDMI0")` (line marker, enabled/id, label).
  /// - Legacy 2-field format: `(SIN!L001 "One-Port HDMI0")` / `(ITP!001 "Grid")`.
  static ChristieOption? parseListOption(ChristieFrame frame) {
    if (frame.isError || frame.tokens.isEmpty || isListEnd(frame)) return null;

    final isLineMarker = RegExp(
      r'^L\d+$',
      caseSensitive: false,
    ).hasMatch(frame.tokens[0]);

    // TruLife+ 4-token format: L001 <enabled:001|000> <id:00001> "<label>"
    if (frame.tokens.length >= 4 && isLineMarker) {
      final enabledFlag = int.tryParse(frame.tokens[1]);
      final idx = int.tryParse(frame.tokens[2]);
      if (enabledFlag != null && idx != null) {
        final label = frame.tokens[3].trim();
        return ChristieOption(
          index: idx,
          label: label.isEmpty ? '$idx' : label,
          enabled: enabledFlag != 0,
        );
      }
    }

    // TruLife 3-token format: L001 <enabled|id> "<label>"
    if (frame.tokens.length == 3 && isLineMarker) {
      final lineNum = int.tryParse(frame.tokens[0].substring(1));
      final second = int.tryParse(frame.tokens[1]);
      final label = frame.tokens[2].trim();
      if (lineNum != null && second != null && label.isNotEmpty) {
        final treatSecondAsFlag = second == 0 || second == 1;
        return ChristieOption(
          index: treatSecondAsFlag ? lineNum : second,
          label: label,
          enabled: treatSecondAsFlag ? second != 0 : true,
        );
      }
    }

    // Legacy 2-token format: L001 "<label>" or 001 "<label>"
    final rawIdx = frame.tokens.first;
    final idxMatch = RegExp(
      r'^L?(\d+)$',
      caseSensitive: false,
    ).firstMatch(rawIdx);
    if (idxMatch == null) return null;
    final idx = int.parse(idxMatch.group(1)!);
    final label = frame.tokens.length >= 2 ? frame.tokens[1].trim() : '$idx';
    return ChristieOption(index: idx, label: label.isEmpty ? '$idx' : label);
  }

  /// Parses a TruLife+ `(CODE?M)` min/max reply such as `(ZOM!M-1022 1040)` or
  /// `(LAS+POWR!M0 1000)`. Returns null if the reply only carries one number.
  static ({num min, num max})? parseMinMax(ChristieFrame? frame) {
    if (frame == null || frame.isError || frame.tokens.length < 2) return null;
    final first = frame.tokens[0];
    final minToken = first.startsWith('M') || first.startsWith('m')
        ? first.substring(1)
        : first;
    if (minToken.isEmpty && frame.tokens.length >= 3) {
      final minVal = num.tryParse(frame.tokens[1]);
      final maxVal = num.tryParse(frame.tokens[2]);
      if (minVal != null && maxVal != null) return (min: minVal, max: maxVal);
      return null;
    }
    final minVal = num.tryParse(minToken);
    final maxVal = num.tryParse(frame.tokens[1]);
    if (minVal == null || maxVal == null) return null;
    return (min: minVal, max: maxVal);
  }

  /// Parses a TruLife+ `(CODE?E)` enabled reply: `E000` = enabled (`true`),
  /// `E001` = disabled (`false`).
  static bool? parseEnabled(ChristieFrame? frame) {
    if (frame == null || frame.isError || frame.tokens.isEmpty) return null;
    final match = RegExp(
      r'^E(\d+)$',
      caseSensitive: false,
    ).firstMatch(frame.tokens.first);
    if (match == null) return null;
    return int.parse(match.group(1)!) == 0;
  }

  /// Parses an `(SST+<GROUP>!...)` frame into a [ChristieStatusEntry].
  ///
  /// Handles both documented Christie wire formats:
  /// - TruLife/Boxer/Griffyn: `(SST+SYST!000 000 "668:51" "Projector Hours")`
  ///   (index, condition `000`/`001`/`002`, value, optional description)
  /// - Legacy J/M/E series: `(SST+SYST!000 "668:51" "Projector Hours")`
  ///   (index, value, optional description — condition defaults to `0`)
  static ChristieStatusEntry? parseStatusEntry(ChristieFrame frame) {
    if (frame.isError || !frame.code.startsWith('SST+')) return null;
    final group = frame.code.substring(4);
    if (group.isEmpty || frame.tokens.length < 2) return null;

    final idx = int.tryParse(frame.tokens[0]);
    if (idx == null) return null;

    // Check whether the 2nd token is a bare 1-3 digit condition code (000/001/002)
    // followed by a value token.
    final secondIsCondition =
        frame.tokens.length >= 3 &&
        RegExp(r'^0{0,2}[0-2]$').hasMatch(frame.tokens[1]) &&
        !frame.payload.trimLeft().startsWith('${frame.tokens[0]} "');

    final int condition;
    final String value;
    final String description;
    if (secondIsCondition) {
      condition = int.parse(frame.tokens[1]);
      value = frame.tokens[2].trim();
      description = frame.tokens.length >= 4 ? frame.tokens[3].trim() : '';
    } else {
      condition = 0;
      value = frame.tokens[1].trim();
      description = frame.tokens.length >= 3 ? frame.tokens[2].trim() : '';
    }

    return ChristieStatusEntry(
      group: group,
      index: idx,
      condition: condition,
      value: value,
      description: description,
    );
  }

  static String? parseThrowRatio(String? raw) =>
      domain_throw_ratio.parseThrowRatio(raw);

  /// Parses an `(SST+SIGN?)` group of entries into a normalized signal string
  /// (`'1920x1080 60.0Hz'`, `'NO SIGNAL'`, or `'SIGNAL UNKNOWN'`).
  static String parseSignal(List<ChristieStatusEntry> entries) {
    if (entries.isEmpty) return 'SIGNAL UNKNOWN';
    final byIndex = {for (final e in entries) e.index: e};

    // Look for resolution (e.g. `1920x1080`, `3840x2160`) and vertical refresh
    // (`60.0Hz`, `59.94 Hz`) using indices first, then pattern matching across
    // values (completely independent of localized descriptions!).
    String? resolution;
    String? vFreq;
    var sawNoSignal = false;

    final resPattern = RegExp(r'\b(\d{3,4}\s*[x×]\s*\d{3,4})\b');
    final hzPattern = RegExp(
      r'\b(\d+(?:[.,]\d+)?\s*Hz)\b',
      caseSensitive: false,
    );
    final zeroHzPattern = RegExp(r'^0+(?:[.,]0+)?\s*Hz$', caseSensitive: false);

    bool isNoSignalValue(String v) {
      final lower = v.toLowerCase();
      return lower.contains('no signal') ||
          lower.contains('нет сигнала') ||
          v == '0x0' ||
          lower == 'n/a' ||
          lower == 'неприменимо' ||
          v == '-';
    }

    // Index 0 is standard Resolution in SST+SIGN; index 3 is Vertical Frequency.
    final idx0 = byIndex[0]?.value.trim() ?? '';
    if (idx0.isNotEmpty) {
      if (isNoSignalValue(idx0)) {
        sawNoSignal = true;
      } else if (resPattern.firstMatch(idx0) case final m?) {
        resolution = m.group(1)!.replaceAll(RegExp(r'\s+'), '');
      }
    }
    final idx3 = byIndex[3]?.value.trim() ?? '';
    if (idx3.isNotEmpty && !zeroHzPattern.hasMatch(idx3)) {
      if (hzPattern.firstMatch(idx3) case final m?) {
        vFreq = m.group(1)!.replaceAll(RegExp(r'\s+'), '');
      }
    }

    // Scan remaining entries for TruLife+/multi-port SST+SIGN layouts where
    // resolution or "No Signal" sits under port-specific indices (e.g. 5001+).
    if (resolution == null) {
      for (final e in entries) {
        final v = e.value.trim();
        if (v.isEmpty) continue;
        if (isNoSignalValue(v)) {
          sawNoSignal = true;
          continue;
        }
        if (resPattern.firstMatch(v) case final m?) {
          resolution = m.group(1)!.replaceAll(RegExp(r'\s+'), '');
          if (vFreq == null) {
            if (hzPattern.firstMatch(v) case final hm?) {
              if (!zeroHzPattern.hasMatch(hm.group(1)!)) {
                vFreq = hm.group(1)!.replaceAll(RegExp(r'\s+'), '');
              }
            }
          }
          break;
        }
      }
    }
    if (resolution != null && vFreq == null) {
      for (final e in entries) {
        final v = e.value.trim();
        if (hzPattern.firstMatch(v) case final m?) {
          final hz = m.group(1)!.replaceAll(RegExp(r'\s+'), '');
          // Skip horizontal frequency (kHz) and 0.0Hz.
          if (!v.toLowerCase().contains('khz') && !zeroHzPattern.hasMatch(hz)) {
            vFreq = hz;
            break;
          }
        }
      }
    }

    if (resolution != null) {
      return vFreq != null ? '$resolution $vFreq' : resolution;
    }
    if (sawNoSignal) return 'NO SIGNAL';
    return 'SIGNAL UNKNOWN';
  }

  /// Builds a complete language-independent [ProjectorTelemetry] snapshot from
  /// Christie TCP 3002 query responses.
  static ProjectorTelemetry buildTelemetry({
    required PowerStatus powerStatus,
    required ShutterStatus shutterStatus,
    required bool shutterKnown,
    required ConnectionStatus connectionStatus,
    required String input,
    required List<ChristieStatusEntry> conf,
    required List<ChristieStatusEntry> syst,
    required List<ChristieStatusEntry> temp,
    required List<ChristieStatusEntry> sign,
    required List<ChristieStatusEntry> alrm,
  }) {
    String? byIdx(List<ChristieStatusEntry> items, List<int> indices) {
      final map = {for (final e in items) e.index: e};
      for (final idx in indices) {
        final v = map[idx]?.value.trim() ?? '';
        if (v.isNotEmpty && v != '-' && v != 'N/A') return v;
      }
      return null;
    }

    String? findThrowRatio() {
      final direct = parseThrowRatio(byIdx(syst, const [29]));
      if (direct != null) return direct;
      final combined = [...syst, ...conf];
      for (final entry in combined) {
        final desc = entry.description.toLowerCase();
        if (desc.contains('lens') ||
            desc.contains('throw') ||
            desc.contains('объектив') ||
            desc.contains('проекц')) {
          final parsed = parseThrowRatio(entry.value);
          if (parsed != null) return parsed;
        }
      }
      for (final entry in combined) {
        final parsed = parseThrowRatio(entry.value);
        if (parsed != null) return parsed;
      }
      return null;
    }

    final model = byIdx(conf, const [0]);
    final serial = byIdx(conf, const [1]) ?? '-';
    final runtime = byIdx(syst, const [0]) ?? '-';
    final acVoltage = byIdx(syst, const [27]) ?? '-';
    final throwRatio =
        (connectionStatus == ConnectionStatus.connected ||
            connectionStatus == ConnectionStatus.unprotected)
        ? findThrowRatio()
        : null;
    final intakeTemp = byIdx(temp, const [2, 1]) ?? '-';
    final exhaustTemp = byIdx(temp, const [3]) ?? '-';

    final signal = connectionStatus != ConnectionStatus.connected
        ? 'SIGNAL UNKNOWN'
        : powerStatus == PowerStatus.standby ||
              powerStatus == PowerStatus.cooling
        ? 'NO SIGNAL'
        : parseSignal(sign);

    final faults = <String>{};
    final seenLabels = <String>{};
    for (final entry in [...temp, ...syst, ...alrm]) {
      if (entry.condition > 0) {
        final level = entry.condition == 1 ? 'WARNING' : 'ERROR';
        final label = entry.description.isNotEmpty
            ? entry.description
            : '${entry.group}#${entry.index}';
        if (!seenLabels.add('$level:$label')) continue;
        final prefix = entry.group == 'TEMP' ? 'Temperature · ' : '';
        faults.add('$level: $prefix$label');
      }
    }
    final sortedFaults = faults.toList()..sort();

    return ProjectorTelemetry(
      modelName: model,
      serialNumber: serial,
      connectionStatus: connectionStatus,
      powerStatus: powerStatus,
      shutterStatus: shutterStatus,
      shutterKnown: shutterKnown,
      input: input.isEmpty ? '-' : input,
      signal: signal,
      runtime: runtime,
      intakeTemp: intakeTemp,
      exhaustTemp: exhaustTemp,
      acVoltage: acVoltage,
      lensThrowRatio: throwRatio,
      errors: sortedFaults.isNotEmpty
          ? sortedFaults.join('; ')
          : (alrm.isNotEmpty || syst.isNotEmpty || temp.isNotEmpty)
          ? 'NO ERRORS'
          : '-',
    );
  }
}
