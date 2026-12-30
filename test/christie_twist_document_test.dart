import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/christie_twist_document.dart';
import 'package:projector_grid/features/workspace/domain/christie_warp_map.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/presentation/providers/project_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';

import 'helpers/fake_protocol_service.dart';
import 'helpers/test_config_dir.dart';

const _multiProjectorTwistx = '''<?xml version="1.0" encoding="UTF-8"?>
<TwistConfiguration version="2.12.0" build="2.15.0.43055" licenseInfo="3" lowestLicenseTier="0" xmlns="http://www.christiedigital.com/warping" lastModifiedTime="2026-12-06_16-16-54" lastModifiedBy="Twist">
    <Projector Width="4096" Height="2160" WarpContinuityMode="false" PortraitMode="0">
        <device type='D4K' name='D4K' UID='D4K***54:10:ec:bb:c5:d6' password='' version='1.0'>
            <id>D4K40-RGB-495187011</id>
            <connection type='ETHERNET'>
                <address>192.168.0.101</address>
                <port>3003</port>
            </connection>
        </device>
        <GlobalIntensity>1.000000</GlobalIntensity>
    </Projector>
    <Projector Width="4096" Height="2160" WarpContinuityMode="false" PortraitMode="0">
        <device type='D4K' name='D4K' UID='D4K***d8:47:8f:93:71:cd' password='' version='1.0'>
            <id>Griffyn-4K50-RGB-564193007</id>
            <connection type='ETHERNET'>
                <address>192.168.0.205</address>
                <port>3003</port>
            </connection>
        </device>
        <GlobalIntensity>1.000000</GlobalIntensity>
    </Projector>
    <Configuration Name="Twist" WarpLocation="1" BlendLocation="1" BlackLevelLocation="-2">
        <Set ProjectorUID="D4K***54:10:ec:bb:c5:d6" Width="4096" Height="2160" Name="D4K40-RGB_101" CanvasPosX="0" CanvasPosY="0">
            <RBFWarp>
                <Tiling enabled="false" applyWarpShift="false">
                    <InputWindowSize width="4096" height="2160"/>
                    <InputWindowPosition x="0" y="0"/>
                </Tiling>
                <RadialBasisFunction rows='3' cols='3' width='4096' height='2160'>
                    <point x='12' y='23' orgX='0' orgY='0'/>
                    <point x='2043' y='6' orgX='2048' orgY='0'/>
                    <point x='4093' y='0' orgX='4096' orgY='0'/>
                    <point x='20' y='1090' orgX='0' orgY='1080'/>
                    <point x='2046' y='1080' orgX='2048' orgY='1080'/>
                    <point x='4095' y='1074' orgX='4096' orgY='1080'/>
                    <point x='26' y='2160' orgX='0' orgY='2160'/>
                    <point x='2049' y='2155' orgX='2048' orgY='2160'/>
                    <point x='4101' y='2156' orgX='4096' orgY='2160'/>
                </RadialBasisFunction>
                <GainCorrection value="false"/>
            </RBFWarp>
            <BlendInfo>
                <PlanarLeft>0</PlanarLeft>
            BlankManualBlend<CustomLayoutFile></CustomLayoutFile>
            </BlendInfo>
            <BrightnessUniformity GlobalIntensity='1'>0 0 1</BrightnessUniformity>
        </Set>
        <Set ProjectorUID="D4K***d8:47:8f:93:71:cd" Width="4096" Height="2160" Name="Griffyn 4K50-RGB_205" CanvasPosX="4" CanvasPosY="0">
            <RBFWarp>
                <RadialBasisFunction rows='3' cols='3' width='4096' height='2160'>
                    <point x='-11' y='-7' orgX='0' orgY='0'/>
                    <point x='2045' y='-6' orgX='2048' orgY='0'/>
                    <point x='4097' y='-8' orgX='4096' orgY='0'/>
                    <point x='-6' y='1076' orgX='0' orgY='1080'/>
                    <point x='2046.37' y='1073.37' orgX='2048' orgY='1080'/>
                    <point x='4096' y='1070' orgX='4096' orgY='1080'/>
                    <point x='-4' y='2155' orgX='0' orgY='2160'/>
                    <point x='2047' y='2153' orgX='2048' orgY='2160'/>
                    <point x='4097' y='2150' orgX='4096' orgY='2160'/>
                </RadialBasisFunction>
                <GainCorrection value="false"/>
            </RBFWarp>
        </Set>
    </Configuration>
</TwistConfiguration>
''';

