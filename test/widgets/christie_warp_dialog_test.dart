import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:projector_grid/core/theme/app_theme.dart';
import 'package:projector_grid/features/workspace/domain/christie_twist_document.dart';
import 'package:projector_grid/features/workspace/domain/christie_warp_map.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_twist_client.dart';
import 'package:projector_grid/features/workspace/infrastructure/drivers/christie_warp_transport.dart';
import 'package:projector_grid/features/workspace/presentation/providers/project_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/twist_editor_dialog.dart';

import '../helpers/fake_protocol_service.dart';
import '../helpers/test_config_dir.dart';

class _FakeChristieWarpTransport implements ChristieWarpTransport {
  int activeSlot = 1;
  bool testGridOn = false;
  final List<int> selectedSlots = [];
  final List<bool> testGridChanges = [];
  final List<Offset> reticleMoves = [];
  int hideReticleCalls = 0;
  int disposeCalls = 0;
  final Map<int, ChristieTwistGrid> savedSlots = {};
  ChristieTwistGrid? recallGrid;

  @override
  bool get supportsLivePort3003 => true;

  @override
  String get liveTransportSummary => 'Fake TCP 3003 transport';

  @override
  Future<ChristieTwistDeviceInfo?> probeTwist3003(ProjectorNode node) async =>
      const ChristieTwistDeviceInfo(
        familyId: 70,
        modelName: 'Christie M 4K+25 RGB',
        width: 3840,
        height: 2400,
        geometryVersion: 6,
        spritesVersion: 3,
        warpIndices: [1, 2, 3, 4],
      );

  @override
  Future<ChristieWarpSlotState> readSlotState(ProjectorNode node) async =>
      ChristieWarpSlotState(
        activeSlot: activeSlot,
        writable: true,
        testGridOn: testGridOn,
        options: const [
          ChristieWarpSlotOption(index: 0, label: 'Off', enabled: true),
          ChristieWarpSlotOption(index: 1, label: 'Show Warp 1', enabled: true),
          ChristieWarpSlotOption(index: 2, label: 'Backup Warp', enabled: true),
        ],
      );

  @override
  Future<bool> selectSlot(ProjectorNode node, int slot) async {
    activeSlot = slot;
    selectedSlots.add(slot);
    return true;
  }

  @override
  Future<bool> setTestGrid(ProjectorNode node, {required bool enabled}) async {
    testGridOn = enabled;
    testGridChanges.add(enabled);
    return true;
  }

  @override
  Future<ChristieTwistGrid> recallSlotGrid(
    ProjectorNode node,
    int slot,
  ) async =>
      recallGrid ??
      ChristieTwistGrid.identity(
        columns: 3,
        rows: 3,
        width: 3840,
        height: 2400,
      ).movePoints({0}, const Offset(20, 20));

  @override
  Future<void> showReticle(ProjectorNode node, Offset point) async {
    reticleMoves.add(point);
  }

  @override
  Future<void> hideReticle(ProjectorNode node) async {
    hideReticleCalls++;
  }

  @override
  Future<void> pushLiveGrid(ProjectorNode node, ChristieTwistGrid grid) async {
    savedSlots[1] = grid;
  }

  @override
  Future<void> saveGridToSlot(
    ProjectorNode node,
    ChristieTwistGrid grid, {
    required int slot,
    required String name,
  }) async {
    savedSlots[slot] = grid;
    activeSlot = slot;
  }

  @override
  Future<List<int>> freeHttpC4twSlots(ProjectorNode node) async => [3, 4];

  @override
  Future<void> applyHttpC4twMap(
    ProjectorNode node,
    ChristieWarpMap map,
    int slot,
    String name,
  ) async {}

  @override
  Future<void> disposeSession(ProjectorNode node) async {
    disposeCalls++;
  }
}

