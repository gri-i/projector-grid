/// Signal presence state of a single Christie projector input port/channel.
enum ChristieInputSignalState {
  /// All links/cables for this input have an active locked signal.
  locked,

  /// Multi-port input (2-Port / 4-Port) where only some cables have signal.
  partial,

  /// No signal detected on this input.
  noSignal,

  /// Live signal presence has not been queried via TCP 3003 `video:*` yet.
  unknown,
}

/// Snapshot of one installed Christie input channel combining:
/// - TCP 3003 `video:getInputInfo` / `video:notifyInputInfo` (signal presence,
///   per-cable `subImages[].present`, resolution, refresh rate, card slot,
///   port count, and connector type)
/// - TCP 3002 `(SIN?L)` (enabled state & authoritative active selection)
class ChristieInputInfo {
  const ChristieInputInfo({
    required this.idx,
    required this.rawName,
    this.signalType = '',
    this.portCount = 1,
    this.slot,
    this.active = false,
    this.enabled = true,
    this.resolution = '',
    this.vFreq = '',
    this.presentLinks = 0,
    this.totalLinks = 0,
    this.signalState = ChristieInputSignalState.unknown,
  });

  final int idx;
  final String rawName;
  final String signalType;
  final int portCount;
  final int? slot;
  final bool active;
  final bool enabled;
  final String resolution;
  final String vFreq;
  final int presentLinks;
  final int totalLinks;
  final ChristieInputSignalState signalState;

  bool get hasSignal =>
      signalState == ChristieInputSignalState.locked ||
      signalState == ChristieInputSignalState.partial;

  /// Clean, operator-friendly hardware port name using connector type (e.g.
  /// `HDMI 0`, `DVI 1`, `SDI 3`, `DP 0`, `SDI (4-Port)`) — never bare numeric
  /// indices like `"001"` when a connector type is known.
  String get hardwareLabel =>
      formatHardwareLabel(rawName, signalType: signalType, portCount: portCount);

  /// Short connector type badge (`HDMI`, `DVI`, `DP`, `SDI`, `HDBaseT`,
  /// `SDVoE`, `Link`, prefixed with `2×` / `4×` for multi-port inputs).
  String get connectorBadge {
    final base = resolveConnectorType(rawName, signalType: signalType);
    if (base.isEmpty) return portCount > 1 ? '${portCount}P' : '';
    return portCount > 1 ? '$portCount× $base' : base;
  }

  /// Short port-count tag such as `"1P"`, `"2P"`, `"4P"`.
  String get portBadge => '${portCount.clamp(1, 4)}P';

  /// Card slot badge when the port sits on an expansion card (`slot > 0`).
  String? get slotBadge => (slot != null && slot! > 0) ? 'Slot $slot' : null;

  /// Concise live signal readout for the input row.
  String get signalSummary {
    switch (signalState) {
      case ChristieInputSignalState.locked:
        final res = (resolution.isNotEmpty && resolution != '0x0')
            ? resolution
            : 'Signal';
        final hz = _cleanFreq(vFreq);
        return hz.isNotEmpty ? '$res · $hz' : res;
      case ChristieInputSignalState.partial:
        final res = (resolution.isNotEmpty && resolution != '0x0')
            ? ' · $resolution'
            : '';
        return 'Partial ($presentLinks/$totalLinks)$res';
      case ChristieInputSignalState.noSignal:
        return 'No signal';
      case ChristieInputSignalState.unknown:
        return '—';
    }
  }

