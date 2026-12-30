import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/christie_twist_document.dart';
import 'package:projector_grid/features/workspace/domain/christie_warp_map.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_twist_client.dart';

/// Loopback mock of a Christie projector's TCP 3003 JSON-RPC 2.0 +
/// HTTP 80 `/cgi-bin/upload` & `/downloads/twist_recall` server matching the
/// exact wire format captured from M 4K+25 RGB (`geometry v6`) and Boxer 2K30 (`geometry v4`).
class _MockTruLifePlusServer {
  _MockTruLifePlusServer({
    this.familyId = 70,
    this.geometryVersion = 6,
    this.modelName = 'Christie M 4K+25 RGB',
    this.width = 3840,
    this.height = 2400,
  });

  final int familyId;
  final int geometryVersion;
  final String modelName;
  final int width;
  final int height;

  late final ServerSocket tcpServer;
  late final HttpServer httpServer;

  final List<Map<String, dynamic>> rpcLog = [];
  final Map<String, Uint8List> uploadedByToken = {};
  final Map<int, Uint8List> slots = {};
  Uint8List? lastRecalledBytes;
  int _uploadCounter = 1000;
  bool rejectShowSaveWithSignatureError = false;
  bool returnFalseOnShowSave = false;

  Future<void> start() async {
    tcpServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    tcpServer.listen(_handleTcp);
    httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen(_handleHttp);
  }

  Future<void> close() async {
    await tcpServer.close();
    await httpServer.close(force: true);
  }

  void _handleTcp(Socket socket) {
    final buf = <int>[];
    socket.listen((chunk) {
      for (final b in chunk) {
        if (b == 0) {
          if (buf.isNotEmpty) {
            final raw = utf8.decode(buf).trim();
            buf.clear();
            final req = jsonDecode(raw) as Map<String, dynamic>;
            rpcLog.add(req);
            final resp = _dispatchRpc(req);
            socket.add([...utf8.encode(jsonEncode(resp)), 0x0A, 0x00]);
          }
        } else {
          buf.add(b);
        }
      }
    });
  }

  Map<String, dynamic> _dispatchRpc(Map<String, dynamic> req) {
    final id = req['id'];
    final method = req['method'] as String;
    final params = req['params'];
    Object? result;

    switch (method) {
      case 'system:getFamily':
        result = familyId;
      case 'sprites:version':
        result = {'version': 3};
      case 'getModules':
        result = [
          {'module': 'geometry', 'version': geometryVersion},
          {'module': 'sprites', 'version': 1},
        ];
      case 'get':
        final code = (params as List).first as String;
        result = switch (code) {
          'NET+MAC0' => '80:34:28:79:1f:d7',
          'NET+HOST' => 'Christie-M-4K-25-RGB-556582013',
          'OTR+HRES' => width,
          'OTR+VRES' => height,
          'PWR' => 1,
          _ => 0,
        };
      case 'status:getItem':
        result = [
          {
            'desc': 'Projector Model',
            'group': 'CONF',
            'idx': 0,
            'status': 0,
            'value': modelName,
          },
        ];
      case 'geometry:getIndexList':
        result = [1, 2, 3, 4];
      case 'video:getInputInfo':
        result = [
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
            'name': 'One-Port SDI0',
            'active': false,
            'imageType': 0,
            'portConfig': 1,
            'res': '1920x1080',
            'vFreq': '50.00Hz',
            'signalTypeStr': 'SDI',
            'subImages': [
              {'input': 1, 'present': true, 'slot': 1},
            ],
          },
        ];
      case 'sprites:clearPixmaps':
      case 'sprites:moveSprites':
        result = null;
      case 'sprites:loadPixmaps':
      case 'sprites:drawSprites':
        result = 0;
      case 'geometry:showSave':
        if (returnFalseOnShowSave) {
          result = false;
          break;
        }
        if (rejectShowSaveWithSignatureError) {
          return {
            'id': id,
            'jsonrpc': '2.0',
            'error': {'code': 116, 'message': 'Invalid signature'},
          };
        }
        final map = params as Map;
        final slot = map['idx'] as int;
        final token = map['srcName'] as String;
        final bytes = uploadedByToken[token];
        if (bytes == null) {
          return {
            'id': id,
            'jsonrpc': '2.0',
            'error': {'code': 3, 'message': 'Upload token not found'},
          };
        }
        // Mirror real M 4K+25 RGB / M 4K25 RGB (geometry v6) firmware:
        // unsigned JSON TPS warp uploads without Twist's signature return 113.
        final isC4tw =
            bytes.length >= 4 &&
            ByteData.sublistView(bytes).getUint32(0) == 0x43345457;
        if (!isC4tw && map['signature'] == null) {
          return {
            'id': id,
            'jsonrpc': '2.0',
            'error': {'code': 113, 'message': 'Bad File'},
          };
        }
        if (isC4tw) {
          ChristieWarpMap.parse(bytes);
        }
        slots[slot] = bytes;
        result = null;
      case 'geometry:recall':
        final map = params as Map;
        final slot = map['idx'] as int;
        final bytes = slots[slot];
        if (bytes == null) {
          return {
            'id': id,
            'jsonrpc': '2.0',
            'error': {'code': 104, 'message': 'Slot empty'},
          };
        }
        lastRecalledBytes = bytes;
        result = 'downloads/twist_recall';
      case 'removeAllListeners':
        result = <String, dynamic>{};
      default:
        return {
          'id': id,
          'jsonrpc': '2.0',
          'error': {'code': -32601, 'message': 'Method not found: $method'},
        };
    }
    return {'id': id, 'jsonrpc': '2.0', 'result': result};
  }

  Future<void> _handleHttp(HttpRequest req) async {
    if (req.method == 'POST' && req.uri.path == '/cgi-bin/upload') {
      final raw = await req.fold<BytesBuilder>(
        BytesBuilder(copy: false),
        (b, chunk) => b..add(chunk),
      );
      final body = raw.takeBytes();
      final text = latin1.decode(body);
      final sep = text.indexOf('\r\n\r\n');
      final end = text.lastIndexOf('\r\n--');
      final fileBytes = Uint8List.fromList(
        body.sublist(sep + 4, end > sep + 4 ? end : body.length),
      );
      final token = 'upload_file_${++_uploadCounter}';
      uploadedByToken[token] = fileBytes;
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write('{"jsonrpc": "2.0", "result": {"token":"$token"}}');
      await req.response.close();
      return;
    }
    if (req.method == 'GET' && req.uri.path == '/downloads/twist_recall') {
      final bytes = lastRecalledBytes;
      if (bytes == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.binary
        ..add(bytes);
      await req.response.close();
      return;
    }
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }
}

