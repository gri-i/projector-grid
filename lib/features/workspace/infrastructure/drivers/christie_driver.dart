import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../../core/services/projector_probe_result.dart';
import '../../domain/projector_command.dart';
import '../../domain/christie_network.dart';
import '../../domain/christie_english.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_node.dart';
import '../../domain/projector_telemetry.dart';
import 'projector_driver.dart';
import 'christie_telemetry.dart';

/// Accept only editable C4J control types with their device-reported bounds.
bool validChristieValue(Map<String, dynamic> control, Object? value) {
  if (control['enabled'] != true || control['access'] != 2) return false;
  final type = control['type'];
  if (type == 500) return value == null;
  if (type == 100) return value is bool;
  if (type is int && type >= 400 && type <= 414) {
    return (control['list'] as List? ?? []).whereType<Map>().any(
      (item) => item['idx'] == value && item['enabled'] != false,
    );
  }
  if (type is int && type >= 200 && type <= 204) {
    return value is num &&
        value.isFinite &&
        control['min'] is num &&
        control['max'] is num &&
        value >= (control['min'] as num) &&
        value <= (control['max'] as num);
  }
  return false;
}

class ChristieDriver implements ProjectorDriver {
  ChristieDriver({this.discoveryOnly = false});

  final bool discoveryOnly;
  final _signalUpdates = StreamController<ChristieSignalUpdate>.broadcast();
  Stream<ChristieSignalUpdate> get signalUpdates => _signalUpdates.stream;
  final Map<String, _ChristieSession> _sessions = {};
  bool _disposed = false;

  void retainNodes(Iterable<ProjectorNode> nodes) {
    final endpoints = {
      for (final n in nodes)
        if (n.brand == brand) n.id: n,
    };
    for (final id in _sessions.keys.toList()) {
      final node = endpoints[id];
      if (node == null || !_sessions[id]!.matches(node)) {
        _sessions.remove(id)?.dispose();
      }
    }
  }

  void dispose() {
    _disposed = true;
    for (final session in _sessions.values) {
      session.dispose();
    }
    _sessions.clear();
    unawaited(_signalUpdates.close());
  }

  _ChristieSession _session(ProjectorNode node) {
    final old = _sessions[node.id];
    if (old != null && old.matches(node)) return old;
    old?.dispose();
    return _sessions[node.id] = _ChristieSession(node, (telemetry) {
      if (!_disposed && _sessions[node.id]?.matches(node) == true) {
        _signalUpdates.add(ChristieSignalUpdate(node, telemetry));
      }
    }, discoveryOnly: discoveryOnly);
  }

  @override
  ProjectorBrand get brand => ProjectorBrand.christie;

  @override
  Future<ProbeResult> probe(ProjectorNode node) async {
    if (_disposed) return ProbeResult.offline;
    final session = _session(node);
    await session.ensureConnected();
    return session.unauthorized
        ? ProbeResult.unauthorized
        : session.online || session.inTransition
        ? ProbeResult.online
        : ProbeResult.offline;
  }

  @override
  Future<ProjectorTelemetry?> poll(ProjectorNode node) async {
    if (_disposed) return null;
    final session = _session(node);
    await session.ensureConnected();
    if (session.unauthorized || (!session.online && !session.inTransition)) {
      return null;
    }
    return session.state.snapshot(
      connectionStatus: session.online
          ? ConnectionStatus.connected
          : ConnectionStatus.reconnecting,
    );
  }

  Future<ProjectorTelemetry?> refreshTelemetry(ProjectorNode node) async {
    if (_disposed) return null;
    final session = _session(node);
    await session.ensureConnected();
    final token = session._sessionToken;
    if (token != null && session._active(token)) {
      try {
        await Future.wait([
          session._readControls(token),
          session._readVideo(token),
        ]);
      } catch (error) {
        if (session._active(token)) session._failed(error, established: true);
      }
    }
    return poll(node);
  }

  @override
  Future<bool> sendCommand(ProjectorNode node, ProjectorCommand command) async {
    if (_disposed) return false;
    if (command == ProjectorCommand.powerOn ||
        command == ProjectorCommand.powerOff) {
      return setControl(
        node,
        'PWR',
        command == ProjectorCommand.powerOn ? 1 : 0,
      );
    }
    final value = switch (command) {
      ProjectorCommand.shutterOpen => 0,
      ProjectorCommand.shutterClose => 1,
      _ => null,
    };
    if (value == null) return false;
    return _session(node).setShutter(value);
  }

  static const keystoneModes = {
    'MMC+KEYH': 'horizontal',
    'MMC+KEYV': 'vertical',
    'MMC+KEY2': '2D',
  };
  static const keystoneCorners = [
    'topLeft',
    'topRight',
    'bottomLeft',
    'bottomRight',
  ];

