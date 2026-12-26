import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../../core/services/christie_serial_protocol.dart';
import '../../domain/christie_english.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_node.dart';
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

class _WebRpcError implements Exception {
  _WebRpcError(this.code);
  final int code;
}

/// Optional HTTP (port 80) Christie C4J helper used ONLY for operations that
/// have no equivalent in the documented TCP 3002 serial protocol:
/// - Binary `.c4tw` Twist warp file upload (`/cgi-bin/upload` + `geometry:showSave`)
/// - Dynamic firmware menu trees (`menu:get`) and 2D keystone RPCs
///
/// Connections are established lazily on demand (never during regular polling
/// or discovery). When a node uses the standard serial port 3002, this client
/// targets HTTP port 80 and defaults empty credentials to Christie's web UI
/// default (`user`/`user`).
class ChristieWebClient {
  ChristieWebClient(this.node);

  final ProjectorNode node;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);
  Uri? _endpoint;
  String? _modelName;
  int _id = 0;
  bool _disposed = false;
  Future<void>? _connecting;
  Future<bool> _commandQueue = Future<bool>.value(true);

  int get _httpPort =>
      node.port == kChristieSerialPort ? kChristieHttpPort : node.port;
  String get _webUser => node.login.isNotEmpty ? node.login : 'user';
  String get _webPass => node.password.isNotEmpty ? node.password : 'user';

  bool matches(ProjectorNode other) =>
      node.ipAddress == other.ipAddress &&
      node.port == other.port &&
      node.login == other.login &&
      node.password == other.password;

  void dispose() {
    _disposed = true;
    _endpoint = null;
    _http.close(force: true);
  }

  Future<void> _ensureConnected() async {
    if (_disposed) throw StateError('Project closed');
    if (_endpoint != null) return;
    if (_connecting != null) return _connecting;
    final pending = _connect();
    _connecting = pending;
    try {
      await pending;
    } finally {
      _connecting = null;
    }
  }

  Future<void> _connect() async {
    final base = Uri(
      scheme: 'http',
      host: node.ipAddress,
      port: _httpPort,
      path: '/cgi-bin/c4jweb/',
    );
    final path = await _rpc('session:connect', {
      'user': _webUser,
      'pass': _webPass,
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
    try {
      await _rpc('status:addListener', {
        'notifyMethod': 'CONF',
        'sendNow': true,
      });
      final notifications = await _rpc('session:getNotifications', []);
      final state = ChristieTelemetryState();
      if (notifications is List) {
        for (final item in notifications.whereType<Map>()) {
          state.apply(item);
        }
      }
      _modelName = state.snapshot().modelName;
    } catch (_) {
      // Model name may also be read from node.modelName if CONF is absent.
    }
  }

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
        request!.contentLength = payload.length;
        request!.add(payload);
        final response = await request!.close();
        if (response.statusCode == 401 || response.statusCode == 403) {
          throw _WebRpcError(116);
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
          throw _WebRpcError((data['error']['code'] as num?)?.toInt() ?? -1);
        }
        if (!data.containsKey('result')) {
          throw const FormatException('Missing Christie RPC result');
        }
        return data['result'];
      })().timeout(const Duration(seconds: 10));
    } catch (_) {
      if (endpoint == null) _endpoint = null;
      rethrow;
    } finally {
      request?.abort();
    }
  }

  Future<Map<String, dynamic>> readMap(String method, Object params) async {
    await _ensureConnected();
    final result = await _rpc(method, params);
    if (result is! Map) throw const FormatException('Invalid Christie control');
    return Map<String, dynamic>.from(result);
  }

  Future<Map<String, dynamic>> readMenu(String code) async =>
      englishChristieData(
        await readMap('menu:get', {'code': code, 'addListener': false}),
      );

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

  Future<Map<String, dynamic>> readKeystone(String code) async {
    final mode = keystoneModes[code];
    if (_disposed || mode == null) throw StateError('Keystone unavailable');
    return readMap('geometry:getKeystone', {'mode': mode});
  }

  Future<bool> setKeystone(String code, Map<String, int> values) async {
    final mode = keystoneModes[code];
    if (_disposed || mode == null) return false;
    return _commandQueue = _commandQueue.then((_) async {
      try {
        final menu = await readMenu('MMM+GEOM');
        final items = (menu['items'] as List? ?? []).whereType<Map>();
        if (!items.any(
          (item) =>
              item['code'] == code &&
              item['access'] == 2 &&
              item['enabled'] == true,
        )) {
          return false;
        }
        final current = await readMap('geometry:getKeystone', {'mode': mode});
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
        return await _rpc('geometry:setKeystone', parameters) != false;
      } catch (_) {
        return false;
      }
    });
  }

  Future<List<int>> freeWarpSlots({bool live = false}) async {
    const code = 'WRP+SLCT';
    final mode = await readMap('control:getProperties', {'code': code});
    final detectedModel = (_modelName ?? node.modelName ?? '')
        .trim()
        .toUpperCase();
    if (detectedModel != 'D4K40-RGB') {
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
        .where((option) => !live || option['text'] != ChristieWarpMap.liveName)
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
            await Future<void>.delayed(const Duration(milliseconds: 150));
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
      port: _httpPort,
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
}
