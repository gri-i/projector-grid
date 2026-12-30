import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';

import '../../domain/christie_input_info.dart';
import '../../domain/christie_twist_document.dart';
import '../../domain/christie_warp_map.dart';

/// Standard Christie Twist JSON-RPC 2.0 TCP port (`_christiejsonrpc._tcp`).
const int kChristieTwistPort = 3003;

/// Error returned by a Christie projector over TCP port 3003 JSON-RPC 2.0.
class ChristieTwistRpcException implements Exception {
  const ChristieTwistRpcException({
    required this.method,
    required this.code,
    required this.message,
    this.data,
  });

  final String method;
  final int code;
  final String message;
  final Object? data;

  @override
  String toString() =>
      'Christie Twist RPC "$method" failed ($code): $message';
}

/// Live capability & panel snapshot queried over Christie TCP port 3003.
class ChristieTwistDeviceInfo {
  const ChristieTwistDeviceInfo({
    this.familyId,
    this.modelName,
    this.hostname,
    this.macAddress,
    this.width,
    this.height,
    this.geometryVersion,
    this.spritesVersion,
    this.warpIndices = const [],
  });

  final int? familyId;
  final String? modelName;
  final String? hostname;
  final String? macAddress;
  final int? width;
  final int? height;
  final int? geometryVersion;
  final int? spritesVersion;
  final List<int> warpIndices;

  bool get hasResolution =>
      width != null && height != null && width! > 0 && height! > 0;

  bool get supportsSprites => (spritesVersion ?? 0) > 0;

  /// TruLife+ projectors (`geometry` module v6 / family 70) accept JSON TPS
  /// + `<RBFWarp>` payloads on `/cgi-bin/upload` + `geometry:showSave`.
  bool get isTruLifePlus => (geometryVersion ?? 0) >= 6 || familyId == 70;
}

/// Native Christie Twist client over TCP port 3003 (null-terminated JSON-RPC
/// 2.0) and HTTP port 80 (`/cgi-bin/upload` and `/downloads/twist_recall`).
///
/// Wire protocol decoded from Christie Twist 2.15 ↔ Christie M 4K+25 RGB:
/// - TCP 3003 carries plain UTF-8 JSON-RPC 2.0 objects terminated by `\n\0`.
/// - `sprites:*` renders and moves an 11×11 RGBA5551 alignment reticle on the
///   projected output with ~15 ms latency.
/// - `geometry:recall` exports a saved slot to `/downloads/twist_recall` for
///   HTTP GET download.
/// - `POST /cgi-bin/upload` (`filename="warp.C4TW"`) returns an
///   `upload_file_<token>` reference activated via TCP 3003 `geometry:showSave`.
class ChristieTwist3003Client {
  ChristieTwist3003Client({
    required this.host,
    this.twistPort = kChristieTwistPort,
    this.httpPort = 80,
    this.connectTimeout = const Duration(seconds: 4),
  });

  /// Exact 11×11 RGBA5551 concentric-square target reticle sent by Twist 2.15.
  static const String defaultReticlePixmapBase64 =
      '/4P/g/+D/4P/g/+D/4P/g/+D/4P/g/+DAAAAAAAAAAAAAAAAAAAAAAAA/4P/gwAA/4P/g/+D'
      '/4P/g/+D/4MAAP+D/4MAAP+DAAAAAAAAAAAAAP+DAAD/g/+DAAD/gwAA/4P/g/+DAAD/gwAA'
      '/4P/gwAA/4MAAP+DAAD/gwAA/4MAAP+D/4MAAP+DAAD/g/+D/4MAAP+DAAD/g/+DAAD/gwAA'
      'AAAAAAAAAAD/gwAA/4P/gwAA/4P/g/+D/4P/g/+D/4MAAP+D/4MAAAAAAAAAAAAAAAAAAAAA'
      'AAD/g/+D/4P/g/+D/4P/g/+D/4P/g/+D/4M=';
  static const int reticleSize = 11;
  static const int reticleHalf = 5;

  final String host;
  final int twistPort;
  final int httpPort;
  final Duration connectTimeout;

