import 'dart:async';
import 'dart:ui';

import '../../../../core/services/christie_serial_protocol.dart';
import '../../domain/christie_twist_document.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_node.dart';
import 'christie_driver.dart';
import 'christie_twist_client.dart';

/// One entry reported by `(WRP+SLCT?L)` on a Christie projector.
class ChristieWarpSlotOption {
  const ChristieWarpSlotOption({
    required this.index,
    required this.label,
    required this.enabled,
  });

  final int index;
  final String label;
  final bool enabled;

  bool get isOff => index == 0;
}

/// Snapshot of a Christie projector's current warp slot selection & test grid.
class ChristieWarpSlotState {
  const ChristieWarpSlotState({
    required this.activeSlot,
    required this.options,
    required this.writable,
    this.testGridOn = false,
  });

  final int? activeSlot;
  final List<ChristieWarpSlotOption> options;
  final bool writable;
  final bool testGridOn;

  String get activeLabel {
    if (activeSlot == null) return 'Unknown';
    if (activeSlot == 0) return 'Off';
    final match = options.where((o) => o.index == activeSlot).firstOrNull;
    return match?.label ?? 'Slot $activeSlot';
  }
}

/// Abstract transport between the Christie Warp editor and a Christie projector.
///
/// Combines:
/// - **TCP 3003** native Christie Twist JSON-RPC 2.0 (device probe, live panel
///   resolution, `geometry:recall`, `sprites:*` on-screen reticle, and
///   `geometry:showSave` after HTTP `/cgi-bin/upload`).
/// - **TCP 3002** documented serial commands (`WRP+SLCT`, `ITP`).
/// - **HTTP 80** legacy `.c4tw` binary upload fallback for D4K40-RGB.
abstract interface class ChristieWarpTransport {
  /// Whether this transport supports native TCP port 3003 operations.
  bool get supportsLivePort3003;

  /// Human-readable status of the live warp transport.
  String get liveTransportSummary;

  /// Probes device capabilities & live panel resolution over TCP 3003.
  /// Returns `null` if TCP 3003 is unavailable on this projector/transport.
  Future<ChristieTwistDeviceInfo?> probeTwist3003(ProjectorNode node);

  /// Reads the projector's current `WRP+SLCT` slot list, active slot, and test
  /// grid state (`ITP`) over TCP 3002.
  Future<ChristieWarpSlotState> readSlotState(ProjectorNode node);

  /// Switches the projector's active warp mode/slot (`0` = Off, `1..N` = slot).
  Future<bool> selectSlot(ProjectorNode node, int slot);

  /// Turns the projector's alignment test grid (`ITP 1` / `ITP 0`) on or off.
  Future<bool> setTestGrid(ProjectorNode node, {required bool enabled});

  /// Recalls the saved warp grid from projector [slot] via TCP 3003
  /// `geometry:recall` + HTTP GET.
  Future<ChristieTwistGrid> recallSlotGrid(ProjectorNode node, int slot);

  /// Shows or moves the on-screen 11×11 alignment reticle over TCP 3003.
  Future<void> showReticle(ProjectorNode node, Offset point);

  /// Clears the on-screen alignment reticle over TCP 3003.
  Future<void> hideReticle(ProjectorNode node);

  /// Streams a live RBF grid update to the projector over TCP port 3003.
  Future<void> pushLiveGrid(ProjectorNode node, ChristieTwistGrid grid);

  /// Uploads and activates [grid] into [slot] on the projector via HTTP
  /// `/cgi-bin/upload` + TCP 3003 `geometry:showSave`.
  Future<void> saveGridToSlot(
    ProjectorNode node,
    ChristieTwistGrid grid, {
    required int slot,
    required String name,
  });

  /// Lists free HTTP C4TW slots (legacy D4K40 fallback).
  Future<List<int>> freeHttpC4twSlots(ProjectorNode node);

  /// Uploads and activates a compiled `.c4tw` file via HTTP port 80.
  Future<void> applyHttpC4twMap(
    ProjectorNode node,
    ChristieWarpMap map,
    int slot,
    String name,
  );

  /// Releases any open TCP 3003 session owned by this transport for [node].
  Future<void> disposeSession(ProjectorNode node);
}

/// Serial-only Christie warp transport (TCP 3002 + legacy HTTP C4TW).
/// Kept as a base class and lightweight fallback for tests.
class ChristieSerialWarpTransport implements ChristieWarpTransport {
  const ChristieSerialWarpTransport(this._driver);

  final ChristieDriver _driver;

  @override
  bool get supportsLivePort3003 => false;

  @override
  String get liveTransportSummary =>
      'TCP 3002 slot & test grid control active';

  @override
  Future<ChristieTwistDeviceInfo?> probeTwist3003(ProjectorNode node) async =>
      null;