  Future<Map<String, dynamic>> readKeystone(
    ProjectorNode node,
    String code,
  ) async {
    final mode = keystoneModes[code];
    if (_disposed || node.brand != brand || mode == null) {
      throw StateError('Keystone unavailable');
    }
    return _session(node).readMap('geometry:getKeystone', {'mode': mode});
  }

  Future<bool> setKeystone(
    ProjectorNode node,
    String code,
    Map<String, int> values,
  ) async {
    final mode = keystoneModes[code];
    if (_disposed || node.brand != brand || mode == null) return false;
    final session = _session(node);
    return session._commandQueue = session._commandQueue.then((_) async {
      try {
        final menu = await readMenu(node, 'MMM+GEOM');
        final items = (menu['items'] as List? ?? []).whereType<Map>();
        if (!items.any(
          (item) =>
              item['code'] == code &&
              item['access'] == 2 &&
              item['enabled'] == true,
        )) {
          return false;
        }
        final current = await session.readMap('geometry:getKeystone', {
          'mode': mode,
        });
        final parameters = <String, Object>{'mode': mode};
        bool inRange(int? value, Object? min, Object? max) =>
            value != null &&
            min is num &&
            max is num &&
            value >= min &&
            value <= max;
        if (mode == '2D') {
          final points = <String, Map<String, int>>{};
          for (final corner in keystoneCorners) {
            final point = (current['points'] as Map)[corner] as Map;
            final x = values['${corner}X'], y = values['${corner}Y'];
            if (!inRange(x, point['xMin'], point['xMax']) ||
                !inRange(y, point['yMin'], point['yMax'])) {
              return false;
            }
            points[corner] = {'x': x!, 'y': y!};
          }
          parameters['points'] = points;
        } else {
          final value = values['value'];
          if (!inRange(value, current['min'], current['max'])) return false;
          parameters['value'] = value!;
        }
        return await session._rpc('geometry:setKeystone', parameters) != false;
      } catch (_) {
        return false;
      }
    });
  }

  Future<Map<String, dynamic>> readMenu(ProjectorNode node, String code) async {
    if (_disposed || node.brand != brand) {
      throw StateError('Christie unavailable');
    }
    return englishChristieData(
      await _session(node)
          .readMap('menu:get', {'code': code, 'addListener': false}),
    );
  }

  Future<Map<String, dynamic>> readControl(
    ProjectorNode node,
    String code,
  ) async {
    if (_disposed || node.brand != brand) {
      throw StateError('Christie unavailable');
    }
    final session = _session(node);
    final attributes = await session.readMap('control:getAttributes', {
      'code': code,
    });
    final properties = await session.readMap('control:getProperties', {
      'code': code,
    });
    return englishChristieData({...attributes, ...properties, 'code': code});
  }

  Future<bool> setControl(ProjectorNode node, String code, Object? value) {
    if (_disposed || node.brand != brand) return Future.value(false);
    return _session(node).setControl(code, value);
  }

  Future<List<int>> freeWarpSlots(ProjectorNode node, {bool live = false}) =>
      _warpSession(node).freeWarpSlots(live: live);

  Future<void> applyWarpMap(
    ProjectorNode node,
    ChristieWarpMap map,
    int slot,
    String name, {
    bool live = false,
  }) => _warpSession(node).applyWarpMap(map, slot, name, live: live);

  _ChristieSession _warpSession(ProjectorNode node) {
    if (_disposed || discoveryOnly || node.brand != brand) {
      throw StateError('Christie unavailable.');
    }
    return _session(node);
  }

  Future<ChristieSettingsResult> factoryReset(ProjectorNode node) async {
    if (_disposed || node.brand != brand) {
      return ChristieSettingsResult.rejected;
    }
    return _session(node).settingsAction(reset: true);
  }

  Future<ChristieSettingsResult> changeNetwork(
    ProjectorNode node,
    ChristieNetworkSettings settings,
  ) async {
    if (_disposed || node.brand != brand || settings.error != null) {
      return ChristieSettingsResult.rejected;
    }
    return _session(node).settingsAction(network: settings);
  }

  static const Map<String, List<int>> _legacyTestPatterns = {
    'OTS:00': [0], // Off
    'OTS:01': [3], // White
    'OTS:02': [5], // Black
    'OTS:07': [1, 15], // Cross Hatch -> Grid / Square Grid
    'OTS:70': [15, 1], // Cross Hatch Red -> Square Grid / Grid
    'OTS:71': [15, 1],
    'OTS:72': [15, 1],
    'OTS:73': [15, 1],
    'OTS:74': [15, 1],
    'OTS:75': [15, 1],
    'OTS:08': [9], // Color Bar Vert
    'OTS:51': [10, 9], // Color Bar Horiz / Multi Color
    'OTS:78': [21, 1], // Focus / Boresight
    'OTS:59': [8], // Aspect Frame / Edge Blend
  };

