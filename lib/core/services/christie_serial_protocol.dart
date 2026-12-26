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
  /// double-quoted strings safely) and returns the parsed frames plus any
  /// incomplete trailing remainder.
  static ({List<ChristieFrame> frames, String remainder}) extractFrames(
    String buffer,
  ) {
    final frames = <ChristieFrame>[];
    var inQuotes = false;
    var depth = 0;
    var start = -1;

    for (var i = 0; i < buffer.length; i++) {
      final ch = buffer[i];
      if (ch == '"' && depth > 0) {
        inQuotes = !inQuotes;
        continue;
      }
      if (inQuotes) continue;
      if (ch == '(') {
        if (depth == 0) start = i;
        depth++;
      } else if (ch == ')' && depth > 0) {
        depth--;
        if (depth == 0 && start >= 0) {
          final raw = buffer.substring(start, i + 1);
          frames.add(parseFrame(raw));
          start = -1;
        }
      }
    }

    final remainder = depth > 0 && start >= 0 ? buffer.substring(start) : '';
    return (frames: frames, remainder: remainder);
  }

  /// Parses a single `(...)` frame into a [ChristieFrame].
  static ChristieFrame parseFrame(String raw) {
    final trimmed = raw.trim();
    final inner = trimmed.startsWith('(') && trimmed.endsWith(')')
        ? trimmed.substring(1, trimmed.length - 1).trim()
        : trimmed;

    // Error frames: `(ERR001 ...)` or `(ERR ...)` or `(CODE!ERR...)`
    final errMatch = RegExp(
      r'^(\d{5}\s+)?(ERR\w*)(.*)$',
      caseSensitive: false,
    ).firstMatch(inner);
    if (errMatch != null) {
      final code = errMatch.group(2)!.toUpperCase();
      final payload = errMatch.group(3)!.trim();
      return ChristieFrame(
        raw: trimmed,
        code: code,
        kind: ChristieFrameKind.error,
        payload: payload,
        tokens: tokenize(payload),
      );
    }

    // Standard reply frame (with optional 5-digit projector ID prefix on RS-232/TCP):
    // `(PWR!001 "On")`, `(SST+CONF!000 000 "Griffyn 4K35-RGB")`, `(SIN!L001 "HDMI 1")`
    final replyMatch = RegExp(
      r'^(?:\d{5}\s+)?([A-Za-z0-9_+]+)!([^]*)$',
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
  /// without their enclosing quotes.
  static List<String> tokenize(String payload) {
    final result = <String>[];
    final buf = StringBuffer();
    var inQuotes = false;
    var hadQuotes = false;

    void flush() {
      if (buf.isNotEmpty || hadQuotes) {
        result.add(buf.toString());
        buf.clear();
        hadQuotes = false;
      }
    }

    for (var i = 0; i < payload.length; i++) {
      final ch = payload[i];
      if (ch == '"') {
        if (inQuotes) {
          inQuotes = false;
          flush();
        } else {
          flush();
          inQuotes = true;
          hadQuotes = true;
        }
      } else if (!inQuotes && (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')) {
        flush();
      } else {
        buf.write(ch);
      }
    }
    flush();
    return result;
  }

  /// True when an error frame indicates authentication / login failure.
  static bool isAuthError(ChristieFrame frame) {
    if (!frame.isError) return false;
    final combined = '${frame.code} ${frame.payload}'.toLowerCase();
    return combined.contains('login') ||
        combined.contains('auth') ||
        combined.contains('password') ||
        combined.contains('access') ||
        combined.contains('permission') ||
        combined.contains('denied') ||
        combined.contains('uid') ||
        combined.contains('err011') ||
        combined.contains('err012');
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

  /// Parses a `?L` list reply frame such as `(SIN!L001 "One-Port HDMI0")` or
  /// `(ITP!001 "Grid")` into a [ChristieOption].
  static ChristieOption? parseListOption(ChristieFrame frame) {
    if (frame.isError || frame.tokens.isEmpty) return null;
    final rawIdx = frame.tokens.first;
    final idxMatch = RegExp(r'^L?(\d+)$', caseSensitive: false).firstMatch(
      rawIdx,
    );
    if (idxMatch == null) return null;
    final idx = int.parse(idxMatch.group(1)!);
    final label = frame.tokens.length >= 2
        ? frame.tokens[1].trim()
        : '$idx';
    return ChristieOption(index: idx, label: label.isEmpty ? '$idx' : label);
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

  static final _throwRatioPattern = RegExp(
    r'^([0-9]+(?:[.,][0-9]+)?)(?:\s*:\s*1)?\s*[-–—]\s*([0-9]+(?:[.,][0-9]+)?)\s*:\s*1$',
  );

  static String? parseThrowRatio(String? raw) {
    if (raw == null) return null;
    final match = _throwRatioPattern.firstMatch(raw.trim());
    if (match == null) return null;
    final start = match[1]!.replaceAll(',', '.');
    final end = match[2]!.replaceAll(',', '.');
    final lower = double.tryParse(start);
    final upper = double.tryParse(end);
    if (lower == null ||
        upper == null ||
        !upper.isFinite ||
        lower <= 0 ||
        lower >= upper) {
      return null;
    }
    return '$start–$end:1';
  }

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
    final hzPattern = RegExp(r'\b(\d+(?:[.,]\d+)?\s*Hz)\b', caseSensitive: false);
    final zeroHzPattern = RegExp(r'^0+(?:[.,]0+)?\s*Hz$', caseSensitive: false);

    // Index 0 is standard Resolution in SST+SIGN; index 3 is Vertical Frequency.
    final idx0 = byIndex[0]?.value.trim() ?? '';
    if (idx0.isNotEmpty) {
      if (idx0.toLowerCase().contains('no signal') ||
          idx0 == '0x0' ||
          idx0 == 'N/A' ||
          idx0 == '-') {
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
        final lower = v.toLowerCase();
        if (lower.contains('no signal') || v == '0x0') {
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

    final model = byIdx(conf, const [0]);
    final serial = byIdx(conf, const [1]) ?? '-';
    final runtime = byIdx(syst, const [0]) ?? '-';
    final acVoltage = byIdx(syst, const [27]) ?? '-';
    final throwRatio = connectionStatus == ConnectionStatus.connected
        ? parseThrowRatio(byIdx(syst, const [29]))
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
    for (final entry in [...alrm, ...temp, ...syst]) {
      if (entry.condition > 0) {
        final level = entry.condition == 1 ? 'WARNING' : 'ERROR';
        final label = entry.description.isNotEmpty
            ? entry.description
            : '${entry.group}#${entry.index}';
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