  @override
  Future<ChristieWarpSlotState> readSlotState(ProjectorNode node) async {
    final wrp = await _driver.readControl(node, 'WRP+SLCT');
    final rawOptions = (wrp['list'] as List? ?? []).whereType<Map>();
    final options = <ChristieWarpSlotOption>[
      for (final item in rawOptions)
        if (item['idx'] is int)
          ChristieWarpSlotOption(
            index: item['idx'] as int,
            label: (item['idx'] == 0)
                ? 'Off'
                : (item['text']?.toString().trim().isNotEmpty == true
                      ? item['text'].toString().trim()
                      : 'Slot ${item['idx']}'),
            enabled: item['enabled'] != false,
          ),
    ];
    if (!options.any((o) => o.index == 0)) {
      options.insert(
        0,
        const ChristieWarpSlotOption(index: 0, label: 'Off', enabled: true),
      );
    }

    var testGridOn = false;
    try {
      final itp = await _driver.readControl(node, 'ITP');
      final val = itp['value'];
      testGridOn = val == 1 || val == 15;
    } catch (_) {}

    return ChristieWarpSlotState(
      activeSlot: wrp['value'] is int ? wrp['value'] as int : null,
      options: options,
      writable: wrp['enabled'] == true && wrp['access'] == 2,
      testGridOn: testGridOn,
    );
  }

  @override
  Future<bool> selectSlot(ProjectorNode node, int slot) async {
    final accepted = await _driver.setControl(node, 'WRP+SLCT', slot);
    if (!accepted) return false;
    try {
      final check = await _driver.readControl(node, 'WRP+SLCT');
      return check['value'] == slot;
    } catch (_) {
      return accepted;
    }
  }

  @override
  Future<bool> setTestGrid(ProjectorNode node, {required bool enabled}) =>
      _driver.setControl(node, 'ITP', enabled ? 1 : 0);

  @override
  Future<ChristieTwistGrid> recallSlotGrid(ProjectorNode node, int slot) {
    throw UnsupportedError('Recall requires TCP 3003 Twist transport.');
  }

  @override
  Future<void> showReticle(ProjectorNode node, Offset point) async {}

  @override
  Future<void> hideReticle(ProjectorNode node) async {}

  @override
  Future<void> pushLiveGrid(ProjectorNode node, ChristieTwistGrid grid) {
    throw UnsupportedError('Live TCP 3003 warp requires Twist transport.');
  }

  @override
  Future<void> saveGridToSlot(
    ProjectorNode node,
    ChristieTwistGrid grid, {
    required int slot,
    required String name,
  }) {
    throw UnsupportedError('Direct slot save requires TCP 3003 Twist transport.');
  }

  @override
  Future<List<int>> freeHttpC4twSlots(ProjectorNode node) =>
      _driver.freeWarpSlots(node);

  @override
  Future<void> applyHttpC4twMap(
    ProjectorNode node,
    ChristieWarpMap map,
    int slot,
    String name,
  ) => _driver.applyWarpMap(node, map, slot, name);

  @override
  Future<void> disposeSession(ProjectorNode node) async {}
}

/// Full Christie warp transport combining TCP 3002 serial controls with the
/// native Christie Twist TCP 3003 JSON-RPC 2.0 + HTTP 80 upload/recall stack.
class ChristieTwist3003Transport extends ChristieSerialWarpTransport {
  ChristieTwist3003Transport(
    super.driver, {
    this.twistPort = kChristieTwistPort,
    this.httpPort,
  });

  final int twistPort;
  final int? httpPort;
  final Map<String, ChristieTwist3003Client> _clients = {};

  ChristieTwist3003Client _clientFor(ProjectorNode node) {
    final resolvedHttp =
        httpPort ??
        (node.port == kChristieSerialPort ? kChristieHttpPort : node.port);
    final key = '${node.ipAddress}:$twistPort/$resolvedHttp';
    return _clients.putIfAbsent(
      key,
      () => ChristieTwist3003Client(
        host: node.ipAddress,
        twistPort: twistPort,
        httpPort: resolvedHttp,
      ),
    );
  }

  @override
  bool get supportsLivePort3003 => true;

  @override
  String get liveTransportSummary =>
      'TCP $twistPort Christie Twist JSON-RPC 2.0 active';

  @override
  Future<ChristieTwistDeviceInfo?> probeTwist3003(ProjectorNode node) async {
    try {
      return await _clientFor(node).probeDevice();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ChristieTwistGrid> recallSlotGrid(ProjectorNode node, int slot) =>
      _clientFor(node).recallWarpGrid(slot);

  @override
  Future<void> showReticle(ProjectorNode node, Offset point) =>
      _clientFor(node).showReticle(point);

  @override
  Future<void> hideReticle(ProjectorNode node) =>
      _clientFor(node).hideReticle();

  @override
  Future<void> pushLiveGrid(ProjectorNode node, ChristieTwistGrid grid) =>
      saveGridToSlot(node, grid, slot: 1, name: 'Twist');

  @override
  Future<void> saveGridToSlot(
    ProjectorNode node,
    ChristieTwistGrid grid, {
    required int slot,
    required String name,
  }) => _clientFor(node).uploadAndSaveWarp(
    grid,
    slot: slot,
    name: name,
    fallbackPlatform: ChristieWarpProfile.forModel(node.effectiveModel).platform,
  );

  @override
  Future<void> disposeSession(ProjectorNode node) async {
    final resolvedHttp =
        httpPort ??
        (node.port == kChristieSerialPort ? kChristieHttpPort : node.port);
    final key = '${node.ipAddress}:$twistPort/$resolvedHttp';
    final client = _clients.remove(key);
    await client?.dispose();
  }
}