  static String _cleanFreq(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed == '0Hz' ||
        trimmed == '0.0Hz' ||
        trimmed == '0.00Hz') {
      return '';
    }
    final m = RegExp(r'^(\d+(?:\.\d+)?)\s*Hz$', caseSensitive: false)
        .firstMatch(trimmed);
    if (m != null) {
      final v = double.tryParse(m[1]!);
      if (v != null && v > 0) {
        final rounded = (v - v.roundToDouble()).abs() < 0.05
            ? '${v.round()}'
            : v.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
        return '$rounded Hz';
      }
    }
    return trimmed;
  }

  static bool isNumericOnlyLabel(String raw) => RegExp(
    r'^(?:(?:one|two|four)-port\s+)?(?:input\s*|channel\s*|ch\s*)?\d+$',
    caseSensitive: false,
  ).hasMatch(raw.trim());

  /// Resolves a concise connector type (`HDMI`, `DVI`, `DP`, `SDI`, `HDBaseT`,
  /// `SDVoE`, `Link`, `VGA`) from Christie's `signalTypeStr` or raw input name.
  static String resolveConnectorType(String rawName, {String signalType = ''}) {
    String? detect(String source) {
      final upper = source.toUpperCase();
      if (upper.isEmpty) return null;
      if (upper.contains('HDBASET') || upper.contains('HDBT')) return 'HDBaseT';
      if (upper.contains('SDVOE')) return 'SDVoE';
      if (upper.contains('CHRISTIE LINK') || upper.contains('LINK')) {
        return 'Link';
      }
      if (upper.contains('HDMI')) return 'HDMI';
      if (upper.contains('DVI')) return 'DVI';
      if (upper.contains('DISPLAYPORT') ||
          RegExp(r'(^|[^A-Z])DP(\d|$|[^A-Z])').hasMatch(upper)) {
        return 'DP';
      }
      if (upper.contains('12G-SDI') || upper.contains('12GSDI')) return '12G-SDI';
      if (upper.contains('3G-SDI') || upper.contains('3GSDI')) return '3G-SDI';
      if (upper.contains('SDI')) return 'SDI';
      if (upper.contains('VGA') || upper.contains('RGBHV')) return 'VGA';
      if (upper.contains('TWINAX') || upper.contains('FIBER')) return 'Fiber';
      return null;
    }

    return detect(signalType) ?? detect(rawName) ?? '';
  }

  /// Formats Christie's raw input name according to connector type & port count.
  static String formatHardwareLabel(
    String raw, {
    String signalType = '',
    int portCount = 1,
  }) {
    var s = raw.trim();
    final connector = resolveConnectorType(s, signalType: signalType);
    if (s.isEmpty) return connector.isNotEmpty ? connector : 'Input';

    var multiSuffix = '';
    if (s.startsWith('One-Port ')) {
      s = s.substring('One-Port '.length);
    } else if (s.startsWith('Two-Port ')) {
      s = s.substring('Two-Port '.length);
      multiSuffix = ' (2-Port)';
    } else if (s.startsWith('Four-Port ')) {
      s = s.substring('Four-Port '.length);
      multiSuffix = ' (4-Port)';
    } else if (portCount == 2 && !s.toLowerCase().contains('2-port')) {
      multiSuffix = ' (2-Port)';
    } else if (portCount == 4 && !s.toLowerCase().contains('4-port')) {
      multiSuffix = ' (4-Port)';
    }

    // If firmware sent only a numeric label (e.g. "001", "1", "Input 2") and we
    // know the connector type from video:getInputInfo, replace with connector!
    if (isNumericOnlyLabel(s) && connector.isNotEmpty) {
      final numMatch = RegExp(r'(\d+)$').firstMatch(s);
      final portNum = numMatch != null ? int.tryParse(numMatch[1]!) : null;
      return portNum != null
          ? '$connector $portNum$multiSuffix'
          : '$connector$multiSuffix';
    }

    // Clean brackets like "[HDBaseT]" or "Christie Link [A]"
    s = s.replaceAll('[', '').replaceAll(']', '').trim();
    s = s.replaceAll('VOM-', 'VOM ');

    // Insert a space before trailing port number: "HDMI0" -> "HDMI 0", "DVI1" -> "DVI 1"
    s = s.replaceFirstMapped(
      RegExp(r'^(HDMI|DVI|DP|SDI|VGA|VOM HDMI|VOM DP)(\d+)$'),
      (m) => '${m[1]} ${m[2]}',
    );

    return '$s$multiSuffix'.trim();
  }

  static int inferPortCount(String rawName, {int? portConfig, int subCount = 0}) {
    if (subCount > 0) return subCount;
    if (portConfig != null && portConfig > 0) return portConfig;
    final lower = rawName.toLowerCase();
    if (lower.startsWith('four-port') || lower.contains('quad')) return 4;
    if (lower.startsWith('two-port') || lower.contains('dual')) return 2;
    return 1;
  }

  /// Parses the array returned by Christie TCP 3003 `video:getInputInfo` or
  /// pushed via `video:notifyInputInfo`.
  static List<ChristieInputInfo> parseVideoInputList(Object? raw) {
    if (raw is! List) return const [];
    final out = <ChristieInputInfo>[];
    for (final entry in raw.whereType<Map>()) {
      final idx = entry['idx'];
      if (idx is! int) continue;
      final name = entry['name']?.toString().trim() ?? 'Input $idx';
      final sigType = entry['signalTypeStr']?.toString().trim() ?? '';
      final portCfg = (entry['portConfig'] as num?)?.toInt();
      final active = entry['active'] == true;
      final imageType = (entry['imageType'] as num?)?.toInt();
      final res = entry['res']?.toString().trim() ?? '';
      final vFreq = entry['vFreq']?.toString().trim() ?? '';

      final subs = (entry['subImages'] as List? ?? []).whereType<Map>().toList();
      final totalLinks = subs.length;
      final presentLinks = subs.where((s) => s['present'] == true).length;
      final missingLinks = subs.where((s) => s['present'] == false).length;
      final slot = subs.isNotEmpty
          ? (subs.first['slot'] as num?)?.toInt()
          : null;

      final ChristieInputSignalState state;
      if (imageType == 3 || (totalLinks > 0 && missingLinks == totalLinks)) {
        state = ChristieInputSignalState.noSignal;
      } else if (presentLinks > 0 && missingLinks > 0) {
        state = ChristieInputSignalState.partial;
      } else if (totalLinks > 0 && presentLinks == totalLinks) {
        state = ChristieInputSignalState.locked;
      } else if (res.isNotEmpty && res != '0x0') {
        state = ChristieInputSignalState.locked;
      } else {
        state = ChristieInputSignalState.noSignal;
      }

      out.add(
        ChristieInputInfo(
          idx: idx,
          rawName: name,
          signalType: sigType,
          portCount: inferPortCount(name, portConfig: portCfg, subCount: totalLinks),
          slot: slot,
          active: active,
          resolution: res,
          vFreq: vFreq,
          presentLinks: presentLinks,
          totalLinks: totalLinks,
          signalState: state,
        ),
      );
    }
    return out;
  }

  /// Merges live TCP 3003 `video:getInputInfo` records with TCP 3002 `(SIN?L)`
  /// options so every installed input appears in authoritative firmware order,
  /// with active status and live signal state preserved.
  static List<ChristieInputInfo> mergeWithSinOptions(
    List<ChristieInputInfo> videoInputs,
    List<Map> sinOptions, {
    int? activeIdx,
  }) {
    if (sinOptions.isEmpty) {
      if (activeIdx == null) return videoInputs;
      return [
        for (final v in videoInputs)
          ChristieInputInfo(
            idx: v.idx,
            rawName: v.rawName,
            signalType: v.signalType,
            portCount: v.portCount,
            slot: v.slot,
            active: v.idx == activeIdx,
            enabled: v.enabled,
            resolution: v.resolution,
            vFreq: v.vFreq,
            presentLinks: v.presentLinks,
            totalLinks: v.totalLinks,
            signalState: v.signalState,
          ),
      ];
    }

    final byIdx = {for (final v in videoInputs) v.idx: v};
    final byName = {for (final v in videoInputs) v.rawName: v};
    final merged = <ChristieInputInfo>[];
    final seen = <int>{};

    for (final opt in sinOptions) {
      final idx = opt['idx'];
      if (idx is! int || !seen.add(idx)) continue;
      final label = opt['text']?.toString().trim() ?? 'Input $idx';
      final enabled = opt['enabled'] != false;
      final match = byIdx[idx] ?? byName[label];
      final isActive = activeIdx != null ? idx == activeIdx : (match?.active ?? false);
      if (match != null) {
        final bestRawName =
            (label.isEmpty || isNumericOnlyLabel(label)) &&
                match.rawName.isNotEmpty &&
                !isNumericOnlyLabel(match.rawName)
            ? match.rawName
            : (label.isNotEmpty ? label : match.rawName);
        merged.add(
          ChristieInputInfo(
            idx: idx,
            rawName: bestRawName,
            signalType: match.signalType,
            portCount: match.portCount,
            slot: match.slot,
            active: isActive,
            enabled: enabled,
            resolution: match.resolution,
            vFreq: match.vFreq,
            presentLinks: match.presentLinks,
            totalLinks: match.totalLinks,
            signalState: match.signalState,
          ),
        );
      } else {
        merged.add(
          ChristieInputInfo(
            idx: idx,
            rawName: label,
            portCount: inferPortCount(label),
            active: isActive,
            enabled: enabled,
            signalState: ChristieInputSignalState.unknown,
          ),
        );
      }
    }
    return merged;
  }
}