void main() {
  final tempDir = useTempConfigDir();

  testWidgets(
    'ChristieWarpDialog probes TCP 3003, tracks reticle, recalls & sends slots, opens .twistx, and saves to project',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final twistFile = File('${tempDir().path}/rig.twistx');
      final sampleDoc = ChristieTwistDocument.single(
        name: 'Christie M 4K+25 RGB',
        ipAddress: '192.168.0.59',
        profile: ChristieWarpProfile.forModel('Christie M 4K+25 RGB'),
        grid: ChristieTwistGrid.identity(
          columns: 3,
          rows: 3,
          width: 3840,
          height: 2400,
        ).movePoints({0}, const Offset(18, 24)),
      );
      twistFile.writeAsStringSync(sampleDoc.toXmlString());

      final transport = _FakeChristieWarpTransport();
      const node = ProjectorNode(
        id: 'c1',
        name: 'M 4K+25 RGB',
        modelName: 'Christie M 4K+25 RGB',
        brand: ProjectorBrand.christie,
        ipAddress: '192.168.0.59',
        port: 3002,
        login: '',
        password: '',
        x: 0,
        y: 0,
        connectionStatus: ConnectionStatus.connected,
        powerStatus: PowerStatus.on,
      );

      final container = ProviderContainer(
        overrides: [
          protocolServiceProvider.overrideWithValue(FakeProtocolService()),
          projectOpenDialogProvider.overrideWithValue(
            ({
              required title,
              required filterLabel,
              required extension,
              initialDirectory,
            }) async => twistFile.path,
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(workspaceProvider.notifier).setNodes([node]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: ChristieWarpDialog(node: node, transport: transport),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // TCP 3003 probe updates live status banner & resolution (3840x2400)
      expect(find.text('Christie Warp & Twist'), findsOneWidget);
      expect(find.textContaining('3840×2400 · TruLife+'), findsOneWidget);
      expect(find.textContaining('TCP 3003 connected'), findsOneWidget);

      // Toggle alignment test grid over TCP 3002
      await tester.tap(find.byKey(const ValueKey('christie-warp-test-grid')));
      await tester.pumpAndSettle();
      expect(transport.testGridChanges, [true]);

      // Toggle on-screen reticle over TCP 3003
      await tester.tap(find.byKey(const ValueKey('christie-warp-reticle')));
      await tester.pumpAndSettle();
      expect(transport.reticleMoves, [const Offset(0, 0)]);

      // Recall directly pulls the currently selected target slot (Slot 1) with no extra popup
      await tester.tap(find.byKey(const ValueKey('christie-warp-recall')));
      await tester.pumpAndSettle();
      expect(transport.reticleMoves.last, const Offset(20, 20));

      // Switch target slot dropdown to empty Slot 3, then Recall resets canvas to flat 3x3
      await tester.tap(find.byKey(const ValueKey('christie-warp-target-slot')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Slot 3 (Empty)').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('christie-warp-recall')));
      await tester.pumpAndSettle();
      expect(transport.reticleMoves.last, Offset.zero);

      // Open .twistx file (let sequential File length + readAsString I/O complete)
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-open-twistx')),
      );
      await tester.tap(find.byKey(const ValueKey('christie-warp-open-twistx')));
      for (var i = 0; i < 6; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
      }
      await tester.pumpAndSettle();

      final xField = tester.widget<TextField>(
        find.byKey(const ValueKey('christie-warp-point-x')),
      );
      final yField = tester.widget<TextField>(
        find.byKey(const ValueKey('christie-warp-point-y')),
      );
      expect(xField.controller!.text, '18');
      expect(yField.controller!.text, '24');

      // Control grid presets are strictly 3×3, 5×5, 7×7, 9×9
      expect(find.text('3×3'), findsOneWidget);
      expect(find.text('5×5'), findsOneWidget);
      expect(find.text('7×7'), findsOneWidget);
      expect(find.text('9×9'), findsOneWidget);
      expect(find.text('2×2'), findsNothing);
      expect(find.text('17×17'), findsNothing);

      // Switch line-drawing & deformation mode between Bezier and Linear
      expect(
        find.byKey(const ValueKey('christie-warp-interpolation')),
        findsOneWidget,
      );
      expect(find.text('Bezier warped grid'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-interpolation')),
      );
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('christie-warp-interpolation')),
          matching: find.text('Linear'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Linear warped grid'), findsOneWidget);

      // Resample grid to 5x5 (uses active Linear interpolation)
      await tester.ensureVisible(find.text('5×5'));
      await tester.tap(find.text('5×5'));
      await tester.pumpAndSettle();

      // Apply directly to target slot 3 (empty — no overwrite prompt)
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-send-projector')),
      );
      await tester.tap(
        find.byKey(const ValueKey('christie-warp-send-projector')),
      );
      await tester.pumpAndSettle();
      expect(transport.savedSlots[3]?.columns, 5);
      expect(transport.savedSlots[3]?.rows, 5);
      expect(
        transport.savedSlots[3]?.interpolation,
        ChristieWarpInterpolation.linear,
      );

      // Save to .pgrid project
      await tester.tap(
        find.byKey(const ValueKey('christie-warp-save-project')),
      );
      await tester.pumpAndSettle();

      final savedGrid = container.read(workspaceProvider).single.christieWarp;
      expect(savedGrid, isNotNull);
      expect(savedGrid!.columns, 5);
      expect(savedGrid.rows, 5);
      expect(savedGrid.interpolation, ChristieWarpInterpolation.linear);
      expect(
        (savedGrid.points[0] - const Offset(18, 24)).distance,
        lessThan(0.1),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(transport.disposeCalls, 1);
      container.dispose();
    },
  );

  testWidgets(
    'ChristieWarpDialog Wall mode edits multiple projectors on shared canvas, switches tiles, and applies/saves all',
    (tester) async {
      tester.view.physicalSize = const Size(1500, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final transport = _FakeChristieWarpTransport();
      const leftNode = ProjectorNode(
        id: 'w1',
        name: 'Left 101',
        modelName: 'Christie M 4K+25 RGB',
        brand: ProjectorBrand.christie,
        ipAddress: '192.168.0.101',
        port: 3002,
        login: '',
        password: '',
        x: 0,
        y: 0,
        connectionStatus: ConnectionStatus.connected,
        powerStatus: PowerStatus.on,
      );
      const rightNode = ProjectorNode(
        id: 'w2',
        name: 'Right 102',
        modelName: 'Christie M 4K+25 RGB',
        brand: ProjectorBrand.christie,
        ipAddress: '192.168.0.102',
        port: 3002,
        login: '',
        password: '',
        x: 320,
        y: 0,
        connectionStatus: ConnectionStatus.connected,
        powerStatus: PowerStatus.on,
      );

      final container = ProviderContainer(
        overrides: [
          protocolServiceProvider.overrideWithValue(FakeProtocolService()),
        ],
      );
      addTearDown(container.dispose);
      container.read(workspaceProvider.notifier).setNodes([
        leftNode,
        rightNode,
      ]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.darkTheme,
            home: Scaffold(
              body: ChristieWarpDialog(
                node: leftNode,
                nodes: const [leftNode, rightNode],
                transport: transport,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Shared wall canvas & projector strip are visible
      expect(
        find.byKey(const ValueKey('christie-wall-warp-canvas')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('christie-wall-tab-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('christie-wall-tab-1')), findsOneWidget);

      // Edit point on Left 101 via typed X/Y
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-point-x')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('christie-warp-point-x')),
        '15',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      // Switch to Right 102 and edit point
      await tester.tap(find.byKey(const ValueKey('christie-wall-tab-1')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-point-y')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('christie-warp-point-y')),
        '25',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      // Toggle test grid on all wall projectors
      await tester.ensureVisible(
        find.byKey(const ValueKey('christie-warp-test-grid-all')),
      );
      await tester.tap(
        find.byKey(const ValueKey('christie-warp-test-grid-all')),
      );
      await tester.pumpAndSettle();
      expect(transport.testGridChanges.length, 2);

      // Save all to .pgrid project
      await tester.tap(
        find.byKey(const ValueKey('christie-warp-save-project')),
      );
      await tester.pumpAndSettle();

      final savedNodes = container.read(workspaceProvider);
      expect(savedNodes[0].christieWarp?.points[0].dx, 15);
      expect(savedNodes[1].christieWarp?.points[0].dy, 25);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(transport.disposeCalls, 2);
      container.dispose();
    },
  );
}