void main() {
  final tempDir = useTempConfigDir();

  group('ChristieWarpProfile', () {
    test(
      'detects native resolutions and platforms for all 5 target families',
      () {
        final m4k = ChristieWarpProfile.forModel('Christie M 4K25 RGB');
        expect(m4k.nativeWidth, 3840);
        expect(m4k.nativeHeight, 2160);
        expect(m4k.platform, ChristieWarpPlatform.truLifePlus);
        expect(m4k.twistPort, 3003);

        final m4kPlus = ChristieWarpProfile.forModel('Christie M 4K+25 RGB');
        expect(m4kPlus.family, 'M 4K+25 RGB');
        expect(m4kPlus.nativeWidth, 3840);
        expect(m4kPlus.nativeHeight, 2400);
        expect(m4kPlus.platform, ChristieWarpPlatform.truLifePlus);

        final g35 = ChristieWarpProfile.forModel('Griffyn 4K35-RGB');
        expect(g35.nativeWidth, 4096);
        expect(g35.nativeHeight, 2160);
        expect(g35.platform, ChristieWarpPlatform.truLifePlus);

        final g50 = ChristieWarpProfile.forModel('Griffyn 4K50-RGB');
        expect(g50.family, 'Griffyn 4K50-RGB');
        expect(g50.nativeWidth, 4096);
        expect(g50.platform, ChristieWarpPlatform.truLifePlus);

        final d4k = ChristieWarpProfile.forModel('D4K40-RGB');
        expect(d4k.nativeWidth, 4096);
        expect(d4k.platform, ChristieWarpPlatform.truLife);
        expect(d4k.supportsHttpC4tw, isTrue);

        final boxer4k = ChristieWarpProfile.forModel('Boxer 4K30');
        expect(boxer4k.nativeWidth, 4096);
        expect(boxer4k.platform, ChristieWarpPlatform.truLife);

        final boxer2k = ChristieWarpProfile.forModel('Boxer 2K30');
        expect(boxer2k.nativeWidth, 2048);
        expect(boxer2k.nativeHeight, 1080);
      },
    );
  });

  group('ChristieTwistGrid', () {
    test('moves, mirrors, detects folds, resamples smoothly via RBF, and round-trips JSON', () {
      final base = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 4096,
        height: 2160,
      );
      expect(base.isIdentity, isTrue);
      expect(base.hasFoldedCells, isFalse);

      final moved = base.movePoints({0}, const Offset(20.5, -12.25));
      expect(moved.isIdentity, isFalse);
      expect(moved.points[0], const Offset(20.5, -12.25));
      expect(moved.deltaAt(0), const Offset(20.5, -12.25));

      // RBF resampling 3x3 -> 5x5 preserves existing control points closely
      final denser = moved.resample(5, 5);
      expect(denser.columns, 5);
      expect(denser.rows, 5);
      expect(
        (denser.points[0] - const Offset(20.5, -12.25)).distance,
        lessThan(0.05),
      );
      expect(
        (denser.points[denser.indexOf(4, 4)] - const Offset(4096, 2160))
            .distance,
        lessThan(0.05),
      );

      // Mirror horizontally moves top-left shift to top-right
      final mirrored = moved.mirrorHorizontal();
      expect(mirrored.points[2], const Offset(4096 - 20.5, -12.25));

      // Fold detection catches inverted quads
      final folded = base.setPoint(0, const Offset(3000, 1500));
      expect(folded.hasFoldedCells, isTrue);
      expect(folded.firstFoldedPointIndex, 0);

      // JSON round-trip
      final restored = ChristieTwistGrid.fromJson(moved.toJson());
      expect(restored, moved);
    });

    test(
      'matches Christie Twist 2.15 3x3 -> 5x5 cubic RBF resample on 3840x2400',
      () {
        // Captured from Christie M 4K+25 RGB (m25.twistx): (0,0) -> (20,20) on 3x3,
        // then resampled to 5x5 inside Twist 2.15.
        final g3 = ChristieTwistGrid.identity(
          columns: 3,
          rows: 3,
          width: 3840,
          height: 2400,
        ).movePoints({0}, const Offset(20, 20));
        final g5 = g3.resample(5, 5);
        expect((g5.points[g5.indexOf(1, 0)].dx - 968.19).abs(), lessThan(0.02));
        expect((g5.points[g5.indexOf(1, 0)].dy - 8.19).abs(), lessThan(0.02));
        expect((g5.points[g5.indexOf(0, 1)].dx - 8.52).abs(), lessThan(0.02));
        expect((g5.points[g5.indexOf(0, 1)].dy - 608.52).abs(), lessThan(0.02));
        expect(
          (g5.points[g5.indexOf(3, 0)].dx - 2878.72).abs(),
          lessThan(0.02),
        );
        expect(
          (g5.points[g5.indexOf(3, 0)].dy - (-1.28)).abs(),
          lessThan(0.02),
        );
      },
    );

    test('serializes and parses TruLife+ JSON+XML warp payloads and legacy C4TW recall bytes', () {
      final grid = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 3840,
        height: 2400,
      ).movePoints({0}, const Offset(20, 20));

      final payload = grid.toTruLifePlusWarpPayload();
      expect(
        payload,
        startsWith(
          '{"whiteWarp":{"algorithm":"tps","width":3840,"height":2400,"numPoints":9,',
        ),
      );
      expect(payload, contains('}}\x1c<RBFWarp>'));
      expect(payload, contains("<point x='20' y='20' orgX='0' orgY='0'/>"));

      final reparsed = ChristieTwistGrid.parseRecallBytes(
        Uint8List.fromList(utf8.encode(payload)),
      );
      expect(reparsed, grid);

      // Bare JSON without <RBFWarp> also parses cleanly
      final jsonOnly = payload.substring(0, payload.indexOf('\x1c<RBFWarp>'));
      expect(ChristieTwistGrid.parseTruLifePlusWarpPayload(jsonOnly), grid);

      // Proportional resolution scaling maps 3840x2160 -> 3840x2400 accurately
      final uhd = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 3840,
        height: 2160,
      ).movePoints({0}, const Offset(20, 18));
      final scaled = uhd.scaledToResolution(3840, 2400);
      expect(scaled.width, 3840);
      expect(scaled.height, 2400);
      expect(scaled.points[0], const Offset(20, 20));
      expect(scaled.points[8], const Offset(3840, 2400));

      // Legacy binary D4K40 C4TW (UTF-16LE embedded <RBFWarp>) parses cleanly
      final binaryMap = ChristieWarpMap.buildLiveCorner(0.75);
      final fromBinary = ChristieTwistGrid.parseRecallBytes(binaryMap.bytes);
      expect(fromBinary.columns, 3);
      expect(fromBinary.rows, 3);
      expect(fromBinary.width, 4096);
      expect(fromBinary.height, 2160);
      expect((fromBinary.points[0].dx - 0.75).abs(), lessThan(0.01));

      // Dense 17x17 and 33x33 grids compile rapidly to valid C4TW via Catmull-Rom
      final dense33 = grid.resample(33, 33);
      expect(dense33.columns, 33);
      expect(dense33.rows, 33);
      final denseMap = ChristieWarpMap.fromGrid(
        ChristieTwistGrid.identity(
          columns: 17,
          rows: 17,
          width: 2048,
          height: 1080,
        ).movePoints({0}, const Offset(15, 12)),
      );
      expect(() => ChristieWarpMap.parse(denseMap.bytes), returnsNormally);
    });

    test('Linear vs Bezier interpolation changes surface deformation, resampling, C4TW map, and round-trips', () {
      final bezier = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 3840,
        height: 2400,
      ).movePoints({0}, const Offset(20, 20));
      final linear = bezier.withInterpolation(ChristieWarpInterpolation.linear);

      // Linear resampling is exact straight-line interpolation with zero overshoot
      final lin5 = linear.resample(5, 5);
      expect(lin5.interpolation, ChristieWarpInterpolation.linear);
      expect(lin5.points[lin5.indexOf(1, 0)], const Offset(970, 10));
      expect(lin5.points[lin5.indexOf(0, 1)], const Offset(10, 610));
      expect(lin5.points[lin5.indexOf(3, 0)], const Offset(2880, 0));

      // Bezier resampling differs smoothly and exhibits spline curvature
      final bez5 = bezier.resample(5, 5);
      expect(bez5.interpolation, ChristieWarpInterpolation.bezier);
      expect(bez5.points[bez5.indexOf(3, 0)].dy, lessThan(-0.5));

      // Compiled C4TW maps are both valid and produce different deformation tables
      final smallBez = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 2048,
        height: 1080,
      ).movePoints({0}, const Offset(40, 30));
      final smallLin = smallBez.withInterpolation(
        ChristieWarpInterpolation.linear,
      );
      final mapBez = ChristieWarpMap.fromGrid(smallBez);
      final mapLin = ChristieWarpMap.fromGrid(smallLin);
      expect(() => ChristieWarpMap.parse(mapBez.bytes), returnsNormally);
      expect(() => ChristieWarpMap.parse(mapLin.bytes), returnsNormally);
      expect(mapLin.bytes, isNot(equals(mapBez.bytes)));

      // Recall from binary C4TW preserves Linear interpolation mode
      final recalled = ChristieTwistGrid.parseRecallBytes(mapLin.bytes);
      expect(recalled.interpolation, ChristieWarpInterpolation.linear);
      expect(recalled, smallLin);

      // JSON and .twistx round-trip Linear interpolation mode
      final fromJson = ChristieTwistGrid.fromJson(smallLin.toJson());
      expect(fromJson, smallLin);
      expect(fromJson.interpolation, ChristieWarpInterpolation.linear);

      final doc = ChristieTwistDocument.single(
        name: 'Boxer',
        ipAddress: '192.168.0.20',
        profile: ChristieWarpProfile.forModel('Boxer 2K'),
        grid: smallLin,
      );
      final reparsedDoc = ChristieTwistDocument.parse(doc.toXmlString());
      expect(
        reparsedDoc.sets.single.grid.interpolation,
        ChristieWarpInterpolation.linear,
      );
      expect(reparsedDoc.sets.single.grid, smallLin);
    });
  });

  group('ChristieTwistDocument', () {
    test(
      'parses multi-projector .twistx, matches by IP, and saves losslessly',
      () {
        final doc = ChristieTwistDocument.parse(_multiProjectorTwistx);
        expect(doc.sets, hasLength(2));
        expect(doc.sets[0].name, 'D4K40-RGB_101');
        expect(doc.sets[0].projector?.address, '192.168.0.101');
        expect(doc.sets[0].projector?.port, 3003);
        expect(doc.sets[1].name, 'Griffyn 4K50-RGB_205');
        expect(doc.sets[1].projector?.address, '192.168.0.205');
        expect(doc.sets[1].grid.points[0], const Offset(-11, -7));
        expect(doc.sets[1].grid.points[4], const Offset(2046.37, 1073.37));

        expect(doc.bestSetIndexFor(ipAddress: '192.168.0.205'), 1);
        expect(doc.bestSetIndexFor(ipAddress: '192.168.0.101'), 0);
        expect(
          doc.bestSetIndexFor(ipAddress: '10.0.0.1', serialNumber: '564193007'),
          1,
        );

        // Edit only set 1 (resample to 5x5) and re-serialize: set 0 and its
        // BlendInfo / BrightnessUniformity remain completely intact.
        final editedGrid = doc.sets[1].grid.resample(5, 5).movePoints({
          0,
        }, const Offset(5, 5));
        final updatedXml = doc.withSetGrid(1, editedGrid).toXmlString();
        expect(updatedXml, contains('BrightnessUniformity'));
        expect(updatedXml, contains('BlankManualBlend'));

        final reparsed = ChristieTwistDocument.parse(updatedXml);
        expect(reparsed.sets, hasLength(2));
        expect(reparsed.sets[0].grid, doc.sets[0].grid);
        expect(reparsed.sets[1].grid, editedGrid);
      },
    );

    test('generates a standalone valid .twistx from scratch', () {
      final grid = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 3840,
        height: 2160,
      ).movePoints({4}, const Offset(15, -10));
      final doc = ChristieTwistDocument.single(
        name: 'M 4K25 RGB',
        ipAddress: '192.168.0.55',
        profile: ChristieWarpProfile.forModel('M 4K25 RGB'),
        grid: grid,
      );
      final xml = doc.toXmlString();
      final reparsed = ChristieTwistDocument.parse(xml);
      expect(reparsed.sets.single.projector?.address, '192.168.0.55');
      expect(reparsed.sets.single.projector?.port, 3003);
      expect(reparsed.sets.single.grid, grid);
    });

    test('infers wall grid coordinates and generates standalone multi-projector .twistx', () {
      final positions = ChristieTwistDocument.inferWallPositions([
        (x: 400, y: 200),
        (x: 0, y: 0),
        (x: 400, y: 10),
        (x: 0, y: 210),
      ]);
      expect(positions[1], (col: 0, row: 0));
      expect(positions[2], (col: 1, row: 0));
      expect(positions[3], (col: 0, row: 1));
      expect(positions[0], (col: 1, row: 1));

      final g1 = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 4096,
        height: 2160,
      ).movePoints({0}, const Offset(12, 8));
      final g2 = ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 4096,
        height: 2160,
      ).movePoints({8}, const Offset(-10, -6));
      final multi = ChristieTwistDocument.multi(
        planarHOverlap: 15.0,
        planarVOverlap: 10.0,
        sets: [
          ChristieTwistSet(
            index: 0,
            uid: 'D4K***00:00:00:00:00:01',
            name: 'Left',
            grid: g1,
            canvasPosX: 0,
            canvasPosY: 0,
            projector: const ChristieTwistProjectorMeta(
              uid: 'D4K***00:00:00:00:00:01',
              id: 'Left',
              deviceType: 'D4K',
              address: '192.168.0.101',
              port: 3003,
              width: 4096,
              height: 2160,
            ),
          ),
          ChristieTwistSet(
            index: 1,
            uid: 'D4K***00:00:00:00:00:02',
            name: 'Right',
            grid: g2,
            canvasPosX: 1,
            canvasPosY: 0,
            projector: const ChristieTwistProjectorMeta(
              uid: 'D4K***00:00:00:00:00:02',
              id: 'Right',
              deviceType: 'D4K',
              address: '192.168.0.102',
              port: 3003,
              width: 4096,
              height: 2160,
            ),
          ),
        ],
      );
      final parsed = ChristieTwistDocument.parse(multi.toXmlString());
      expect(parsed.sets, hasLength(2));
      expect(parsed.planarHOverlap, 15.0);
      expect(parsed.sets[0].canvasPosX, 0);
      expect(parsed.sets[1].canvasPosX, 1);
      expect(parsed.sets[0].grid, g1);
      expect(parsed.sets[1].grid, g2);
    });
  });

  test('ProjectStateNotifier persists christieWarp in .pgrid without affecting Panasonic nodes', () async {
    final grid = ChristieTwistGrid.identity(
      columns: 3,
      rows: 3,
      width: 4096,
      height: 2160,
    ).movePoints({0}, const Offset(12, 23));

    final container = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
      ],
    );
    addTearDown(container.dispose);

    final ws = container.read(workspaceProvider.notifier);
    ws.setNodes([
      const ProjectorNode(
        id: 'c1',
        name: 'Griffyn 4K50-RGB',
        brand: ProjectorBrand.christie,
        ipAddress: '192.168.0.104',
        port: 3002,
        login: '',
        password: '',
        x: 0,
        y: 0,
      ),
      const ProjectorNode(
        id: 'p1',
        name: 'PT-RQ25K',
        ipAddress: '192.168.0.10',
        x: 200,
        y: 0,
      ),
    ]);
    ws.setChristieWarp('c1', grid);

    final path = '${tempDir().path}/christie_warp_project.pgrid';
    final saveContainer = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
        projectSaveDialogProvider.overrideWithValue(
          ({
            required title,
            required defaultName,
            required filterLabel,
            required extension,
            initialDirectory,
          }) async => path,
        ),
      ],
    );
    addTearDown(saveContainer.dispose);
    saveContainer
        .read(workspaceProvider.notifier)
        .setNodes(container.read(workspaceProvider));
    expect(
      await saveContainer.read(projectStateProvider.notifier).saveProjectAs(),
      isTrue,
    );

    final raw =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    final rawNodes = (raw['nodes'] as List).cast<Map<String, dynamic>>();
    expect(rawNodes[0]['christieWarp'], isNotNull);
    expect(rawNodes[1].containsKey('christieWarp'), isFalse);

    final reopen = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
      ],
    );
    addTearDown(reopen.dispose);
    await reopen.read(projectStateProvider.notifier).openProject(path);
    final loaded = reopen.read(workspaceProvider);
    expect(loaded[0].christieWarp, grid);
    expect(loaded[1].christieWarp, isNull);
  });
}