void main() {
  test('encodePackedSprite matches m25.pcapng Twist 2.15 frames byte-for-byte', () {
    // From m25.pcapng:
    // (0, 0) center -> top-left (-5, -5) -> "AAD7//v/"
    expect(ChristieTwist3003Client.encodePackedSprite(0, -5, -5), 'AAD7//v/');
    // (20, 0) center -> top-left (15, -5) -> "AAD7/w8A"
    expect(ChristieTwist3003Client.encodePackedSprite(0, 15, -5), 'AAD7/w8A');
    // (20, 20) center -> top-left (15, 15) -> "AAAPAA8A"
    expect(ChristieTwist3003Client.encodePackedSprite(0, 15, 15), 'AAAPAA8A');
    // (1935, 1185) center -> top-left (1930, 1180) -> "AACcBIoH"
    expect(
      ChristieTwist3003Client.encodePackedSprite(0, 1930, 1180),
      'AACcBIoH',
    );
  });

  test('ChristieTwist3003Client probes, moves reticle, uploads/saves, and recalls warp grid', () async {
    final server = _MockTruLifePlusServer();
    await server.start();
    addTearDown(server.close);

    final client = ChristieTwist3003Client(
      host: '127.0.0.1',
      twistPort: server.tcpServer.port,
      httpPort: server.httpServer.port,
    );
    addTearDown(client.dispose);

    // 1. Device probe
    final info = await client.probeDevice();
    expect(info.familyId, 70);
    expect(info.modelName, 'Christie M 4K+25 RGB');
    expect(info.hostname, 'Christie-M-4K-25-RGB-556582013');
    expect(info.macAddress, '80:34:28:79:1f:d7');
    expect(info.width, 3840);
    expect(info.height, 2400);
    expect(info.geometryVersion, 6);
    expect(info.spritesVersion, 3);
    expect(info.isTruLifePlus, isTrue);
    expect(info.warpIndices, [1, 2, 3, 4]);

    // 2. Reticle draw -> move -> hide
    await client.showReticle(const Offset(0, 0));
    await client.showReticle(const Offset(1935, 1185));
    await client.hideReticle();

    final drawCall = server.rpcLog.firstWhere(
      (r) => r['method'] == 'sprites:drawSprites',
    );
    expect((drawCall['params'] as Map)['packed'], 'AAD7//v/');
    final moveCall = server.rpcLog.firstWhere(
      (r) => r['method'] == 'sprites:moveSprites',
    );
    expect((moveCall['params'] as Map)['packed'], 'AACcBIoH');

    // 3. Upload & save grid to slot 1 (uses valid binary C4TW so TruLife+ v6
    // accepts the warp without Twist's cryptographic signature)
    final grid = ChristieTwistGrid.identity(
      columns: 5,
      rows: 5,
      width: 3840,
      height: 2400,
    ).movePoints({0}, const Offset(20, 20)).movePoints({12}, const Offset(15, -15));
    await client.uploadAndSaveWarp(grid, slot: 1, name: 'Twist');
    expect(server.slots.containsKey(1), isTrue);
    final uploadedBytes = server.slots[1]!;
    expect(ByteData.sublistView(uploadedBytes).getUint32(0), 0x43345457);
    expect(() => ChristieWarpMap.parse(uploadedBytes), returnsNormally);

    // 3b. Grid with mismatched resolution (3840x2160) auto-scales to 3840x2400
    final uhdGrid = ChristieTwistGrid.identity(
      columns: 3,
      rows: 3,
      width: 3840,
      height: 2160,
    ).movePoints({0}, const Offset(20, 18));
    await client.uploadAndSaveWarp(uhdGrid, slot: 3, name: 'Twist');
    final recalledScaled = await client.recallWarpGrid(3);
    expect(recalledScaled.width, 3840);
    expect(recalledScaled.height, 2400);
    expect(recalledScaled.points[0], const Offset(20, 20));

    // 4. Recall slot 1 back over TCP 3003 + HTTP GET (and Twist JSON+XML recall)
    final recalled = await client.recallWarpGrid(1);
    expect(recalled, grid);
    server.slots[4] = Uint8List.fromList(
      utf8.encode(grid.toTruLifePlusWarpPayload()),
    );
    expect(await client.recallWarpGrid(4), grid);

    // 5. Query all inputs simultaneously over TCP 3003 video:getInputInfo
    final inputs = await client.getInputInfo();
    expect(inputs, hasLength(2));
    expect(inputs[0].hardwareLabel, 'HDMI 0');
    expect(inputs[0].hasSignal, isTrue);
    expect(inputs[1].hardwareLabel, 'SDI 0');
    expect(inputs[1].active, isFalse);
    expect(inputs[1].hasSignal, isTrue);
    expect(inputs[1].signalSummary, '1920x1080 · 50 Hz');

    // 6. RPC error propagation (e.g. if projector requires signature)
    server.rejectShowSaveWithSignatureError = true;
    await expectLater(
      client.uploadAndSaveWarp(grid, slot: 2, name: 'Twist'),
      throwsA(
        isA<ChristieTwistRpcException>()
            .having((e) => e.method, 'method', 'geometry:showSave')
            .having((e) => e.code, 'code', 116),
      ),
    );
  });

  test('ChristieTwist3003Client automatically compiles 2D binary C4TW for Boxer (geometry v4)', () async {
    final server = _MockTruLifePlusServer(
      familyId: 55,
      geometryVersion: 4,
      modelName: 'Boxer 2K30',
      width: 2048,
      height: 1080,
    );
    await server.start();
    addTearDown(server.close);

    final client = ChristieTwist3003Client(
      host: '127.0.0.1',
      twistPort: server.tcpServer.port,
      httpPort: server.httpServer.port,
    );
    addTearDown(client.dispose);

    final info = await client.probeDevice();
    expect(info.familyId, 55);
    expect(info.geometryVersion, 4);
    expect(info.isTruLifePlus, isFalse);
    expect(info.width, 2048);
    expect(info.height, 1080);

    final grid = ChristieTwistGrid.identity(
      columns: 3,
      rows: 3,
      width: 2048,
      height: 1080,
    ).movePoints({0}, const Offset(20, 20)).movePoints({4}, const Offset(10, -12));

    await client.uploadAndSaveWarp(grid, slot: 1, name: 'Twist');
    final uploaded = server.slots[1]!;
    // Must be valid binary C4TW (0x43345457) with passing CRCs & block lengths.
    expect(ByteData.sublistView(uploaded).getUint32(0), 0x43345457);
    expect(() => ChristieWarpMap.parse(uploaded), returnsNormally);

    // Recalling binary C4TW restores the exact RBF grid from UTF-16LE XML.
    final recalled = await client.recallWarpGrid(1);
    expect(recalled, grid);

    // geometry:showSave returning false must throw ChristieTwistRpcException.
    server.returnFalseOnShowSave = true;
    await expectLater(
      client.uploadAndSaveWarp(grid, slot: 2, name: 'Twist'),
      throwsA(isA<ChristieTwistRpcException>()),
    );
  });
}
