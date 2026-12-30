import 'dart:async';

import '../../../../core/services/christie_serial_client.dart';
import '../../../../core/services/christie_serial_protocol.dart';
import '../../../../core/services/projector_probe_result.dart';
import '../../domain/christie_input_info.dart';
import '../../domain/christie_network.dart';
import '../../domain/christie_warp_map.dart';
import '../../domain/projector_command.dart';
import '../../domain/projector_node.dart';
import '../../domain/projector_telemetry.dart';
import 'christie_twist_client.dart';
import 'christie_web_client.dart';
import 'projector_driver.dart';

export 'christie_web_client.dart' show validChristieValue;

class ChristieSignalUpdate {
  ChristieSignalUpdate(this.node, this.telemetry);
  final ProjectorNode node;
  final ProjectorTelemetry telemetry;
}

/// Christie projector driver using the official documented ASCII Serial
/// Protocol over TCP port 3002 (`ChristieSerialClient`).
///
/// - Requires **no login or password** by default (optional `(UID)` login if
///   credentials are configured on the node).
/// - Reads telemetry strictly by stable numeric status indices (`SST+CONF`,
///   `SST+SYST`, `SST+TEMP`, `SST+SIGN`, `SST+ALRM`), independent of the
///   projector's UI language.
/// - Supports native relative lens stepping (`LMV+*STP`) and continuous
///   press-and-hold motor movement (`LMV+*RUN` with keypad `K2`/`K3`/`K0`
///   fallback), plus absolute coordinate fallback for legacy models.
/// - Uses an optional HTTP port-80 helper ([ChristieWebClient]) exclusively
///   for binary `.c4tw` Twist warp uploads and firmware `menu:get` browsers.
class ChristieDriver implements ProjectorDriver {
  ChristieDriver({this.discoveryOnly = false});

  final bool discoveryOnly;
  final _signalUpdates = StreamController<ChristieSignalUpdate>.broadcast();
  Stream<ChristieSignalUpdate> get signalUpdates => _signalUpdates.stream;

  final Map<String, ChristieSerialClient> _serialClients = {};
  final Map<String, ChristieWebClient> _webClients = {};
  final Map<String, ChristieTwist3003Client> _twistClients = {};
  final Map<String, Map<int, String>> _inputLabels = {};
  final Map<String, bool> _activeKeypadMotion = {};
  bool _disposed = false;

  static const keystoneModes = ChristieWebClient.keystoneModes;
  static const keystoneCorners = ChristieWebClient.keystoneCorners;

  void retainNodes(Iterable<ProjectorNode> nodes) {
    final endpoints = {
      for (final n in nodes)
        if (n.brand == brand) n.id: n,
    };
    for (final id in _serialClients.keys.toList()) {
      final node = endpoints[id];
      if (node == null ||
          !_serialClients[id]!.matches(
            host: node.ipAddress,
            port: node.port,
            login: node.login,
            password: node.password,
          )) {
        _serialClients.remove(id)?.dispose();
        _inputLabels.remove(id);
      }
    }
    for (final id in _webClients.keys.toList()) {
      final node = endpoints[id];
      if (node == null || !_webClients[id]!.matches(node)) {
        _webClients.remove(id)?.dispose();
      }
    }
    for (final id in _twistClients.keys.toList()) {
      final node = endpoints[id];
      if (node == null || _twistClients[id]!.host != node.ipAddress) {
        unawaited(_twistClients.remove(id)?.dispose());
      }
    }
  }

  void dispose() {
    _disposed = true;
    for (final client in _serialClients.values) {
      client.dispose();
    }
    for (final client in _webClients.values) {
      client.dispose();
    }
    for (final client in _twistClients.values) {
      unawaited(client.dispose());
    }
    _serialClients.clear();
    _webClients.clear();
    _twistClients.clear();
    _inputLabels.clear();
    _activeKeypadMotion.clear();
    unawaited(_signalUpdates.close());
  }

  ChristieSerialClient _serial(ProjectorNode node) {
    final existing = _serialClients[node.id];
    if (existing != null &&
        existing.matches(
          host: node.ipAddress,
          port: node.port,
          login: node.login,
          password: node.password,
        )) {
      return existing;
    }
    existing?.dispose();
    _inputLabels.remove(node.id);
    return _serialClients[node.id] = ChristieSerialClient(
      host: node.ipAddress,
      port: node.port,
      login: node.login,
      password: node.password,
      connectTimeout: Duration(seconds: discoveryOnly ? 2 : 3),
      commandTimeout: Duration(seconds: discoveryOnly ? 2 : 3),
    );
  }

