import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:projector_grid/app/app.dart';
import 'package:projector_grid/core/services/panasonic_protocol_service.dart';
import 'package:projector_grid/core/theme/app_theme.dart';
import 'package:projector_grid/features/workspace/domain/projector_node.dart';
import 'package:projector_grid/features/workspace/presentation/providers/app_settings_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/project_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/protocol_service_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/selection_provider.dart';
import 'package:projector_grid/features/workspace/presentation/providers/workspace_provider.dart';
import 'package:projector_grid/features/workspace/presentation/screens/projects_screen.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/add_projector_dialog.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/christie_control_panel.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/control_bar/control_bar_parts.dart';
import 'package:projector_grid/features/workspace/presentation/widgets/edit_projector_dialog.dart';

import '../helpers/app_harness.dart';
import '../helpers/desktop_start_guard.dart';
import '../helpers/fake_protocol_service.dart';
import '../helpers/test_config_dir.dart';

void main() {
  final tempDir = useTempConfigDir();

  testWidgets('AddProjectorDialog switches defaults when selecting Christie', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final added = <List<Map<String, dynamic>>>[];
    final container = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => AddProjectorDialog(
                    existingIps: const [],
                    onAddProjectors: added.add,
                    loadInterfaces: () async => const [],
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Christie'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('add-ip')),
      '192.168.0.50',
    );
    await tester.pump();

    await tester.tap(find.widgetWithText(FilledButton, 'Add projector').first);
    await tester.pumpAndSettle();

    expect(added, hasLength(1));
    expect(added.single.single['ip'], '192.168.0.50');
    expect(added.single.single['brand'], 'christie');
    expect(added.single.single['port'], 3002);
    expect(added.single.single['login'], '');
    expect(added.single.single['password'], '');
  });

  testWidgets('EditProjectorDialog switches brand and calls onSaveWithBrand', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    ProjectorBrand? savedBrand;
    int? savedPort;
    final container = ProviderContainer(
      overrides: [
        protocolServiceProvider.overrideWithValue(FakeProtocolService()),
      ],
    );
    addTearDown(container.dispose);

    const node = ProjectorNode(
      id: 'n1',
      name: 'P1',
      ipAddress: '192.168.0.10',
      x: 0,
      y: 0,
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => EditProjectorDialog(
                    node: node,
                    existingIps: const {},
                    onSave: (_, _, _, _) {},
                    onSaveWithBrand: (_, port, _, _, brand) {
                      savedPort = port;
                      savedBrand = brand;
                    },
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Christie'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(savedBrand, ProjectorBrand.christie);
    expect(savedPort, 3002);

    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });

  testWidgets(
    'ControlBar switches to Christie General + customizable Panel and detects mixed brands',
    (tester) async {
      final fake = FakeProtocolService();
      await pumpApp(tester, fake);
      final container = appContainer(tester);
      container.read(workspaceProvider.notifier).setNodes([
        const ProjectorNode(
          id: 'c1',
          name: 'Christie 1',
          brand: ProjectorBrand.christie,
          ipAddress: '10.0.0.2',
          port: 3002,
          x: 0,
          y: 0,
        ),
        const ProjectorNode(
          id: 'p1',
          name: 'Panasonic 1',
          ipAddress: '10.0.0.3',
          x: 200,
          y: 0,
        ),
      ]);

      container.read(selectionProvider.notifier).set({'c1'});
      await tester.pumpAndSettle();
      expect(find.byType(ChristieControlBar), findsOneWidget);
      // No nested Christie sub-tabs: Christie uses the main General | Panel tabs.
      expect(find.byKey(const ValueKey('christie-control-tabs')), findsNothing);
      expect(
        find.descendant(
          of: find.byType(ChristieControlBar),
          matching: find.byType(ControlBarCard),
        ),
        findsWidgets,
      );

      // Lens shift & Throw ratio live directly on the General tab (like Panasonic).
      expect(find.text('Lens shift'), findsOneWidget);
      expect(find.byKey(const ValueKey('lens-throw-ratio')), findsOneWidget);

      // Switch to Panel tab: remaining Christie settings are customizable cards.
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('control-bar-tabs')),
          matching: find.text('Panel'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Light'), findsOneWidget);
      expect(find.text('Projector menus'), findsOneWidget);
      expect(find.text('Device & network'), findsOneWidget);

      // Collapse a Christie Panel card by tapping its fold chevron.
      await tester.tap(find.byKey(const ValueKey('panel-chevron-cc-1')));
      await tester.pumpAndSettle();
      expect(find.text('3 items'), findsOneWidget);

      // Enter Edit mode via Panel menu and verify New card + Add command controls.
      await tester.tap(find.byKey(const ValueKey('panel-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('panel-menu-edit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panel-new-card')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('panel-add-command-cc-2')),
        findsOneWidget,
      );

      // Exit Edit mode and verify Search Panel finds Christie settings.
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('panel-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('panel-menu-search')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('panel-find-field')),
        'twist',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panel-result-cc-2')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('panel-find-close')));
      await tester.pumpAndSettle();

      // Switch back to General before selecting mixed brands.
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('control-bar-tabs')),
          matching: find.text('General'),
        ),
      );
      await tester.pumpAndSettle();

      container.read(selectionProvider.notifier).set({'c1', 'p1'});
      await tester.pumpAndSettle();
      expect(find.byType(ChristieControlBar), findsNothing);
      expect(find.text('Mixed brands selected'), findsOneWidget);
    },
  );

  test(
    'ProjectStateNotifier persists ProjectorBrand in .pgrid files',
    () async {
      final projectFile = File('${tempDir().path}/brand_test.pgrid');
      await projectFile.writeAsString(
        jsonEncode({
          'version': 2,
          'groups': [],
          'nodes': [
            {
              'id': 'c1',
              'name': 'Griffyn',
              'brand': 'christie',
              'ipAddress': '10.0.0.10',
              'port': 3002,
              'login': '',
              'password': '',
              'x': 20.0,
              'y': 40.0,
            },
          ],
        }),
      );

      final container = ProviderContainer(
        overrides: [
          protocolServiceProvider.overrideWithValue(FakeProtocolService()),
        ],
      );
      addTearDown(container.dispose);

      await container
          .read(projectStateProvider.notifier)
          .openProject(projectFile.path);
      final nodes = container.read(workspaceProvider);
      expect(nodes, hasLength(1));
      expect(nodes.single.brand, ProjectorBrand.christie);
      expect(nodes.single.port, 3002);
    },
  );

  testWidgets(
    'ProjectsScreen shows at startup when enabled and opens workspace',
    (tester) async {
      guardDesktopStartsOfThisTest();
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowManagerChannel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowManagerChannel,
          null,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            protocolServiceProvider.overrideWithValue(FakeProtocolService()),
          ],
          child: const MyApp(showProjectsOnStartup: true),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ProjectsScreen), findsOneWidget);
      expect(find.text('Projector Grid'), findsOneWidget);

      await tester.tap(find.text('New Project'));
      await tester.pumpAndSettle();

      expect(find.byType(ProjectsScreen), findsNothing);
      expect(find.text('File'), findsOneWidget);
    },
  );

  test('AppSettings.isLocalProject validates startup project path', () {
    final valid = Platform.isWindows
        ? r'C:\shows\rig.pgrid'
        : '/shows/rig.pgrid';
    expect(AppSettings.isLocalProject(valid), isTrue);
    expect(AppSettings.isLocalProject('relative.pgrid'), isFalse);
    expect(AppSettings.isLocalProject(r'\\server\share\rig.pgrid'), isFalse);
  });

  test('PanasonicProtocolService.activeLampCount parses QLS values', () {
    expect(PanasonicProtocolService.activeLampCount('0'), 0);
    expect(PanasonicProtocolService.activeLampCount('1'), 4);
    expect(PanasonicProtocolService.activeLampCount('2'), 2);
    expect(PanasonicProtocolService.activeLampCount('3'), 2);
    expect(PanasonicProtocolService.activeLampCount('4'), 3);
    expect(PanasonicProtocolService.activeLampCount('8'), 1);
    expect(PanasonicProtocolService.activeLampCount('QLS=1'), 4);
    expect(PanasonicProtocolService.activeLampCount('ER401'), -1);
  });
}
