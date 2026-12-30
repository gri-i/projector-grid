import '../../domain/lens_throw_ratio.dart';
import '../../domain/projector_node.dart';
import '../../domain/projector_telemetry.dart';

/// Session-local cache: snapshots replace a group; deltas merge only that item.
class ChristieTelemetryState {
  PowerStatus power = PowerStatus.unknown;
  ShutterStatus shutter = ShutterStatus.closed;
  bool _shutterKnown = false;
  final Map<int, String> _inputs = {};
  int? _selectedInput;
  List<Map> _video = [];
  final Map<String, Map<Object, Map>> _groups = {};
  final Map<String, Map> _summaries = {};
  List<Map> _alarms = [];
  bool _healthKnown = false;

  void invalidateVideo() => _video = [];

  static List<Map> _maps(Object? value) =>
      value is List ? value.whereType<Map>().toList() : [];

  void apply(Map notification) {
    final params = notification['params'];
    switch (notification['method']) {
      case 'control:notify':
        if (params is! Map) return;
        final value = params['value'];
        switch (params['code']) {
          case 'PWR':
            power = switch (value) {
              0 => PowerStatus.standby,
              1 => PowerStatus.on,
              10 => PowerStatus.cooling,
              11 => PowerStatus.turningOn,
              _ => PowerStatus.unknown,
            };
          case 'SHU':
            if (value == 0 || value == 1) {
              _shutterKnown = true;
              shutter = value == 0 ? ShutterStatus.open : ShutterStatus.closed;
            }
          case 'SIN':
            if (params['list'] is List) {
              _inputs.clear();
              for (final item in _maps(params['list'])) {
                if (item['idx'] is int) {
                  _inputs[item['idx'] as int] =
                      '${item['text'] ?? item['idx']}';
                }
              }
            }
            if (value is int) _selectedInput = value;
        }
      case 'video:notifyInputInfo':
        if (params is List) _video = _maps(params);
      case 'status:notifyItems':
      case 'status:notify':
        final items = _maps(params);
        if (notification['method'] == 'status:notifyItems') {
          for (final group
              in items
                  .map((item) => item['group'])
                  .whereType<String>()
                  .toSet()) {
            _groups[group] = {};
          }
        }
        for (final item in items) {
          final group = item['group'];
          final idx = item['idx'];
          if (group is String && idx is int) {
            final cache = _groups.putIfAbsent(group, () => {});
            cache[idx] = {...?cache[idx], ...item};
          }
        }
      case 'status:notifyAlarms':
        final raw = params is Map
            ? params['items'] ?? params['alarms']
            : params;
        if (raw is List) {
          _alarms = _maps(raw);
          _healthKnown = true;
        }
      case 'status:notifyGroupSummary':
        final items = params is Map
            ? (params['statusGroupList'] is List
                  ? _maps(params['statusGroupList'])
                  : [params])
            : _maps(params);
        for (final item in items) {
          if (item['group'] is String && item['status'] is int) {
            _summaries[item['group'] as String] = item;
            _healthKnown = true;
          }
        }
    }
  }

  static String? _parseThrowRatio(Object? raw) =>
      raw is String ? parseThrowRatio(raw) : null;