  Socket? _socket;
  StreamSubscription<Uint8List>? _subscription;
  final List<int> _rxBuffer = [];
  final Map<int, Completer<Object?>> _pending = {};
  int _nextId = 1;
  bool _disposed = false;
  Future<void>? _connecting;

  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  bool _reticleLoaded = false;
  bool _reticleVisible = false;
  Offset? _queuedReticle;
  bool _reticleBusy = false;
  ChristieTwistDeviceInfo? _cachedDeviceInfo;

  final _inputInfoController =
      StreamController<List<ChristieInputInfo>>.broadcast();

  /// Live input signal presence updates pushed by `video:notifyInputInfo`.
  Stream<List<ChristieInputInfo>> get inputInfoStream =>
      _inputInfoController.stream;

  bool get isConnected => _socket != null && !_disposed;

  /// Encodes a sprite command (`uint16 spriteId, int16 y, int16 x`, LE).
  static String encodePackedSprite(int spriteId, int x, int y) {
    final bd = ByteData(6)
      ..setUint16(0, spriteId, Endian.little)
      ..setInt16(2, y.clamp(-32768, 32767), Endian.little)
      ..setInt16(4, x.clamp(-32768, 32767), Endian.little);
    return base64Encode(bd.buffer.asUint8List());
  }

  Future<void> _ensureConnected() async {
    if (_disposed) throw StateError('ChristieTwist3003Client is closed.');
    if (_socket != null) return;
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
    final socket = await Socket.connect(
      host,
      twistPort,
      timeout: connectTimeout,
    );
    if (_disposed) {
      socket.destroy();
      throw StateError('ChristieTwist3003Client is closed.');
    }
    socket.setOption(SocketOption.tcpNoDelay, true);
    unawaited(socket.done.catchError((Object _) {}));
    _socket = socket;
    _rxBuffer.clear();
    _reticleLoaded = false;
    _reticleVisible = false;
    _subscription = socket.listen(
      _onData,
      onError: (_) => _dropSocket(),
      onDone: _dropSocket,
      cancelOnError: true,
    );
  }

  void _onData(Uint8List chunk) {
    for (final b in chunk) {
      if (b == 0) {
        if (_rxBuffer.isNotEmpty) {
          final frame = utf8.decode(_rxBuffer, allowMalformed: true).trim();
          _rxBuffer.clear();
          _handleMessage(frame);
        }
      } else {
        _rxBuffer.add(b);
      }
    }
  }