  ChristieWebClient _web(ProjectorNode node) {
    final existing = _webClients[node.id];
    if (existing != null && existing.matches(node)) return existing;
    existing?.dispose();
    return _webClients[node.id] = ChristieWebClient(node);
  }

  ChristieTwist3003Client _twist(ProjectorNode node) {
    final existing = _twistClients[node.id];
    if (existing != null && existing.host == node.ipAddress) return existing;
    if (existing != null) unawaited(existing.dispose());
    return _twistClients[node.id] = ChristieTwist3003Client(
      host: node.ipAddress,
    );
  }

  /// Queries live signal presence, resolution, refresh rate, and per-cable lock
  /// state for EVERY installed input on [node] via TCP 3003 `video:getInputInfo`.
  Future<List<ChristieInputInfo>> readAllInputSignals(
    ProjectorNode node,
  ) async {
    if (_disposed) return const [];
    try {
      final list = await _twist(node).getInputInfo();
      if (list.isNotEmpty) {
        final existing = _inputLabels[node.id];
        final mergedLabels = <int, String>{...?existing};
        for (final info in list) {
          final current = mergedLabels[info.idx];
          if (current == null ||
              ChristieInputInfo.isNumericOnlyLabel(current)) {
            mergedLabels[info.idx] = info.hardwareLabel;
          }
        }
        _inputLabels[node.id] = mergedLabels;
      }
      return list;
    } catch (_) {
      return const [];
    }
  }

  @override
  ProjectorBrand get brand => ProjectorBrand.christie;

  @override
  Future<ProbeResult> probe(ProjectorNode node) async {
    if (_disposed) return ProbeResult.offline;
    try {
      final client = _serial(node);
      final frame = await client.query('PWR');
      if (frame == null || frame.isError) return ProbeResult.offline;
      // On TruLife+ with Remote Access Level 1 (`RAL 1`), reads succeed without
      // login while every write is rejected with `ERR00116`. Report
      // unauthorized when no credentials were supplied so the user knows login
      // is required to control the projector.
      if (node.login.isEmpty && node.password.isEmpty) {
        final ral = await client.query('RAL');
        if (ral != null && !ral.isError && ral.firstInt == 1) {
          return ProbeResult.unauthorized;
        }
      }
      return ProbeResult.online;
    } on ChristieAuthException {
      return ProbeResult.unauthorized;
    } catch (_) {
      return ProbeResult.offline;
    }
  }

  @override
  Future<ProjectorTelemetry?> poll(ProjectorNode node) async {
    if (_disposed) return null;
    final client = _serial(node);
    try {
      final pwrFrame = await client.query('PWR');
      if (pwrFrame == null || pwrFrame.isError) return null;
      if (!discoveryOnly && node.login.isEmpty && node.password.isEmpty) {
        final ral = await client.query('RAL');
        if (ral != null && !ral.isError && ral.firstInt == 1) {
          return const ProjectorTelemetry(
            connectionStatus: ConnectionStatus.unauthorized,
          );
        }
      }
      final powerStatus =
          ChristieSerialProtocol.parsePower(pwrFrame) ?? PowerStatus.unknown;

      if (discoveryOnly) {
        final confFrames = await client.queryMulti('SST+CONF');
        final conf = confFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList();
        return ChristieSerialProtocol.buildTelemetry(
          powerStatus: powerStatus,
          shutterStatus: node.shutterStatus,
          shutterKnown: false,
          connectionStatus: ConnectionStatus.connected,
          input: '-',
          conf: conf,
          syst: const [],
          temp: const [],
          sign: const [],
          alrm: const [],
        );
      }

      final shuFrame = await client.query('SHU');
      final shutter = ChristieSerialProtocol.parseShutter(shuFrame);
      final sinFrame = await client.query('SIN');
      final selectedInput = sinFrame?.firstInt;

      var labels = _inputLabels[node.id];
      if (labels == null || labels.isEmpty) {
        final optionFrames = await client.queryMulti('SIN', suffix: 'L');
        labels = {
          for (final opt in optionFrames
              .map(ChristieSerialProtocol.parseListOption)
              .nonNulls)
            opt.index: opt.label,
        };
        if (labels.isNotEmpty) _inputLabels[node.id] = labels;
      }

      final confFrames = await client.queryMulti('SST+CONF');
      final systFrames = await client.queryMulti('SST+SYST');
      final tempFrames = await client.queryMulti('SST+TEMP');
      final signFrames =
          powerStatus == PowerStatus.standby ||
              powerStatus == PowerStatus.cooling
          ? const <ChristieFrame>[]
          : await client.queryMulti('SST+SIGN');
      final alrmFrames = await client.queryMulti('SST+ALRM');

      final inputLabel = selectedInput == null
          ? '-'
          : labels[selectedInput] ?? '$selectedInput';

      return ChristieSerialProtocol.buildTelemetry(
        powerStatus: powerStatus,
        shutterStatus: shutter ?? node.shutterStatus,
        shutterKnown: shutter != null,
        connectionStatus: ConnectionStatus.connected,
        input: inputLabel,
        conf: confFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList(),
        syst: systFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList(),
        temp: tempFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList(),
        sign: signFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList(),
        alrm: alrmFrames
            .map(ChristieSerialProtocol.parseStatusEntry)
            .nonNulls
            .toList(),
      );
    } on ChristieAuthException {
      return const ProjectorTelemetry(
        connectionStatus: ConnectionStatus.unauthorized,
      );
    } catch (_) {
      return null;
    }
  }