  static const Map<int, String> _christieToLegacyPattern = {
    0: 'OTS:00',
    1: 'OTS:07',
    3: 'OTS:01',
    5: 'OTS:02',
    8: 'OTS:59',
    9: 'OTS:08',
    10: 'OTS:51',
    15: 'OTS:70',
    21: 'OTS:78',
  };

  static final _lensStepPattern = RegExp(
    r'^VXX:LNSI([2-5])=\+00([0-2])0([01])$',
  );
  static final _directChristiePattern = RegExp(
    r'^CHRISTIE:([A-Z0-9+]+)(?:=(.*))?$',
    caseSensitive: false,
  );

  static bool _isSupportedLegacyInput(String cmd) => const {
    'IIS:HD1',
    'IIS:HD2',
    'IIS:DP1',
    'IIS:SD1',
    'IIS:SD2',
    'IIS:DVI',
  }.contains(cmd);

  static bool supportsLegacyCommand(String command) {
    final cmd = command.trim();
    if (projectorCommandFromLegacy(cmd) != null) return true;
    if (cmd == 'OOS:1' || cmd == 'OOS:0') return true;
    if (cmd == 'VXX:LNSI1=+00001') return true;
    if (_lensStepPattern.hasMatch(cmd)) return true;
    if (_legacyTestPatterns.containsKey(cmd)) return true;
    if (_isSupportedLegacyInput(cmd)) return true;
    if (_directChristiePattern.hasMatch(cmd)) return true;
    return false;
  }

  static String? legacyTestPatternFromChristie(Object? value) =>
      value is int ? _christieToLegacyPattern[value] : null;