  void _handleMessage(String frame) {
    if (frame.isEmpty) return;
    Object? decoded;
    try {
      decoded = jsonDecode(frame);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final id = decoded['id'];
    if (id is! int) {
      // Unsolicited JSON-RPC 2.0 notification (e.g. video:notifyInputInfo).
      if (decoded['method'] == 'video:notifyInputInfo' &&
          !_inputInfoController.isClosed) {
        final parsed = ChristieInputInfo.parseVideoInputList(decoded['params']);
        if (parsed.isNotEmpty) _inputInfoController.add(parsed);
      }
      return;
    }
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;
    final err = decoded['error'];
    if (err is Map) {
      completer.completeError(
        ChristieTwistRpcException(
          method: '',
          code: (err['code'] as num?)?.toInt() ?? -1,
          message: err['message']?.toString() ?? 'Unknown JSON-RPC error',
          data: err['data'],
        ),
      );
      return;
    }
    completer.complete(decoded['result']);
  }

  void _dropSocket() {
    _subscription?.cancel();
    _subscription = null;
    _socket?.destroy();
    _socket = null;
    _rxBuffer.clear();
    _reticleLoaded = false;
    _reticleVisible = false;
    final pending = List<Completer<Object?>>.of(_pending.values);
    _pending.clear();
    for (final c in pending) {
      if (!c.isCompleted) {
        c.completeError(const SocketException('TCP 3003 connection closed'));
      }
    }
  }

  /// Sends one JSON-RPC 2.0 request over TCP 3003 (`<json>\n\0`) and awaits
  /// its matching response by `id`.
  Future<Object?> call(
    String method,
    Object? params, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    await _ensureConnected();
    final socket = _socket;
    if (socket == null) {
      throw const SocketException('TCP 3003 socket unavailable');
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;

    final payload = jsonEncode({
      'id': id,
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
    final wire = Uint8List.fromList([...utf8.encode(payload), 0x0A, 0x00]);
    try {
      socket.add(wire);
      await socket.flush();
    } catch (e) {
      _pending.remove(id);
      _dropSocket();
      rethrow;
    }

    try {
      return await completer.future.timeout(timeout);
    } on ChristieTwistRpcException catch (e) {
      throw ChristieTwistRpcException(
        method: method,
        code: e.code,
        message: e.message,
        data: e.data,
      );
    } on TimeoutException {
      _pending.remove(id);
      rethrow;
    }
  }

  /// Queries device identity, native panel resolution (`OTR+HRES`/`OTR+VRES`),
  /// module versions (`geometry`, `sprites`), and warp slot index list.
  Future<ChristieTwistDeviceInfo> probeDevice() async {
    int? familyId;
    String? mac;
    String? hostName;
    String? modelName;
    int? width;
    int? height;
    int? geomVer;
    int? spriteVer;
    var warpIndices = const <int>[];

    Future<T?> tryCall<T>(String method, Object? params) async {
      try {
        final res = await call(method, params);
        return res is T ? res : null;
      } catch (_) {
        return null;
      }
    }

    familyId = (await tryCall<num>('system:getFamily', null))?.toInt();
    mac = await tryCall<String>('get', ['NET+MAC0']);
    final sv = await tryCall<Map>('sprites:version', null);
    if (sv != null && sv['version'] is num) {
      spriteVer = (sv['version'] as num).toInt();
    }
    final modules = await tryCall<List>('getModules', null);
    if (modules != null) {
      for (final m in modules.whereType<Map>()) {
        if (m['module'] == 'geometry' && m['version'] is num) {
          geomVer = (m['version'] as num).toInt();
        }
        if (m['module'] == 'sprites' &&
            m['version'] is num &&
            spriteVer == null) {
          spriteVer = (m['version'] as num).toInt();
        }
      }
    }
    hostName = await tryCall<String>('get', ['NET+HOST']);
    width = (await tryCall<num>('get', ['OTR+HRES']))?.toInt();
    height = (await tryCall<num>('get', ['OTR+VRES']))?.toInt();
    final conf = await tryCall<List>('status:getItem', ['CONF', 0]);
    if (conf != null && conf.isNotEmpty && conf.first is Map) {
      final v = (conf.first as Map)['value']?.toString().trim();
      if (v != null && v.isNotEmpty) modelName = v;
    }
    final indices = await tryCall<List>('geometry:getIndexList', {
      'type': 'warp',
    });
    if (indices != null) {
      warpIndices = indices.whereType<num>().map((n) => n.toInt()).toList()
        ..sort();
    }

    final info = ChristieTwistDeviceInfo(
      familyId: familyId,
      modelName: modelName,
      hostname: hostName,
      macAddress: mac,
      width: width,
      height: height,
      geometryVersion: geomVer,
      spritesVersion: spriteVer,
      warpIndices: warpIndices,
    );
    if (familyId != null || geomVer != null || info.hasResolution) {
      _cachedDeviceInfo = info;
    }
    return info;
  }

  /// Queries signal presence, resolution, refresh rate, and per-link status
  /// for EVERY installed input channel on the projector simultaneously via
  /// TCP 3003 `video:getInputInfo`.
  Future<List<ChristieInputInfo>> getInputInfo() async {
    final result = await call('video:getInputInfo', const []);
    return ChristieInputInfo.parseVideoInputList(result);
  }

  /// Subscribes to live push updates for all inputs over TCP 3003
  /// (`video:notifyInputInfo`). Updates arrive on [inputInfoStream].
  Future<void> subscribeInputInfo() async {
    await call('video:addListener', {
      'notifyMethod': 'video:notifyInputInfo',
      'sendNow': true,
    });
  }

  /// Recalls the stored warp grid from projector [slot] via TCP 3003
  /// `geometry:recall` + HTTP GET on the returned download path.
  Future<ChristieTwistGrid> recallWarpGrid(int slot) async {
    final result = await call('geometry:recall', {
      'idx': slot,
      'type': 'warp',
    });
    if (result is! String || result.trim().isEmpty) {
      throw FormatException('Projector returned no recall path for slot $slot.');
    }
    final normalizedPath = result.startsWith('/') ? result : '/$result';
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: httpPort,
      path: normalizedPath,
    );
    final req = await _http.getUrl(uri);
    try {
      req
        ..followRedirects = false
        ..persistentConnection = false;
      req.headers.set(HttpHeaders.acceptHeader, '*/*');
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        throw HttpException(
          'Failed to download recalled warp (HTTP ${res.statusCode}).',
          uri: uri,
        );
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in res) {
        builder.add(chunk);
      }
      return ChristieTwistGrid.parseRecallBytes(builder.takeBytes());
    } finally {
      req.abort();
    }
  }

  /// Uploads [grid] to `POST /cgi-bin/upload` and activates/saves it into
  /// [slot] via TCP 3003 `geometry:showSave`.
  ///
  /// Uses compiled 2D binary `C4TW` (built off the UI isolate) whenever the
  /// target resolution fits `C4TW` bounds: hardware testing on **M 4K+25 RGB**
  /// and **M 4K25 RGB** (`geometry` v6) as well as **Boxer 2K30** (`geometry`
  /// v4) confirmed that unsigned TruLife+ JSON TPS payloads are rejected with
  /// `RPC 113: Bad File`, whereas binary `C4TW` is accepted directly without a
  /// Twist license signature and recalls losslessly via its UTF-16LE XML.
  Future<void> uploadAndSaveWarp(
    ChristieTwistGrid grid, {
    required int slot,
    required String name,
    ChristieWarpPlatform? fallbackPlatform,
  }) async {
    var info = _cachedDeviceInfo;
    if (info == null ||
        !info.hasResolution ||
        (info.familyId == null && info.geometryVersion == null)) {
      info = await probeDevice();
    }
    final hasPlatformProbe =
        info.familyId != null || info.geometryVersion != null;
    final useTruLifePlus = hasPlatformProbe
        ? info.isTruLifePlus
        : fallbackPlatform != ChristieWarpPlatform.truLife;
    final alignedGrid =
        info.hasResolution &&
            ((grid.width - info.width!).abs() > 0.5 ||
                (grid.height - info.height!).abs() > 0.5)
        ? grid.scaledToResolution(
            info.width!.toDouble(),
            info.height!.toDouble(),
          )
        : grid;
    final useBinaryC4tw =
        !useTruLifePlus ||
        ChristieWarpMap.supportsResolution(
          alignedGrid.width.round(),
          alignedGrid.height.round(),
        );
    final Uint8List bytes;
    if (useBinaryC4tw) {
      bytes = await Isolate.run(
        () => ChristieWarpMap.fromGrid(alignedGrid).bytes,
      );
    } else {
      bytes = Uint8List.fromList(
        utf8.encode(alignedGrid.toTruLifePlusWarpPayload()),
      );
    }
    final token = await _uploadWarpBytes(bytes);
    final Object? res;
    try {
      res = await call(
        'geometry:showSave',
        {
          'idx': slot,
          'name': name,
          'srcName': token,
          'type': 'warp',
        },
        timeout: const Duration(seconds: 20),
      );
    } on ChristieTwistRpcException catch (e) {
      final mode = useBinaryC4tw ? 'C4TW' : 'TruLife+ TPS';
      final dim =
          '${alignedGrid.columns}x${alignedGrid.rows} '
          '${alignedGrid.width.round()}x${alignedGrid.height.round()}';
      throw ChristieTwistRpcException(
        method: e.method,
        code: e.code,
        message: '${e.message} [$mode, $dim]',
        data: e.data,
      );
    }
    if (res == false) {
      throw const ChristieTwistRpcException(
        method: 'geometry:showSave',
        code: -1,
        message: 'Projector rejected the warp payload (returned false).',
      );
    }
  }

  Future<String> _uploadWarpBytes(Uint8List payload) async {
    if (_disposed) throw StateError('ChristieTwist3003Client is closed.');
    final random = Random.secure();
    final boundary =
        '------------------------${List.generate(16, (_) => random.nextInt(16).toRadixString(16)).join()}';
    final prefix = ascii.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="filename"; filename="warp.C4TW"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n',
    );
    final suffix = ascii.encode('\r\n--$boundary--\r\n');
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: httpPort,
      path: '/cgi-bin/upload',
    );
    final req = await _http.postUrl(uri);
    try {
      req
        ..followRedirects = false
        ..persistentConnection = false
        ..contentLength = prefix.length + payload.length + suffix.length;
      req.headers.set(HttpHeaders.acceptHeader, '*/*');
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      req.add(prefix);
      req.add(payload);
      req.add(suffix);
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        throw HttpException(
          'Warp upload failed (HTTP ${res.statusCode}).',
          uri: uri,
        );
      }
      final body = await utf8.decoder.bind(res).join();
      final decoded = jsonDecode(body);
      final result = decoded is Map && decoded['error'] == null
          ? decoded['result']
          : null;
      final token = result is Map ? result['token'] : null;
      if (token is! String ||
          !RegExp(r'^upload_file_[0-9]+$').hasMatch(token)) {
        throw const FormatException(
          'Projector did not return a valid upload token.',
        );
      }
      return token;
    } finally {
      req.abort();
    }
  }

  /// Displays or smoothly repositions the 11×11 alignment crosshair reticle on
  /// the projector output at panel coordinates [point]. Coalesces rapid moves.
  Future<void> showReticle(Offset point) async {
    _queuedReticle = point;
    if (_reticleBusy) return;
    _reticleBusy = true;
    try {
      while (_queuedReticle != null && !_disposed) {
        final target = _queuedReticle!;
        _queuedReticle = null;
        final x = target.dx.round() - reticleHalf;
        final y = target.dy.round() - reticleHalf;
        final packed = encodePackedSprite(0, x, y);
        if (!_reticleLoaded) {
          await call('sprites:clearPixmaps', {
            'location': 'post',
            'sync': true,
          });
          await call('sprites:loadPixmaps', {
            'encoding': 'base64',
            'format': 'RGBA5551',
            'location': 'post',
            'pixmaps': [
              {
                'data': defaultReticlePixmapBase64,
                'height': reticleSize,
                'width': reticleSize,
              },
            ],
          });
          _reticleLoaded = true;
          _reticleVisible = false;
        }
        if (!_reticleVisible) {
          await call('sprites:drawSprites', {
            'encoding': 'base64',
            'location': 'post',
            'packed': packed,
            'subliminal': false,
            'sync': true,
          });
          _reticleVisible = true;
        } else {
          await call('sprites:moveSprites', {
            'encoding': 'base64',
            'location': 'post',
            'packed': packed,
            'sync': true,
          });
        }
      }
    } finally {
      _reticleBusy = false;
    }
  }

  /// Clears any active alignment reticle from the projector output.
  Future<void> hideReticle() async {
    _queuedReticle = null;
    if (!_reticleLoaded && !_reticleVisible) return;
    _reticleLoaded = false;
    _reticleVisible = false;
    try {
      await call('sprites:clearPixmaps', {'location': 'post', 'sync': true});
    } catch (_) {}
  }

  /// Gracefully disconnects from TCP 3003 and releases socket/HTTP resources.
  Future<void> dispose() async {
    if (_disposed) return;
    if (_socket != null) {
      try {
        if (_reticleLoaded || _reticleVisible) {
          await call(
            'sprites:clearPixmaps',
            {'location': 'post', 'sync': true},
            timeout: const Duration(milliseconds: 500),
          );
        }
        await call(
          'removeAllListeners',
          [''],
          timeout: const Duration(milliseconds: 500),
        );
      } catch (_) {}
    }
    _disposed = true;
    _dropSocket();
    _http.close(force: true);
    if (!_inputInfoController.isClosed) {
      unawaited(_inputInfoController.close());
    }
  }
}