  Future<ProjectorTelemetry?> refreshTelemetry(ProjectorNode node) => poll(node);

  /// Lightweight TCP 3002 signal query (`(SST+SIGN?)`) for 2-second Signal
  /// Watch polling without running a full telemetry cycle.
  Future<String?> querySignal(ProjectorNode node) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final frames = await _serial(node).queryMulti('SST+SIGN');
      final entries = frames
          .map(ChristieSerialProtocol.parseStatusEntry)
          .nonNulls
          .toList();
      if (entries.isEmpty) return null;
      return ChristieSerialProtocol.parseSignal(entries);
    } catch (_) {
      return null;
    }
  }

  /// Lightweight TCP 3002 power query (`(PWR?)`) to confirm signal loss.
  Future<PowerStatus?> queryPower(ProjectorNode node) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final frame = await _serial(node).query('PWR');
      return ChristieSerialProtocol.parsePower(frame);
    } catch (_) {
      return null;
    }
  }

  /// Lightweight TCP 3002 shutter query (`(SHU?)`) for shutter toggle & settle.
  Future<ShutterStatus?> queryShutter(ProjectorNode node) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final frame = await _serial(node).query('SHU');
      return ChristieSerialProtocol.parseShutter(frame);
    } catch (_) {
      return null;
    }
  }

  /// Lightweight TCP 3002 input query (`(SIN?)`).
  Future<String?> queryInput(ProjectorNode node) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final client = _serial(node);
      final sinFrame = await client.query('SIN');
      final selected = sinFrame?.firstInt;
      if (selected == null) return null;
      var labels = _inputLabels[node.id];
      if (labels == null || !labels.containsKey(selected)) {
        final optionFrames = await client.queryMulti('SIN', suffix: 'L');
        labels = {
          for (final opt in optionFrames
              .map(ChristieSerialProtocol.parseListOption)
              .nonNulls)
            opt.index: opt.label,
        };
        if (labels.isNotEmpty) _inputLabels[node.id] = labels;
      }
      return labels[selected] ?? '$selected';
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> sendCommand(ProjectorNode node, ProjectorCommand command) async {
    if (_disposed || node.brand != brand) return false;
    final client = _serial(node);
    switch (command) {
      case ProjectorCommand.powerOn:
        // Real TruLife+ firmware queues serial replies for ~2s right after
        // `(PWR 1)`, so allow a generous 6s timeout for the ACK fence.
        return client.set('PWR', 1, const Duration(seconds: 6));
      case ProjectorCommand.powerOff:
        return client.set('PWR', 0, const Duration(seconds: 6));
      case ProjectorCommand.shutterOpen:
      case ProjectorCommand.shutterClose:
        final target = command == ProjectorCommand.shutterOpen ? 0 : 1;
        final accepted = await client.set('SHU', target);
        if (!accepted) return false;
        // Confirm resulting shutter state over TCP 3002.
        for (var attempt = 0; attempt < 10; attempt++) {
          if (_disposed) return false;
          final frame = await client.query('SHU');
          if (frame?.firstInt == target) return true;
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        return true;
    }
  }

  // ── Native TCP 3002 control read / write ────────────────────────────────

  static const _boolControls = {'OSD', 'LCB+LOCK'};
  static const _actionControls = {'LCB+HOME', 'LCB'};
  static const _listControls = {'SIN', 'ITP', 'LAS+MODE', 'WRP+SLCT'};
  static const _stringControls = {'NET+ETH0', 'NET+SUB0', 'NET+GATE'};
  static const _numericControls = {
    'LAS+POWR': (min: 0, max: 1000),
    'LPP': (min: 50, max: 100),
    'LAS+REDP': (min: 0, max: 1000),
    'LAS+GRNP': (min: 0, max: 1000),
    'LAS+BLUP': (min: 0, max: 1000),
    'LHO': (min: -2050, max: 2050),
    'LVO': (min: -2050, max: 2050),
    'FCS': (min: -1050, max: 1050),
    'ZOM': (min: -1050, max: 1050),
  };

  /// Reads a Christie control over TCP 3002 and returns the standard descriptor
  /// map (`code`, `type`, `value`, `min`, `max`, `list`, `enabled`, `access`).
  Future<Map<String, dynamic>> readControl(
    ProjectorNode node,
    String code,
  ) async {
    if (_disposed || node.brand != brand) {
      throw StateError('Christie unavailable');
    }
    final upper = code.toUpperCase();
    final client = _serial(node);

    if (_actionControls.contains(upper)) {
      var enabled = true;
      try {
        final pwr = ChristieSerialProtocol.parsePower(
          await client.query('PWR'),
        );
        final locked = ChristieSerialProtocol.parseBool(
          await client.query('LCB+LOCK'),
        );
        if (pwr != null && pwr != PowerStatus.on) enabled = false;
        if (locked == true) enabled = false;
      } catch (_) {}
      return {
        'code': upper,
        'label': upper == 'LCB+HOME' ? 'Lens Home' : 'Lens Calibration',
        'type': 500,
        'enabled': enabled,
        'access': enabled ? 2 : 0,
        'value': null,
      };
    }

    final frame = await client.query(upper);
    if (frame == null || frame.isError) {
      return {
        'code': upper,
        'label': upper,
        'enabled': false,
        'access': 0,
      };
    }

    // Query TruLife+ `(CODE?E)` for live firmware availability (`E000` enabled,
    // `E001` disabled). Ignore errors on legacy firmware without `?E`.
    var controlEnabled = true;
    try {
      final enFrame = await client.query(upper, suffix: 'E');
      final parsedEnabled = ChristieSerialProtocol.parseEnabled(enFrame);
      if (parsedEnabled != null) controlEnabled = parsedEnabled;
    } catch (_) {}

    if (_boolControls.contains(upper)) {
      final val = ChristieSerialProtocol.parseBool(frame);
      if (val == null) return {'code': upper, 'enabled': false, 'access': 0};
      return {
        'code': upper,
        'label': upper == 'OSD' ? 'OSD' : 'Lens Lock',
        'type': 100,
        'enabled': controlEnabled,
        'access': controlEnabled ? 2 : 0,
        'value': val,
      };
    }

    if (_stringControls.contains(upper)) {
      final val = frame.tokens.firstOrNull ?? frame.payload;
      return {
        'code': upper,
        'label': upper,
        'type': 301,
        'enabled': controlEnabled,
        'access': controlEnabled ? 2 : 0,
        'value': val.trim(),
      };
    }

    if (_listControls.contains(upper)) {
      final val = frame.firstInt;
      final listFrames = await client.queryMulti(upper, suffix: 'L');
      final options = listFrames
          .map(ChristieSerialProtocol.parseListOption)
          .nonNulls
          .map(
            (o) => <String, dynamic>{
              'idx': o.index,
              'text': o.label,
              'enabled': o.enabled,
            },
          )
          .toList();
      if (upper == 'SIN' && options.isNotEmpty) {
        _inputLabels[node.id] = {
          for (final o in options) o['idx'] as int: o['text'] as String,
        };
      }
      // Provide standard LiteLOC / Manual RGB options if projector omitted ?L.
      if (upper == 'LAS+MODE' && options.isEmpty && val != null) {
        options.addAll([
          {'idx': 1, 'text': 'Manual RGB', 'enabled': true},
          {'idx': 3, 'text': 'LiteLOC', 'enabled': true},
        ]);
      }
      final writable = controlEnabled && val != null;
      return {
        'code': upper,
        'label': upper,
        'type': upper == 'ITP' ? 410 : 400,
        'enabled': writable,
        'access': writable ? 2 : 0,
        'value': val,
        'list': options,
      };
    }

    final val = frame.firstInt ?? frame.firstDouble;
    if (val != null) {
      final defaults = _numericControls[upper];
      num? min = defaults?.min;
      num? max = defaults?.max;
      // TruLife+ returns both bounds in one `(CODE?M)` reply (`(ZOM!M-1022 1040)`).
      // Fall back to separate `?M` + `?X` only if `?M` carries a single value.
      try {
        final minFrame = await client.query(upper, suffix: 'M');
        final both = ChristieSerialProtocol.parseMinMax(minFrame);
        if (both != null) {
          min = both.min;
          max = both.max;
        } else if (minFrame != null && !minFrame.isError) {
          min = minFrame.firstInt ?? minFrame.firstDouble ?? min;
          final maxFrame = await client.query(upper, suffix: 'X');
          if (maxFrame != null && !maxFrame.isError) {
            max = maxFrame.firstInt ?? maxFrame.firstDouble ?? max;
          }
        }
      } catch (_) {
        // Keep documented defaults when ?M/?X aren't implemented.
      }
      final readOnly = upper == 'LAS+STAT';
      return {
        'code': upper,
        'label': upper,
        'type': 200,
        'enabled': controlEnabled,
        'access': !controlEnabled ? 0 : (readOnly ? 1 : 2),
        'value': val,
        'min': min ?? 0,
        'max': max ?? 1000,
      };
    }

    return {
      'code': upper,
      'label': upper,
      'type': 301,
      'enabled': controlEnabled,
      'access': controlEnabled ? 1 : 0,
      'value': frame.payload,
    };
  }

  /// Writes a Christie control over TCP 3002.
  Future<bool> setControl(
    ProjectorNode node,
    String code,
    Object? value,
  ) async {
    if (_disposed || node.brand != brand) return false;
    final upper = code.toUpperCase();
    if (ChristieSerialProtocol.isForbidden(upper)) return false;
    final client = _serial(node);
    try {
      if (upper == 'LCB+HOME') {
        return await client.set(upper);
      }
      if (upper == 'LCB') {
        return await client.set(upper, 1);
      }
      if (upper == 'SHU' && (value == 0 || value == 1)) {
        return await sendCommand(
          node,
          value == 0
              ? ProjectorCommand.shutterOpen
              : ProjectorCommand.shutterClose,
        );
      }
      final ok = await client.set(upper, value);
      if (!ok) return false;
      // Read back RGB / laser mode writes to confirm acceptance.
      if (upper == 'LAS+MODE' ||
          upper == 'LAS+REDP' ||
          upper == 'LAS+GRNP' ||
          upper == 'LAS+BLUP') {
        final expected = value is num ? value.round() : value;
        for (var attempt = 0; attempt < 5; attempt++) {
          final frame = await client.query(upper);
          if (frame?.firstInt == expected) return true;
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  // ── Native Relative Step & Continuous Lens Movement (Issue #9) ──────────

  static const _stepSubcode = {
    'LHO': 'LMV+HSTP',
    'LVO': 'LMV+VSTP',
    'FCS': 'LMV+FSTP',
    'ZOM': 'LMV+ZSTP',
  };

  static const _runSubcode = {
    'LHO': 'LMV+HRUN',
    'LVO': 'LMV+VRUN',
    'FCS': 'LMV+FRUN',
    'ZOM': 'LMV+ZRUN',
  };

  /// Moves a lens axis by a **relative step** using native `(LMV+*STP <delta>)`
  /// on TCP 3002, falling back to absolute `(CODE <current + delta>)` only on
  /// firmware that does not implement `LMV+*STP`.
  Future<bool> stepLens(
    ProjectorNode node,
    String axisCode,
    int delta,
  ) async {
    if (_disposed || node.brand != brand || delta == 0) return false;
    final upper = axisCode.toUpperCase();
    final stepCmd = _stepSubcode[upper];
    if (stepCmd == null) return false;
    final client = _serial(node);
    try {
      // 1. Native relative step command (single round-trip, no read-modify-write race).
      if (await client.set(stepCmd, delta)) return true;

      // 2. Fallback for models without LMV+*STP: read + clamped absolute set.
      final current = await readControl(node, upper);
      if (current['enabled'] != true ||
          current['value'] is! num ||
          current['min'] is! num ||
          current['max'] is! num) {
        return false;
      }
      final next = ((current['value'] as num) + delta).clamp(
        current['min'] as num,
        current['max'] as num,
      );
      if (next == current['value']) return true;
      return await client.set(upper, next.round());
    } catch (_) {
      return false;
    }
  }

  /// Starts **continuous** lens motor movement while a button is held down:
  /// tries native `(LMV+*RUN <1|-1>)`, falling back to Christie keypad
  /// emulation `(CODE K3)` / `(CODE K2)`.
  Future<bool> startContinuousLens(
    ProjectorNode node,
    String axisCode,
    int direction,
  ) async {
    if (_disposed || node.brand != brand || direction == 0) return false;
    final upper = axisCode.toUpperCase();
    final runCmd = _runSubcode[upper];
    if (runCmd == null) return false;
    final sign = direction > 0 ? 1 : -1;
    final key = '${node.id}:$upper';
    final client = _serial(node);
    try {
      if (await client.set(runCmd, sign)) {
        _activeKeypadMotion[key] = false;
        return true;
      }
      // Fallback: Christie keypad emulation (`K3` = increase/right/up, `K2` = decrease).
      final keypad = sign > 0 ? 'K3' : 'K2';
      if (await client.set(upper, keypad)) {
        _activeKeypadMotion[key] = true;
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Stops continuous lens motor movement immediately on release (`(LMV+*RUN 0)`
  /// or `(CODE K0)`).
  Future<bool> stopContinuousLens(
    ProjectorNode node,
    String axisCode,
  ) async {
    if (_disposed || node.brand != brand) return false;
    final upper = axisCode.toUpperCase();
    final runCmd = _runSubcode[upper];
    if (runCmd == null) return false;
    final key = '${node.id}:$upper';
    final usedKeypad = _activeKeypadMotion.remove(key) ?? false;
    final client = _serial(node);
    if (usedKeypad) {
      return client.sendImmediate(ChristieSerialProtocol.command(upper, 'K0'));
    }
    return client.sendImmediate(ChristieSerialProtocol.command(runCmd, 0));
  }

  // ── Network & Factory Reset over TCP 3002 ───────────────────────────────

  Future<ChristieSettingsResult> factoryReset(ProjectorNode node) async {
    if (_disposed || node.brand != brand) {
      return ChristieSettingsResult.rejected;
    }
    try {
      final ok = await _serial(node).set('DEF', 111);
      _serialClients.remove(node.id)?.dispose();
      return ok
          ? ChristieSettingsResult.accepted
          : ChristieSettingsResult.rejected;
    } catch (_) {
      _serialClients.remove(node.id)?.dispose();
      return ChristieSettingsResult.unknown;
    }
  }

  Future<ChristieSettingsResult> changeNetwork(
    ProjectorNode node,
    ChristieNetworkSettings settings,
  ) async {
    if (_disposed || node.brand != brand || settings.error != null) {
      return ChristieSettingsResult.rejected;
    }
    final client = _serial(node);
    var sent = false;
    try {
      // Disable DHCP, then write subnet mask, gateway, and static IP last
      // (writing IP immediately drops the TCP connection on many models).
      await client.set('NET+DHCP', 0);
      if (!await client.set('NET+SUB0', settings.netmask)) {
        return ChristieSettingsResult.rejected;
      }
      if (!await client.set('NET+GATE', settings.gateway)) {
        return ChristieSettingsResult.rejected;
      }
      sent = true;
      final ok = await client.set('NET+ETH0', settings.ip);
      _serialClients.remove(node.id)?.dispose();
      return ok
          ? ChristieSettingsResult.accepted
          : ChristieSettingsResult.unknown;
    } catch (_) {
      _serialClients.remove(node.id)?.dispose();
      return sent
          ? ChristieSettingsResult.unknown
          : ChristieSettingsResult.rejected;
    }
  }

  // ── Optional HTTP port-80 Twist & Menu helpers ──────────────────────────

  Future<Map<String, dynamic>> readMenu(ProjectorNode node, String code) async {
    if (_disposed || node.brand != brand) {
      throw StateError('Christie unavailable');
    }
    return _web(node).readMenu(code);
  }

  Future<Map<String, dynamic>> readKeystone(
    ProjectorNode node,
    String code,
  ) async {
    if (_disposed || node.brand != brand) {
      throw StateError('Keystone unavailable');
    }
    return _web(node).readKeystone(code);
  }

  Future<bool> setKeystone(
    ProjectorNode node,
    String code,
    Map<String, int> values,
  ) async {
    if (_disposed || node.brand != brand) return false;
    return _web(node).setKeystone(code, values);
  }

  Future<List<int>> freeWarpSlots(ProjectorNode node, {bool live = false}) {
    if (_disposed || discoveryOnly || node.brand != brand) {
      throw StateError('Christie unavailable.');
    }
    return _web(node).freeWarpSlots(live: live);
  }

  Future<void> applyWarpMap(
    ProjectorNode node,
    ChristieWarpMap map,
    int slot,
    String name, {
    bool live = false,
  }) {
    if (_disposed || discoveryOnly || node.brand != brand) {
      throw StateError('Christie unavailable.');
    }
    return _web(node).applyWarpMap(map, slot, name, live: live);
  }

  // ── Alignment & Legacy Command Mapping (Web / OSC / Scheduler / Panel) ──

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
  static final _rawSerialPattern = RegExp(r'^\([A-Za-z0-9_+?][^()]*\)$');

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
    if (ChristieSerialProtocol.isForbidden(cmd)) return false;
    if (projectorCommandFromLegacy(cmd) != null) return true;
    if (cmd == 'OSH') return true;
    if (cmd == 'OOS:1' || cmd == 'OOS:0') return true;
    if (cmd == 'VXX:LNSI1=+00001') return true;
    if (_lensStepPattern.hasMatch(cmd)) return true;
    if (_legacyTestPatterns.containsKey(cmd)) return true;
    if (_isSupportedLegacyInput(cmd)) return true;
    if (_directChristiePattern.hasMatch(cmd)) return true;
    if (_rawSerialPattern.hasMatch(cmd)) return true;
    return false;
  }

  static String? legacyTestPatternFromChristie(Object? value) =>
      value is int ? _christieToLegacyPattern[value] : null;

  Future<({bool wasOpen, String? pattern})?> readAlignmentState(
    ProjectorNode node,
  ) async {
    if (_disposed || node.brand != brand) return null;
    try {
      final client = _serial(node);
      final shu = await client.query('SHU');
      final shuVal = shu?.firstInt;
      if (shuVal != 0 && shuVal != 1) return null;
      String? pattern;
      try {
        final itp = await client.query('ITP');
        pattern = legacyTestPatternFromChristie(itp?.firstInt);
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
      if (list.isNotEmpty) {
        for (final idx in candidates) {
          final available = list.any(
            (item) => item['idx'] == idx && item['enabled'] != false,
          );
          if (available) return await setControl(node, 'ITP', idx);
        }
        return false;
      }
      // If projector didn't answer ITP?L, try the primary candidate directly.
      return await setControl(node, 'ITP', candidates.first);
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
    return stepLens(node, code, sign * step);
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
    if (ChristieSerialProtocol.isForbidden(cmd)) return false;
    final normalized = projectorCommandFromLegacy(cmd);
    if (normalized != null) return sendCommand(node, normalized);
    if (cmd == 'OSH') {
      final current = await queryShutter(node);
      if (current == null) return false;
      return sendCommand(
        node,
        current == ShutterStatus.open
            ? ProjectorCommand.shutterClose
            : ProjectorCommand.shutterOpen,
      );
    }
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
    if (_rawSerialPattern.hasMatch(cmd)) {
      return _serial(node).sendRaw(cmd);
    }
    return false;
  }

  @override
  Future<String?> queryLegacyCommand(ProjectorNode node, String command) async {
    if (_disposed || node.brand != brand) return null;
    final cmd = command.trim();
    if (!_rawSerialPattern.hasMatch(cmd)) return null;
    final inner = cmd.substring(1, cmd.length - 1).trim();
    if (!inner.endsWith('?')) return null;
    final code = inner.substring(0, inner.length - 1).trim();
    try {
      final frame = await _serial(node).query(code);
      return frame?.payload;
    } catch (_) {
      return null;
    }
  }
}