  Future<({bool wasOpen, String? pattern})?> readAlignmentState(
    ProjectorNode node,
  ) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final session = _session(node);
      final shu = await session.readMap('control:get', {'code': 'SHU'});
      final shuVal = shu['value'];
      if (shuVal != 0 && shuVal != 1) return null;
      String? pattern;
      try {
        final itp = await readControl(node, 'ITP');
        pattern = legacyTestPatternFromChristie(itp['value']);
      } catch (_) {
        pattern = null;
      }
      return (wasOpen: shuVal == 0, pattern: pattern);
    } catch (_) {
      return null;
    }
  }

  Future<bool> _sendLegacyTestPattern(ProjectorNode node, String cmd) async {
    final candidates = _legacyTestPatterns[cmd];
    if (candidates == null) return false;
    try {
      final itp = await readControl(node, 'ITP');
      final list = (itp['list'] as List? ?? []).whereType<Map>().toList();
      for (final idx in candidates) {
        final available = list.any(
          (item) => item['idx'] == idx && item['enabled'] != false,
        );
        if (available) {
          return await setControl(node, 'ITP', idx);
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _sendLegacyInput(ProjectorNode node, String cmd) async {
    final (RegExp family, int index) = switch (cmd) {
      'IIS:HD1' => (RegExp(r'\bhdmi', caseSensitive: false), 0),
      'IIS:HD2' => (RegExp(r'\bhdmi', caseSensitive: false), 1),
      'IIS:DP1' => (RegExp(r'\b(?:dp|display\s*port)', caseSensitive: false), 0),
      'IIS:SD1' => (RegExp(r'\bsdi', caseSensitive: false), 0),
      'IIS:SD2' => (RegExp(r'\bsdi', caseSensitive: false), 1),
      'IIS:DVI' => (RegExp(r'\bdvi', caseSensitive: false), 0),
      _ => (RegExp(r'(?!)'), 0),
    };
    try {
      final sin = await readControl(node, 'SIN');
      final list = (sin['list'] as List? ?? [])
          .whereType<Map>()
          .where((item) => item['enabled'] != false && item['idx'] != null)
          .toList();
      final matches = [
        for (final item in list)
          if (family.hasMatch('${item['text'] ?? ''}')) item,
      ];
      if (index >= matches.length) return false;
      return await setControl(node, 'SIN', matches[index]['idx']);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _sendLegacyLensStep(ProjectorNode node, RegExpMatch m) async {
    final code = switch (m.group(1)) {
      '2' => 'LHO',
      '3' => 'LVO',
      '4' => 'FCS',
      '5' => 'ZOM',
      _ => null,
    };
    if (code == null) return false;
    final step = switch (m.group(2)) {
      '0' => 1,
      '1' => 10,
      '2' => 100,
      _ => 10,
    };
    final sign = m.group(3) == '0' ? 1 : -1;
    try {
      final current = await readControl(node, code);
      if (current['enabled'] != true ||
          current['value'] is! num ||
          current['min'] is! num ||
          current['max'] is! num) {
        return false;
      }
      final next = ((current['value'] as num) + sign * step).clamp(
        current['min'] as num,
        current['max'] as num,
      );
      return await setControl(node, code, next);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _sendDirectChristie(ProjectorNode node, RegExpMatch m) async {
    final code = m.group(1)!.toUpperCase();
    final rawVal = m.group(2)?.trim();
    if (rawVal == null || rawVal.isEmpty) {
      return setControl(node, code, null);
    }
    final lower = rawVal.toLowerCase();
    final Object value;
    if (lower == 'true') {
      value = true;
    } else if (lower == 'false') {
      value = false;
    } else if (int.tryParse(rawVal) case final int i) {
      value = i;
    } else if (double.tryParse(rawVal) case final double d) {
      value = d;
    } else {
      value = rawVal;
    }
    return setControl(node, code, value);
  }

  @override
  Future<bool> sendLegacyCommand(ProjectorNode node, String command) async {
    if (_disposed || node.brand != brand) return false;
    final cmd = command.trim();
    final normalized = projectorCommandFromLegacy(cmd);
    if (normalized != null) return sendCommand(node, normalized);
    if (cmd == 'OOS:1') return setControl(node, 'OSD', true);
    if (cmd == 'OOS:0') return setControl(node, 'OSD', false);
    if (cmd == 'VXX:LNSI1=+00001') return setControl(node, 'LCB+HOME', null);
    if (_lensStepPattern.firstMatch(cmd) case final m?) {
      return _sendLegacyLensStep(node, m);
    }
    if (_legacyTestPatterns.containsKey(cmd)) {
      return _sendLegacyTestPattern(node, cmd);
    }
    if (_isSupportedLegacyInput(cmd)) {
      return _sendLegacyInput(node, cmd);
    }
    if (_directChristiePattern.firstMatch(cmd) case final m?) {
      return _sendDirectChristie(node, m);
    }
    return false;
  }

  @override
  Future<String?> queryLegacyCommand(ProjectorNode node, String command) async {
    return null;
  }
}

class ChristieSignalUpdate {
  ChristieSignalUpdate(this.node, this.telemetry);
  final ProjectorNode node;
  final ProjectorTelemetry telemetry;
}

class _RpcError implements Exception {
  _RpcError(this.code);
  final int code;
}

class _ChristieSession {
  _ChristieSession(this.node, this.onSignal, {required this.discoveryOnly});
  final bool discoveryOnly;
  final ProjectorNode node;
  final void Function(ProjectorTelemetry) onSignal;
  int _videoRevision = 0;
  final _controlRevisions = <String, int>{};
  Object? _sessionToken;
  Timer? _retryTimer;
  final _delays = <Timer, Completer<void>>{};

  Future<void> _delay(Duration duration) {
    if (_disposed) return Future.value();
    final done = Completer<void>();
    late Timer timer;
    timer = Timer(duration, () {
      _delays.remove(timer);
      done.complete();
    });
    _delays[timer] = done;
    return done.future;
  }

  Future<void>? _pendingControls;
  Future<void>? _pendingVideo;

  void _publishSignal({ConnectionStatus? connection}) {
    if (!_disposed) {
      onSignal(
        state.snapshot(
          connectionStatus:
              connection ??
              (unauthorized
                  ? ConnectionStatus.unauthorized
                  : online
                  ? ConnectionStatus.connected
                  : ConnectionStatus.reconnecting),
        ),
      );
    }
  }

  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);
  ChristieTelemetryState state = ChristieTelemetryState();
  Uri? _endpoint;
  int _id = 0;
  bool _disposed = false;
  bool online = false;
  bool unauthorized = false;
  DateTime? _transitionDeadline;
  DateTime? _retryAfter;
  Future<void>? _connecting;
  Future<bool> _commandQueue = Future<bool>.value(true);

  Future<Map<String, dynamic>> readMap(String method, Object params) async {
    await ensureConnected();
    if (_disposed || !online || unauthorized) {
      throw StateError('Christie offline');
    }
    final result = await _rpc(method, params);
    if (result is! Map) throw const FormatException('Invalid Christie control');
    return Map<String, dynamic>.from(result);
  }

  Future<List<int>> freeWarpSlots({bool live = false}) async {
    const code = 'WRP+SLCT';
    final mode = await readMap('control:getProperties', {'code': code});
    if (state.snapshot().modelName?.trim().toUpperCase() != 'D4K40-RGB') {
      throw StateError('C4TW upload requires a detected D4K40-RGB.');
    }
    final attributes = await readMap('control:getAttributes', {'code': code});
    final options = mode['list'];
    final active = mode['value'];
    if (!validChristieValue({...attributes, ...mode}, active) ||
        options is! List) {
      throw StateError('Warp selection is currently unavailable.');
    }
    final indexes = await _rpc('geometry:getIndexList', {'type': 'warp'});
    if (indexes is! List) {
      throw const FormatException(
        'The projector did not report its Warp slots.',
      );
    }
    final occupied = options
        .whereType<Map>()
        .where((option) {
          return !live || option['text'] != ChristieWarpMap.liveName;
        })
        .map((option) => option['idx'])
        .toSet();
    return indexes
        .whereType<int>()
        .where((slot) => slot >= 1 && slot <= 4 && !occupied.contains(slot))
        .toSet()
        .toList()
      ..sort();
  }

  Future<void> applyWarpMap(
    ChristieWarpMap map,
    int slot,
    String name, {
    required bool live,
  }) {
    final pending = _commandQueue.then((_) async {
      if (!(await freeWarpSlots(live: live)).contains(slot)) {
        throw StateError('Warp slot $slot is no longer available.');
      }
      final token = await _uploadWarpFile(map);
      if (!(await freeWarpSlots(live: live)).contains(slot)) {
        throw StateError('Warp slot $slot became unavailable during upload.');
      }
      try {
        final saved = await _rpc('geometry:showSave', {
          'idx': slot,
          'name': live ? ChristieWarpMap.liveName : name,
          'srcName': token,
          'type': 'warp',
        });
        if (saved != false) {
          for (var attempt = 0; attempt < 5; attempt++) {
            final mode = await readMap('control:getProperties', {
              'code': 'WRP+SLCT',
            });
            if (mode['value'] == slot &&
                (mode['list'] as List? ?? []).whereType<Map>().any(
                  (entry) =>
                      entry['idx'] == slot &&
                      (!live || entry['text'] == ChristieWarpMap.liveName),
                )) {
              return;
            }
            await _delay(const Duration(milliseconds: 150));
          }
        }
      } catch (_) {
        // A lost response can follow a successful write. Never resend it.
      }
      throw StateError(
        'Activation was not confirmed. Check Twist maps for slot $slot.',
      );
    });
    _commandQueue = pending.then((_) => true, onError: (Object _) => false);
    return pending;
  }

  Future<String> _uploadWarpFile(ChristieWarpMap map) async {
    if (_disposed) throw StateError('Project closed');
    final random = Random.secure();
    final boundary =
        '------------------------${List.generate(16, (_) => random.nextInt(16).toRadixString(16)).join()}';
    final prefix = ascii.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="filename"; filename="warp.C4TW"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n',
    );
    final suffix = ascii.encode('\r\n--$boundary--\r\n');
    final endpoint = Uri(
      scheme: 'http',
      host: node.ipAddress,
      port: node.port,
      path: '/cgi-bin/upload',
    );
    HttpClientRequest? request;
    try {
      return await (() async {
        final upload = await _http.postUrl(endpoint);
        request = upload;
        if (_disposed) throw StateError('Project closed');
        upload
          ..followRedirects = false
          ..persistentConnection = false
          ..contentLength = prefix.length + map.bytes.length + suffix.length;
        upload.headers.set(HttpHeaders.acceptHeader, '*/*');
        upload.headers.set(
          HttpHeaders.contentTypeHeader,
          'multipart/form-data; boundary=$boundary',
        );
        upload.add(prefix);
        upload.add(map.bytes);
        upload.add(suffix);
        final response = await upload.close();
        if (response.statusCode != HttpStatus.ok) {
          await response.drain<void>();
          throw HttpException(
            'Warp upload failed (HTTP ${response.statusCode}).',
          );
        }
        final reply = jsonDecode(await utf8.decoder.bind(response).join());
        final result = reply is Map && reply['error'] == null
            ? reply['result']
            : null;
        final token = result is Map ? result['token'] : null;
        if (token is! String ||
            !RegExp(r'^upload_file_[0-9]+$').hasMatch(token)) {
          throw const FormatException(
            'The projector did not return a warp file reference.',
          );
        }
        return token;
      })().timeout(const Duration(seconds: 15));
    } finally {
      request?.abort();
    }
  }

  Future<bool> setControl(String code, Object? value) {
    return _commandQueue = _commandQueue.then((_) async {
      try {
        final rgb = ['LAS+REDP', 'LAS+GRNP', 'LAS+BLUP'].contains(code);
        if (rgb) {
          final mode = await readMap('control:getProperties', {
            'code': 'LAS+MODE',
          });
          if (mode['value'] != 1) return false;
        }
        // Recheck the current capability before every write: power state and
        // other settings can change availability while the editor is open.
        final attributes = await readMap('control:getAttributes', {
          'code': code,
        });
        final properties = await readMap('control:getProperties', {
          'code': code,
        });
        if (!validChristieValue({...attributes, ...properties}, value)) {
          return false;
        }
        final result = await _rpc('control:set', {
          'code': code,
          if (attributes['type'] != 500) 'value': value,
        });
        if (result == false) return false;
        if (rgb || code == 'LAS+MODE') {
          // Read back the setting; never repeat an uncertain laser write.
          for (var attempt = 0; attempt < 5; attempt++) {
            final current = await readMap('control:getProperties', {
              'code': code,
            });
            if (current['value'] == value) return true;
            await _delay(const Duration(milliseconds: 200));
          }
          return false;
        }
        // Power acceptance is distinct from completion. Only the device's
        // telemetry may announce ON/STANDBY or establish a transition grace.
        return true;
      } catch (_) {
        return false; // Never replay an uncertain write.
      }
    });
  }

  Future<ChristieSettingsResult> settingsAction({
    bool reset = false,
    ChristieNetworkSettings? network,
  }) {
    final pending = _commandQueue.then((_) async {
      var sent = false;
      try {
        final menu = await readMap('menu:get', {
          'code': reset ? 'MMM+SERV' : 'MMM+NETW',
          'addListener': false,
        });
        final code = reset ? 'MMC+FDEF' : 'MMC+NETA';
        final allowed = (menu['items'] as List? ?? []).whereType<Map>().any(
          (item) =>
              item['code'] == code &&
              item['access'] == 2 &&
              item['enabled'] == true,
        );
        if (!allowed || (!reset && network?.error != null)) {
          return ChristieSettingsResult.rejected;
        }
        sent = true;
        // Same dedicated operations as the projector's web UI. DEF is an
        // action, not a normal getProperties/editable value control.
        final result = await _rpc(
          reset ? 'control:set' : 'network:setAddress',
          reset ? {'code': 'DEF', 'value': 111} : network!.toJson(),
        );
        if (result == false) return ChristieSettingsResult.rejected;
        _failed(const HttpException('Settings changed; reconnect required'));
        return ChristieSettingsResult.accepted;
      } on _RpcError {
        return ChristieSettingsResult.rejected;
      } catch (_) {
        if (sent) {
          _failed(const HttpException('Settings result unknown'));
          return ChristieSettingsResult.unknown;
        }
        return ChristieSettingsResult.rejected;
      }
    });
    _commandQueue = pending.then(
      (result) => result == ChristieSettingsResult.accepted,
    );
    return pending;
  }

  Future<bool> setShutter(int value) {
    // Keep rapid open/close clicks ordered on each projector.
    return _commandQueue = _commandQueue.then((_) async {
      try {
        if (_disposed) return false;
        await ensureConnected();
        if (_disposed || !online || unauthorized) return false;
        await _rpc('control:set', {'code': 'SHU', 'value': value});
        // A successful HTTP response is not proof of the resulting state.
        for (var attempt = 0; attempt < 15; attempt++) {
          if (_disposed || !online) return false;
          final result = await _rpc('control:get', {'code': 'SHU'});
          if (result is Map && result['value'] == value) {
            // The long-poll subscription owns the cached telemetry; do not
            // overwrite it with a potentially older control:get response.
            return true;
          }
          await _delay(const Duration(milliseconds: 200));
        }
        return false;
      } catch (_) {
        // Never retry a write automatically after an uncertain outcome.
        return false;
      }
    });
  }

  bool matches(ProjectorNode other) =>
      node.ipAddress == other.ipAddress &&
      node.port == other.port &&
      node.login == other.login &&
      node.password == other.password;
  bool get inTransition =>
      !unauthorized &&
      _transitionDeadline != null &&
      DateTime.now().isBefore(_transitionDeadline!);

  Future<Object?> _rpc(String method, Object params, {Uri? endpoint}) async {
    if (_disposed) throw StateError('Project closed');
    HttpClientRequest? request;
    try {
      return await (() async {
        request = await _http.postUrl(endpoint ?? _endpoint!);
        if (_disposed) throw StateError('Project closed');
        request!.followRedirects = false;
        request!.headers.contentType = ContentType.json;
        final id = _id++;
        final payload = utf8.encode(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'method': method,
            'params': params,
          }),
        );
        // Christie C4J rejects chunked request bodies as JSON protocol errors.
        // Count UTF-8 bytes (not characters) before sending the payload.
        request!.contentLength = payload.length;
        request!.add(payload);
        final response = await request!.close();
        if (response.statusCode == 401 || response.statusCode == 403) {
          if (discoveryOnly) {
            throw const HttpException(
              'HTTP authentication does not identify a Christie projector',
            );
          }
          throw _RpcError(116);
        }
        if (response.statusCode != 200) {
          throw const HttpException('Christie HTTP request failed');
        }
        final body = await utf8.decoder.bind(response).join();
        final data = jsonDecode(body);
        if (data is! Map || data['id'] != id) {
          throw const FormatException('Invalid Christie RPC response');
        }
        if (data['error'] is Map) {
          throw _RpcError((data['error']['code'] as num?)?.toInt() ?? -1);
        }
        if (!data.containsKey('result')) {
          throw const FormatException('Missing Christie RPC result');
        }
        return data['result'];
      })().timeout(
        Duration(
          seconds: discoveryOnly
              ? 3
              : method == 'session:getNotifications'
              ? 120
              : 10,
        ),
      );
    } finally {
      request?.abort();
    }
  }

  Future<void> ensureConnected() async {
    if (_disposed || online) return;
    if (_connecting != null) return _connecting;
    if (_retryAfter != null && DateTime.now().isBefore(_retryAfter!)) return;
    _retryTimer?.cancel();
    final pending = _connect();
    _connecting = pending;
    try {
      await pending;
    } finally {
      _connecting = null;
    }
  }

  Future<void> _connect() async {
    try {
      final base = Uri(
        scheme: 'http',
        host: node.ipAddress,
        port: node.port,
        path: '/cgi-bin/c4jweb/',
      );
      final path = await _rpc('session:connect', {
        'user': node.login,
        'pass': node.password,
      }, endpoint: base);
      if (path is! String) {
        throw const FormatException('Invalid Christie session path');
      }
      final endpoint = base.resolve(path);
      if (endpoint.origin != base.origin ||
          endpoint.path != '/cgi-bin/c4jweb' ||
          !endpoint.queryParameters.containsKey('SessionId')) {
        throw const FormatException('Invalid Christie session endpoint');
      }
      _endpoint = endpoint;
      if (discoveryOnly) {
        online = true;
        try {
          await _rpc('status:addListener', {
            'notifyMethod': 'CONF',
            'sendNow': true,
          });
          final notifications = await _rpc('session:getNotifications', []);
          if (notifications is List) {
            for (final item in notifications.whereType<Map>()) {
              state.apply(item);
            }
          }
        } catch (_) {
          // A validated Christie session is still discoverable without a model.
        }
        return;
      }
      for (final code in ['PWR', 'SHU', 'SIN']) {
        await _rpc('control:addListener', {'code': code, 'sendNow': true});
      }
      await _rpc('video:addListener', {
        'notifyMethod': 'video:notifyInputInfo',
        'sendNow': true,
      });
      final groups = await _optional('status:getGroups', []);
      final supported = <String>{};
      final rawGroups = groups is Map ? groups['statusGroupList'] : groups;
      if (rawGroups is List) {
        for (final item in rawGroups) {
          if (item is Map && item['group'] is String) {
            supported.add(item['group'] as String);
          }
        }
      }
      for (final method in [
        'status:notifyGroupSummary',
        'status:notifyAlarms',
        'CONF',
        'SIGN',
        'TEMP',
        'SYST',
        'COOL',
      ]) {
        if (!method.contains(':') &&
            supported.isNotEmpty &&
            !supported.contains(method)) {
          continue;
        }
        await _optional('status:addListener', {
          'notifyMethod': method,
          'sendNow': true,
        });
      }
      if (_disposed) return;
      final previousPower = state.power;
      state = ChristieTelemetryState();
      if (inTransition) state.power = previousPower;
      unauthorized = false;
      online = true;
      final token = _sessionToken = Object();
      final first = Completer<void>();
      unawaited(_listen(first, token));
      unawaited(_watchVideo(token));
      unawaited(_watchControls(token));
      await first.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    } catch (error) {
      _failed(error);
    }
  }

  Future<Object?> _optional(String method, Object params) async {
    try {
      return await _rpc(method, params);
    } on _RpcError catch (error) {
      if (error.code == 116) rethrow;
      return null;
    }
  }

  bool _active(Object token) => !_disposed && online && _sessionToken == token;

  void _updateTransition() {
    if (state.power == PowerStatus.turningOn ||
        state.power == PowerStatus.cooling) {
      _transitionDeadline ??= DateTime.now().add(const Duration(seconds: 240));
    } else if (state.power == PowerStatus.on ||
        state.power == PowerStatus.standby) {
      _transitionDeadline = null;
    }
  }

  Future<void> _listen(Completer<void> first, Object token) async {
    try {
      while (_active(token)) {
        try {
          final notifications = await _rpc('session:getNotifications', []);
          if (!_active(token)) return;
          if (notifications is! List) {
            throw const FormatException('Invalid notifications');
          }
          for (final notification in notifications.whereType<Map>()) {
            state.apply(notification);
            final method = notification['method'];
            final params = notification['params'];
            final code = method == 'control:notify' && params is Map
                ? params['code']
                : null;
            if (code is String && (code == 'PWR' || code == 'SHU')) {
              _controlRevisions[code] = (_controlRevisions[code] ?? 0) + 1;
            }
            _updateTransition();
            if (method == 'video:notifyInputInfo' ||
                (method == 'control:notify' &&
                    notification['params'] is Map &&
                    ['SIN', 'PWR'].contains(notification['params']['code']))) {
              _videoRevision++;
              _publishSignal();
            } else if (code == 'SHU' ||
                method == 'status:notifyAlarms' ||
                method == 'status:notifyGroupSummary' ||
                method == 'status:notify' ||
                method == 'status:notifyItems') {
              _publishSignal();
            }
          }
        } on _RpcError catch (error) {
          if (error.code != 110) rethrow; // Empty long-poll queue is healthy.
        }
        if (!first.isCompleted) first.complete();
        // Bound an unexpectedly eager empty-queue response.
        await _delay(const Duration(milliseconds: 50));
      }
    } catch (error) {
      if (_active(token)) _failed(error, established: true);
    } finally {
      if (!first.isCompleted) first.complete();
    }
  }

  // Notifications are the fast path. A bounded, non-overlapping read repairs
  // missing video notifications without waiting for the workspace poll cycle.
  Future<void> _watchVideo(Object token) async {
    while (_active(token)) {
      await _readVideo(token);
      await _delay(const Duration(seconds: 2));
    }
  }

  Future<void> _readVideo(Object token) async {
    if (_pendingVideo != null) return _pendingVideo;
    final pending = _refreshVideo(token);
    _pendingVideo = pending;
    try {
      await pending;
    } finally {
      if (identical(_pendingVideo, pending)) _pendingVideo = null;
    }
  }

  Future<void> _refreshVideo(Object token) async {
    final revision = _videoRevision;
    try {
      final input = await _rpc('control:get', {'code': 'SIN'});
      final video = await _rpc('video:getInputInfo', []);
      if (!_active(token)) return;
      if (_videoRevision == revision) {
        if (input is! Map || input['value'] is! int || video is! List) {
          throw const FormatException('Invalid input status');
        }
        state.apply({
          'method': 'control:notify',
          'params': {...input, 'code': 'SIN'},
        });
        state.apply({'method': 'video:notifyInputInfo', 'params': video});
        _publishSignal();
      }
    } catch (_) {
      if (!_active(token)) return;
      if (_videoRevision == revision) {
        state.invalidateVideo();
        _publishSignal();
      }
    }
  }

  Future<void> _watchControls(Object token) async {
    var failures = 0;
    while (_active(token)) {
      await _delay(const Duration(seconds: 5));
      if (!_active(token)) return;
      try {
        await _readControls(token);
        failures = 0;
      } catch (error) {
        if (!_active(token)) return;
        if (++failures >= 2 || (error is _RpcError && error.code == 116)) {
          _failed(error, established: true);
        }
      }
    }
  }

  Future<void> _readControls(Object token) async {
    if (_pendingControls != null) return _pendingControls;
    final pending = _refreshControls(token);
    _pendingControls = pending;
    try {
      await pending;
    } finally {
      if (identical(_pendingControls, pending)) _pendingControls = null;
    }
  }

  Future<void> _refreshControls(Object token) async {
    const codes = ['PWR', 'SHU'];
    final revisions = Map<String, int>.of(_controlRevisions);
    final values = await Future.wait(
      codes.map((code) => _optional('control:get', {'code': code})),
    );
    if (!_active(token)) return;
    var changed = false;
    for (var i = 0; i < codes.length; i++) {
      final code = codes[i];
      final result = values[i];
      final value = result is Map ? result['value'] : null;
      final valid = code == 'PWR'
          ? const [0, 1, 10, 11].contains(value)
          : value == 0 || value == 1;
      if (!valid || revisions[code] != _controlRevisions[code]) continue;
      state.apply({
        'method': 'control:notify',
        'params': {'code': code, 'value': value},
      });
      changed = true;
    }
    if (changed) {
      _updateTransition();
      _publishSignal();
    }
  }

  void _failed(Object error, {bool established = false}) {
    if (_disposed) return;
    online = false;
    unauthorized = !established && error is _RpcError && error.code == 116;
    _sessionToken = null;
    _pendingControls = null;
    _pendingVideo = null;
    _endpoint = null;
    state.invalidateVideo();
    _publishSignal(
      connection: !unauthorized && !established && !inTransition
          ? ConnectionStatus.offline
          : null,
    );
    const retryDelay = Duration(seconds: 5);
    _retryAfter = DateTime.now().add(retryDelay);
    _retryTimer?.cancel();
    if (!discoveryOnly && !unauthorized) {
      _retryTimer = Timer(retryDelay, () => unawaited(ensureConnected()));
    }
  }

  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    for (final entry in _delays.entries) {
      entry.key.cancel();
      entry.value.complete();
    }
    _delays.clear();
    online = false;
    _http.close(force: true);
  }
}