  ProjectorTelemetry snapshot({
    ConnectionStatus connectionStatus = ConnectionStatus.connected,
  }) {
    String fieldByIdxOrText(
      String group,
      List<int> indices,
      bool Function(String) matches,
    ) {
      final groupItems = _groups[group];
      if (groupItems != null) {
        for (final idx in indices) {
          final raw = groupItems[idx]?['value'];
          final text = raw == null ? '' : '$raw'.trim();
          if (text.isNotEmpty && text != '-' && text != 'N/A') {
            return text;
          }
        }
        for (final item in groupItems.values) {
          if (matches('${item['desc'] ?? ''}'.toLowerCase())) {
            final raw = item['value'];
            final text = raw == null ? '' : '$raw'.trim();
            return text.isEmpty ? '-' : text;
          }
        }
      }
      return '-';
    }

    // SIN is authoritative during input changes; active can lag behind it.
    final active = _selectedInput == null
        ? _video.where((item) => item['active'] == true).firstOrNull
        : _video
              .where(
                (item) =>
                    item['idx'] == _selectedInput ||
                    (item['idx'] == null &&
                        item['active'] == true &&
                        item['name'] == _inputs[_selectedInput]),
              )
              .firstOrNull;
    final parts = _maps(active?['subImages']);
    final present = parts.where((item) => item['present'] == true).length;
    final missing = parts.where((item) => item['present'] == false).length;
    final String signal;
    if (connectionStatus != ConnectionStatus.connected || active == null) {
      signal = 'SIGNAL UNKNOWN';
    } else if (active['imageType'] == 3 ||
        (parts.isNotEmpty && missing == parts.length)) {
      signal = 'NO SIGNAL';
    } else if (missing > 0 && present > 0) {
      signal = 'PARTIAL SIGNAL ($present/${parts.length})';
    } else if (parts.isNotEmpty && present == parts.length) {
      signal = '${active['res'] ?? 'SIGNAL'} ${active['vFreq'] ?? ''}'.trim();
    } else {
      signal = 'SIGNAL UNKNOWN';
    }
    final faults = <String>{};
    for (final item in [
      ..._summaries.values,
      ..._alarms,
      ...?_groups['TEMP']?.values,
    ]) {
      final severity = item['status'];
      if (severity is int && severity > 0) {
        // Deliberately exclude changing numeric values from the fault identity.
        faults.add(
          '${severity == 1 ? 'WARNING' : 'ERROR'}: ${item['group'] == 'TEMP' ? 'Temperature · ' : ''}${item['desc'] ?? item['name'] ?? item['group']}',
        );
      }
    }
    final sortedFaults = faults.toList()..sort();
    // CONF item 0 is the projector model in the Christie web API. Using the
    // stable item index also works when descriptions are localized.
    final rawModel = _groups['CONF']?[0]?['value'];
    final model = rawModel is String ? rawModel.trim() : '';
    String? findThrowRatio() {
      final direct = _parseThrowRatio(_groups['SYST']?[29]?['value']);
      if (direct != null) return direct;
      final items = [...?_groups['SYST']?.values, ...?_groups['CONF']?.values];
      for (final item in items) {
        final desc = '${item['desc'] ?? item['name'] ?? ''}'.toLowerCase();
        if (desc.contains('lens') ||
            desc.contains('throw') ||
            desc.contains('объектив') ||
            desc.contains('проекц')) {
          final parsed = _parseThrowRatio(item['value']);
          if (parsed != null) return parsed;
        }
      }
      for (final item in items) {
        final parsed = _parseThrowRatio(item['value']);
        if (parsed != null) return parsed;
      }
      return null;
    }

    final throwRatio =
        (connectionStatus == ConnectionStatus.connected ||
            connectionStatus == ConnectionStatus.unprotected)
        ? findThrowRatio()
        : null;
    return ProjectorTelemetry(
      modelName: model.isNotEmpty && model != '-' && model != 'N/A'
          ? model
          : null,
      connectionStatus: connectionStatus,
      lensThrowRatio: throwRatio,
      powerStatus: power,
      shutterStatus: shutter,
      shutterKnown: _shutterKnown,
      input:
          _inputs[_selectedInput] ??
          active?['name']?.toString() ??
          _selectedInput?.toString() ??
          '-',
      signal: signal,
      // Use stable numeric status indices verified on Christie firmware first
      // so telemetry works in any projector UI language; keep EN/RU text
      // fallback for models whose status tables use different indices.
      runtime: fieldByIdxOrText('SYST', const [
        0,
      ], (s) => s == 'projector hours' || s == 'часы работы проектора'),
      intakeTemp: fieldByIdxOrText('TEMP', const [
        2,
      ], (s) => s.contains('air intake') || s.contains('на входе воздуха')),
      exhaustTemp: fieldByIdxOrText(
        'TEMP',
        const [],
        (s) => s.contains('exhaust') || s.contains('на выходе воздуха'),
      ),
      acVoltage: fieldByIdxOrText(
        'SYST',
        const [27],
        (s) =>
            (s.contains('power supply') && s.contains('inlet voltage')) ||
            (s.contains('источник') && s.contains('входное напряжение')),
      ),
      errors: sortedFaults.isNotEmpty
          ? sortedFaults.join('; ')
          : _healthKnown
          ? 'NO ERRORS'
          : '-',
    );
  }
}
