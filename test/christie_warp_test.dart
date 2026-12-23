import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/christie_warp_map.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_driver.dart';

import 'support/christie_http.dart';

Uint8List testMapBytes() {
  const first = 64;
  const second = first + 12 + 2160 * 1036;
  const verticalLength = 41870;
  const footer = second + verticalLength + 2;
  final bytes = Uint8List(footer + 16);
  final fields = ByteData.sublistView(bytes);
  fields.setUint32(0, 0x43345457);
  fields.setUint32(8, 4096, Endian.little);
  fields.setUint32(12, 2160, Endian.little);
  fields.setUint32(16, first, Endian.little);
  fields.setUint32(20, second, Endian.little);
  fields.setUint32(first + 4, second - first - 2, Endian.little);
  fields.setUint32(second + 4, verticalLength, Endian.little);
  fields.setUint32(footer, second - first - 2, Endian.little);
  fields.setUint32(footer + 4, verticalLength, Endian.little);
  fields.setUint32(footer + 12, 0x43345457);

  void writeChecksum(int offset, int start, int end) {
    var crc = 0xffff;
    for (var index = start; index < end; index++) {
      crc ^= bytes[index];
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc >> 1) ^ (crc.isOdd ? 0xa001 : 0);
      }
    }
    final reflected = int.parse(
      crc.toRadixString(2).padLeft(16, '0').split('').reversed.join(),
      radix: 2,
    );
    fields.setUint16(offset, reflected, Endian.little);
  }

  writeChecksum(first + 2, first + 4, second - 2);
  writeChecksum(second + 2, second + 4, footer - 2);
  writeChecksum(footer + 10, 0, footer + 10);
  return bytes;
}

void main() {
  test(
    'live corner generates checked maps for neutral and edited positions',
    () {
      for (final x in [0.0, 0.5, 1.0]) {
        final map = ChristieWarpMap.buildLiveCorner(x);
        expect(ChristieWarpMap.parse(map.bytes).bytes.length, map.bytes.length);
        final data = ByteData.sublistView(map.bytes);
        final firstRow = data.getUint32(16, Endian.little) + 12;
        final start =
            data.getInt16(firstRow, Endian.little) +
            data.getUint16(firstRow + 4, Endian.little) /
                data.getUint16(firstRow + 2, Endian.little);
        expect(start, x);
      }
      expect(() => ChristieWarpMap.buildLiveCorner(2), throwsFormatException);
    },
  );

  test('C4TW rejects corrupt data and incorrect geometry size', () {
    final bytes = testMapBytes();
    expect(ChristieWarpMap.parse(bytes).bytes.length, bytes.length);
    bytes[70] ^= 1;
    expect(() => ChristieWarpMap.parse(bytes), throwsFormatException);
    expect(() => ChristieWarpMap.parse(Uint8List(15)), throwsFormatException);
    final wrongGeometry = testMapBytes();
    ByteData.sublistView(wrongGeometry).setUint32(8, 1920, Endian.little);
    expect(() => ChristieWarpMap.parse(wrongGeometry), throwsFormatException);
  });

  test(
    'uploads a map once, checks activation, and protects occupied slots',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final driver = ChristieDriver();
      addTearDown(() async {
        driver.dispose();
        await server.close(force: true);
      });
      final map = ChristieWarpMap.parse(testMapBytes());
      final occupied = <int, String>{1: 'Original'};
      var active = 1;
      var markOccupiedDuringUpload = false;
      var uploads = 0;
      final saves = <int>[];
      server.serveChristie((request) async {
        if (request.uri.path == '/cgi-bin/upload') {
          uploads++;
          expect(request.uri.hasQuery, false);
          final boundary = request.headers.contentType!.parameters['boundary']!;
          final prefix = ascii.encode(
            '--$boundary\r\n'
            'Content-Disposition: form-data; name="filename"; filename="warp.C4TW"\r\n'
            'Content-Type: application/octet-stream\r\n\r\n',
          );
          final suffix = ascii.encode('\r\n--$boundary--\r\n');
          final body = await request.fold(
            BytesBuilder(copy: false),
            (buffer, chunk) => buffer..add(chunk),
          );
          final bytes = body.takeBytes();
          expect(request.contentLength, bytes.length);
          expect(bytes.sublist(0, prefix.length), prefix);
          expect(bytes.sublist(bytes.length - suffix.length), suffix);
          expect(
            bytes.sublist(prefix.length, bytes.length - suffix.length),
            map.bytes,
          );
          if (markOccupiedDuringUpload) occupied[3] = 'Other map';
          request.response.write('{"result":{"token":"upload_file_1234"}}');
        } else {
          final rpc =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          Object? result = true;
          switch (rpc['method']) {
            case 'session:connect':
              result = '/cgi-bin/c4jweb?SessionId=warp-test';
            case 'session:getNotifications':
              await Future<void>.delayed(const Duration(milliseconds: 10));
              result = [
                {
                  'method': 'status:notifyItems',
                  'params': [
                    {'group': 'CONF', 'idx': 0, 'value': 'D4K40-RGB'},
                  ],
                },
              ];
            case 'control:getProperties':
              result = {
                'enabled': true,
                'value': active,
                'list': [
                  for (final slot in occupied.entries)
                    {'idx': slot.key, 'text': slot.value},
                ],
              };
            case 'control:getAttributes':
              result = {'access': 2, 'type': 400};
            case 'geometry:getIndexList':
              result = [1, 2, 3, 4];
            case 'geometry:showSave':
              final params = rpc['params'] as Map;
              final slot = params['idx'] as int;
              expect(params, {
                'idx': slot,
                'name': slot == 4 ? 'Test Warp' : ChristieWarpMap.liveName,
                'srcName': 'upload_file_1234',
                'type': 'warp',
              });
              active = slot;
              occupied[active] = params['name'] as String;
              saves.add(active);
              result = null;
          }
          request.response.write(
            jsonEncode({'id': rpc['id'], 'result': result}),
          );
        }
        await request.response.close();
      });
      final node = ProjectorNode(
        id: 'warp-test',
        name: 'Christie',
        ipAddress: '127.0.0.1',
        port: server.port,
        brand: ProjectorBrand.christie,
        x: 0,
        y: 0,
      );
      expect(await driver.freeWarpSlots(node), [2, 3, 4]);
      await driver.applyWarpMap(node, map, 4, 'Test Warp');
      expect(active, 4);
      await expectLater(
        driver.applyWarpMap(node, map, 4, 'Again'),
        throwsStateError,
      );
      expect(uploads, 1);
      markOccupiedDuringUpload = true;
      await expectLater(
        driver.applyWarpMap(node, map, 3, 'Conflict'),
        throwsStateError,
      );
      expect(uploads, 2);
      markOccupiedDuringUpload = false;
      await driver.applyWarpMap(
        node,
        map,
        2,
        ChristieWarpMap.liveName,
        live: true,
      );
      expect(await driver.freeWarpSlots(node), isEmpty);
      expect(await driver.freeWarpSlots(node, live: true), [2]);
      await driver.applyWarpMap(
        node,
        map,
        2,
        ChristieWarpMap.liveName,
        live: true,
      );
      await expectLater(
        driver.applyWarpMap(node, map, 4, ChristieWarpMap.liveName, live: true),
        throwsStateError,
      );
      expect(saves, [4, 2, 2]);
    },
  );
}
