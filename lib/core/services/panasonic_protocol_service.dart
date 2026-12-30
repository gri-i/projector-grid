import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../features/workspace/domain/lens_throw_ratio.dart';
import '../../features/workspace/domain/warp_codec.dart';
import 'panasonic_inputs.dart';
import 'panasonic_model.dart';
import 'projector_probe_result.dart';

export 'projector_probe_result.dart';

class PanasonicProtocolService {
  // Connections are per request. Keep only live handles so a project switch
  // can interrupt a handshake, a read or a web control workflow.
  final _sockets = <Socket>{};
  final _clients = <HttpClient>{};
  bool _disposed = false;
  bool get disposed => _disposed;

  void dispose() {
    _disposed = true;
    for (final socket in _sockets) {
      socket.destroy();
    }
    for (final client in _clients) {
      client.close(force: true);
    }
    _sockets.clear();
    _clients.clear();
  }

  Future<Socket> _connect(
    String ip,
    int port, {
    required Duration timeout,
  }) async {
    if (_disposed) throw const SocketException('Project closed');
    final socket = await Socket.connect(ip, port, timeout: timeout);
    if (_disposed) {
      socket.destroy();
      throw const SocketException('Project closed');
    }
    _sockets.add(socket);
    return socket;
  }

  /// Runs [tasks] with at most [concurrency] of them in flight at once,
  /// returning results in the same order as [tasks]. A fixed-size pool of
  /// workers each pull the next unstarted task off the shared queue as soon
  /// as they finish one — [next] is read-and-incremented synchronously with
  /// no `await` in between, so this is safe without a lock despite multiple
  /// workers running interleaved on Dart's single isolate.
  Future<List<T>> _runBounded<T>(
    List<Future<T> Function()> tasks,
    int concurrency,
  ) async {
    if (tasks.isEmpty) return const [];
    final results = List<T?>.filled(tasks.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < tasks.length) {
        final i = next++;
        results[i] = await tasks[i]();
      }
    }

    await Future.wait(
      List.generate(concurrency.clamp(1, tasks.length), (_) => worker()),
    );
    return results.cast<T>();
  }

  /// Scans a given subnet (e.g. "192.168.1") for Panasonic projectors on the specified port.
  /// Yields results as they are found. Addresses are probed in batches of 50 to
  /// avoid opening all 254 sockets simultaneously.
  Stream<Map<String, dynamic>> scanNetwork(
    String subnet,
    int port, {
    String login = '',
    String password = '',
  }) async* {
    const batchSize = 50;
    final ips = [for (int i = 1; i <= 254; i++) '$subnet.$i'];

    for (int start = 0; start < ips.length; start += batchSize) {
      final batch = ips.sublist(
        start,
        (start + batchSize).clamp(0, ips.length),
      );
      final results = await Future.wait(
        batch.map((ip) => _pingProjector(ip, port, login, password)),
      );
      for (final result in results) {
        if (result != null) yield result;
      }
    }
  }

  /// One quick login check of a single projector: `{ip, name, status}` with
  /// the status words [scanNetwork] yields (`online`, `unprotected`,
  /// `auth_error`), or null when nothing answered. The public face of the
  /// sweep's probe, so a caller that already knows the address (Projector
  /// Network Setup, Add selected) checks each unit with its own login.
  /// [IsolateProtocolService] routes it to the worker; [scanNetwork] keeps
  /// calling the private probe in-process.
  Future<Map<String, dynamic>?> probeProjector(
    String ip,
    int port,
    String login,
    String password,
  ) => _pingProjector(ip, port, login, password);

  /// Attempts to connect to a specific IP and port, verify it's a Panasonic projector,
  /// and retrieve its model name (QID). Returns status 'online', 'unprotected', or 'auth_error'.
  Future<Map<String, dynamic>?> _pingProjector(
    String ip,
    int port,
    String login,
    String password,
  ) async {
    final (modelResponse, isProtected) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      'QID',
    );
    if (modelResponse == 'Error: Unrecognized Auth Token' ||
        modelResponse == 'ERRA') {
      return {'ip': ip, 'name': ip, 'status': 'auth_error'};
    }
    if (modelResponse == 'Timeout' ||
        modelResponse.contains('Error') ||
        modelResponse.isEmpty) {
      return null;
    }
    if (modelResponse.startsWith('ER')) {
      return null;
    }
    return {
      'ip': ip,
      'name': modelResponse,
      'status': isProtected ? 'online' : 'unprotected',
    };
  }

  /// A quick ping to just check if an already added projector is online and reachable on the port.
  Future<bool> checkConnection(String ip, int port) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 1500),
      );
      return true;
    } catch (e) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  /// Helper method to send a single command and return only the response string.
  Future<String> _sendSingleCommand(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final (response, _) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      cmd,
    );
    return response;
  }

  /// Sends a single command and returns both the response and whether the connection
  /// used protected (auth-required) mode. Handles the NTCONTROL handshake, computes
  /// the MD5 hash for protected mode, and strips the response prefix deterministically.
  ///
  /// The line sent is the hash (protected mode only), [commandMarker] and
  /// [cmd]. An ASCII command has the marker `00`; a binary one passes an empty
  /// marker and a [cmd] that already starts with `01` (see
  /// [warpBinaryCommandBody]), and keeps the reply as it came
  /// ([stripReplyPrefix] false) because its hex starts with the reply marker.
  Future<(String, bool)> _sendSingleCommandEx(
    String ip,
    int port,
    String login,
    String password,
    String cmd, {
    Duration connectTimeout = const Duration(seconds: 4),
    Duration replyTimeout = const Duration(seconds: 5),
    String commandMarker = '00',
    bool stripReplyPrefix = true,
  }) async {
    Socket? socket;
    StreamSubscription? subscription;
    final closedByProjector = Completer<void>();
    try {
      socket = await Socket.connect(ip, port, timeout: connectTimeout);

      Completer<String>? currentCompleter = Completer<String>();
      StringBuffer buffer = StringBuffer();

      void processBuffer() {
        final content = buffer.toString();
        final newlineIndex = content.indexOf('\r');
        if (newlineIndex != -1) {
          final message = content.substring(0, newlineIndex);
          buffer = StringBuffer(content.substring(newlineIndex + 1));
          if (currentCompleter != null && !currentCompleter.isCompleted) {
            currentCompleter.complete(message);
          }
        }
      }

      subscription = socket.listen(
        (data) {
          buffer.write(ascii.decode(data));
          processBuffer();
        },
        onError: (e) {
          if (currentCompleter != null && !currentCompleter.isCompleted) {
            currentCompleter.completeError(e);
          }
        },
        onDone: () {
          if (!closedByProjector.isCompleted) closedByProjector.complete();
        },
      );

      final initResponse = await currentCompleter.future.timeout(replyTimeout);

      if (!initResponse.startsWith('NTCONTROL')) {
        await subscription.cancel();
        return ('Error: Invalid Handshake', false);
      }

      // Detect protected mode from the handshake: "NTCONTROL 1 TOKEN" vs "NTCONTROL 0"
      final isProtected = initResponse.contains(' 1 ');
      var commandPrefix = commandMarker;
      if (isProtected) {
        final tokenMatch = RegExp(r'NTCONTROL\s1\s([0-9a-fA-F]{8})')
            .firstMatch(initResponse);
        if (tokenMatch == null) {
          // The projector announced protected mode but its challenge token
          // doesn't match the expected 8-hex-char format — sending the
          // command with the unauthenticated '00' prefix anyway would just
          // get silently rejected with no indication why, so fail
          // explicitly instead of guessing.
          await subscription.cancel();
          return ('Error: Unrecognized Auth Token', false);
        }
        final token = tokenMatch.group(1)!;
        final hashStr = '$login:$password:$token';
        commandPrefix = '${md5.convert(utf8.encode(hashStr))}$commandMarker';
      }

      currentCompleter = Completer<String>();
      processBuffer();

      final fullCmd = '$commandPrefix$cmd\r';
      socket.add(ascii.encode(fullCmd));
      await socket.flush();

      final response = await currentCompleter.future.timeout(replyTimeout);

      // The projector closes the connection right after replying (~1 ms on a
      // PT-RQ25K). Closing ours first would leave the socket in TIME_WAIT on
      // this machine for ~2 minutes; with 150 projectors and the signal watch
      // that adds up to thousands of ports, so let the projector close first.
      await closedByProjector.future.timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );

      // Responses are always prefixed with '00' regardless of auth mode.
      // Strip exactly 2 chars from the front rather than searching for '00',
      // which could match inside a model name and strip the wrong amount.
      final trimmed = response.trim();
      final result =
          stripReplyPrefix && trimmed.startsWith('00') && trimmed.length > 2
          ? trimmed.substring(2)
          : trimmed;

      return (result, isProtected);
    } catch (e) {
      return ('Timeout', false);
    } finally {
      await subscription?.cancel();
      socket?.destroy();
    }
  }

  /// True when [response] is a failure sentinel from [_sendSingleCommandEx]
  /// rather than a projector reply: a transport `'Timeout'`, an `'Error: …'`
  /// handshake/auth sentinel, or a projector `ERxxx` code. The `'Error:'`
  /// sentinels start with a lowercase `r`, so the `ER` code pattern never
  /// catches them — both must be checked.
  static bool isFailureResponse(String response) =>
      _isFailureResponse(response);

  static bool _isFailureResponse(String response) =>
      response.isEmpty ||
      response == 'Timeout' ||
      response.startsWith('Error:') ||
      isErrorCode(response);

  /// True for a projector error reply — `ERR1`…`ERR5`, `ERRA`, `ER401`,
  /// `ER402` — matched as the whole reply, not a prefix: valid replies like
  /// `ERWI0=+00384` (edge blend Right width) and `ERRS2=…` (self-diagnosis)
  /// also start with `ER`.
  static bool isErrorCode(String response) => _errorCode.hasMatch(response);

  static final _errorCode = RegExp(r'^ER(R[0-9A-Z]|\d+)$');

  /// Narrower than [_isFailureResponse]: true only when the transport itself
  /// failed to get a reply (socket timeout/handshake error), not when the
  /// projector answered with a real `ERxxx` application code. `ER401` in
  /// particular is meaningful data several telemetry parsers in
  /// workspace_provider.dart branch on (e.g. "no signal right now") — only a
  /// transport failure means "we don't actually know this field's value".
  static bool _isTransportFailure(String response) =>
      response == 'Timeout' || response.startsWith('Error:');

  /// Sends an action command to the projector without expecting complex telemetry back.
  Future<bool> sendCommand(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final response = await _sendSingleCommand(ip, port, login, password, cmd);
    return !_isFailureResponse(response);
  }

  /// Sends a specific command and returns its raw string response.
  Future<String?> sendRawCommand(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final response = await _sendSingleCommand(ip, port, login, password, cmd);
    if (_isFailureResponse(response)) {
      return null;
    }
    return response;
  }

  /// Like [sendRawCommand], but keeps an application-level `ER`-code (e.g.
  /// `ER401` = "no signal right now") as real data instead of collapsing it
  /// to null — only a genuine transport failure (timeout/socket error)
  /// becomes null. For callers that need to react to that data immediately
  /// (e.g. showing "NO SIGNAL" the instant a projector finishes warming up)
  /// rather than treating it the same as "couldn't ask".
  Future<String?> sendRawCommandPreservingErrorCodes(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final response = await _sendSingleCommand(ip, port, login, password, cmd);
    if (_isTransportFailure(response)) {
      return null;
    }
    return response;
  }

  /// [sendRawCommandPreservingErrorCodes] with short timeouts, for the
  /// signal watch's frequent queries: a projector that stopped answering
  /// gives up its slot after ~3 s instead of 9 s, and the regular poll is
  /// what reports it offline.
  Future<String?> sendQuickQuery(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final (response, _) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      cmd,
      connectTimeout: const Duration(milliseconds: 1500),
      replyTimeout: const Duration(milliseconds: 1500),
    );
    return _isTransportFailure(response) ? null : response;
  }

  /// Sends one binary frame (the warp table transfer) and returns the frame
  /// of the reply, `02 00 ... 03`. The line sent is the same as for an ASCII
  /// command, with `01` and the frame as hex in place of `00` and the text.
  ///
  /// Throws a [WarpTransportException] when there was no usable reply
  /// (connection, handshake, authentication token or timeout), and a
  /// [WarpProtocolException] when the projector answered with an error: an
  /// `FF xx` frame (with its code), an `ERxx` text such as `ERRA`, or a reply
  /// that is not a frame.
  Future<Uint8List> sendBinaryCommand(
    String ip,
    int port,
    String login,
    String password,
    Uint8List frame,
  ) async {
    final (response, _) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      warpBinaryCommandBody(frame),
      commandMarker: '',
      stripReplyPrefix: false,
    );
    if (_isTransportFailure(response)) {
      throw WarpTransportException(response);
    }
    try {
      return parseWarpBinaryReply(response);
    } on FormatException {
      throw WarpProtocolException('unexpected reply: $response');
    }
  }

  /// Polls all essential telemetry points for the Monitoring Table, and
  /// classifies reachability/auth status from that same initial `QID` query.
  /// This used to be two separate methods (a dropped `probeProjector` plus
  /// this one) that each independently sent `QID` to the same projector on
  /// every poll cycle for overlapping information — merged so `QID` is only
  /// sent once. Classification order/logic here matches what `probeProjector`
  /// used to do exactly, so callers see the same [ProbeResult] values as
  /// before.
  Future<(ProbeResult, Map<String, dynamic>?)> pollProjectorTelemetry(
    String ip,
    int port,
    String login,
    String password, {
    int concurrency = 2,
    // The serial never changes, so the caller asks for it only when the
    // projector behind the address may be a different one (see
    // WorkspaceNotifier._pollSingleProjector); without it the map has no
    // `serialNumber` key and the node keeps the value it has.
    bool withSerial = true,
  }) async {
    final (modelResponse, isProtected) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      'QID',
    );
    // A protected projector whose challenge token we couldn't parse is
    // reachable but unusable without auth — surface it like an ERRA reject
    // (amber lock, "Authentication failed"), not as offline.
    if (modelResponse == 'Error: Unrecognized Auth Token' ||
        modelResponse == 'ERRA') {
      return (ProbeResult.unauthorized, null);
    }
    if (modelResponse == 'Timeout' ||
        modelResponse.contains('Error') ||
        modelResponse.isEmpty) {
      return (ProbeResult.offline, null);
    }
    if (modelResponse.startsWith('ER')) {
      return (ProbeResult.offline, null);
    }

    final Map<String, dynamic> telemetry = {};
    telemetry['modelName'] = modelResponse;

    // Run the remaining telemetry queries with bounded concurrency rather
    // than one at a time (which would pay every round-trip's latency a dozen
    // times over per node, per poll cycle) or all at once (which used to
    // open up to 12 simultaneous TCP connections to the same projector —
    // this device class's embedded TCP/IP stack commonly supports only a
    // handful of connections total, shared across its web UI, control port,
    // etc., so a 10-wide burst risked ERR3 ["busy"] and false-offline
    // classifications). [concurrency] is
    // chosen by the caller based on how many nodes are being polled overall.
    final queries = <(String, String)>[
      if (withSerial) ('serialNumber', 'QSN'),
      ('power', 'QVX:POWI1'),
      ('shutter', 'QSH'),
      ('input', 'QIN'),
      ('signal', 'QVX:NSGS1'),
      ('runtime', 'QVX:RTMS1'),
      ('lightRuntime', 'QVX:LRTS3=00'),
      ('intakeTemp', 'QTM:0'),
      ('exhaustTemp', 'QTM:1'),
      ('acVoltage', 'QVX:VMOI2'),
      ('errors', 'QVX:ERRS2'),
      ('testPattern', 'QTS'),
      ('_lens', 'QVX:LNES6'),
      if (!isPanasonicLaserModel(modelResponse)) ('_qls', 'QLS'),
    ];
    final results = await _runBounded<String>([
      for (final (_, cmd) in queries)
        () => _sendSingleCommand(ip, port, login, password, cmd),
    ], concurrency);

    // QID succeeding while every follow-up query fails means the projector
    // answered one probe by fluke but isn't usefully reachable (overwhelmed
    // TCP stack, dropping mid-cycle). Report it offline — folding the old
    // standalone probeProjector() into this method otherwise lost the "probe
    // ok but telemetry failed" path, leaving such a node shown as connected
    // with a row full of Timeout placeholders.
    if (results.every(_isFailureResponse)) {
      return (ProbeResult.offline, null);
    }

    // A field whose own query merely failed at the transport level (one
    // dropped connection in the batch, the rest fine) becomes null here
    // rather than storing the raw 'Timeout'/'Error: …' sentinel — otherwise
    // it flows straight into the Monitoring table (e.g. an Errors cell
    // literally reading "Timeout") and can fire a false hardware-error log
    // event. workspace_provider.dart falls back to the node's last known
    // value for each null field instead of parsing a string that was never
    // real telemetry.
    String? valueOrNull(String r) => _isTransportFailure(r) ? null : r;

    for (var i = 0; i < queries.length; i++) {
      telemetry[queries[i].$1] = valueOrNull(results[i]);
    }
    // Older models (e.g. PT-RZ31K, PT-DS20K2) answer ER401 to QVX:POWI1 but
    // report on/standby via the standard QPW command ('001'/'000').
    if (telemetry['power'] case final String power when isErrorCode(power)) {
      final qpw = await _sendSingleCommand(ip, port, login, password, 'QPW');
      if (!_isFailureResponse(qpw)) {
        telemetry['power'] = qpw;
      }
    }
    if (telemetry.remove('_qls') case final String qls) {
      telemetry['activeLamps'] = activeLampCount(qls);
    }
    var lensName = parsePanasonicDetectedLens(
      telemetry.remove('_lens') as String?,
    );
    if (lensName == null && supportsPanasonicLensTypeQuery(modelResponse)) {
      final lnei1 = await _sendSingleCommand(
        ip,
        port,
        login,
        password,
        'QVX:LNEI1',
      );
      if (!_isFailureResponse(lnei1)) {
        lensName = panasonicLensCodeName(lnei1);
      }
    }
    final throwRatio = panasonicLensThrowRatio(
      lensName,
      projectorModel: modelResponse,
    );
    if (throwRatio != null) {
      telemetry['lensThrowRatio'] = throwRatio;
    }

    final status = isProtected ? ProbeResult.online : ProbeResult.unprotected;
    return (status, telemetry);
  }

  /// Panasonic QLS encodes the active lamp combination as a number.
  static int activeLampCount(String value) {
    final normalized = value.replaceFirst(RegExp(r'^QLS='), '').trim();
    return switch (normalized) {
      '1' => 4,
      '2' || '3' => 2,
      '4' || '5' || '6' || '7' => 3,
      '8' || '9' || '10' || '11' => 1,
      '0' => 0,
      _ => -1,
    };
  }

  Future<ProbeResult> probeProjectorStatus(
    String ip,
    int port,
    String login,
    String password,
  ) async {
    final (response, isProtected) = await _sendSingleCommandEx(
      ip,
      port,
      login,
      password,
      'QID',
    );
    if (response == 'Error: Unrecognized Auth Token' || response == 'ERRA') {
      return ProbeResult.unauthorized;
    }
    if (_isFailureResponse(response)) return ProbeResult.offline;
    return isProtected ? ProbeResult.online : ProbeResult.unprotected;
  }

  Future<String> querySignal(
    String ip,
    int port,
    String login,
    String password,
  ) => _sendSingleCommand(ip, port, login, password, 'QVX:NSGS1');

  /// Reads PJLink error status independently of the Panasonic NTCONTROL
  /// telemetry channel. PJLink uses TCP 4352 and may require MD5 auth.
  Future<String> queryPjlinkErrors(
    String ip,
    String password, {
    int port = 4352,
  }) async {
    final response = await _queryPjlink(ip, password, '%1ERST ?', port: port);
    final match = RegExp(r'^%1ERST=([012]{6})$').firstMatch(response);
    if (match != null) return _decodePjlinkErrors(match.group(1)!);
    return response.startsWith('N/A')
        ? response
        : 'N/A (PJLink response: $response)';
  }

  Future<PanasonicInputs?> queryInputs(
    String ip,
    String password, {
    int port = 4352,
  }) async {
    var protocolClass = 2;
    var response = await _queryPjlink(ip, password, '%2INST ?', port: port);
    var ids = _inputIds(response, protocolClass);
    if (ids.isEmpty &&
        response != 'N/A (PJLink auth failed)' &&
        response != 'N/A (PJLink unavailable)') {
      protocolClass = 1;
      response = await _queryPjlink(ip, password, '%1INST ?', port: port);
      ids = _inputIds(response, protocolClass);
    }
    if (ids.isEmpty) return null;

    final inputs = <PanasonicInput>[];
    for (var start = 0; start < ids.length; start += 4) {
      if (_disposed) return null;
      inputs.addAll(
        await Future.wait(
          ids.skip(start).take(4).map((id) async {
            final name = protocolClass == 2
                ? await _queryPjlink(ip, password, '%2INNM ?$id', port: port)
                : '';
            final label = name.startsWith('%2INNM=')
                ? name.substring(7).trim()
                : '';
            final named =
                label.isNotEmpty && !RegExp(r'^ERR[1-4]$').hasMatch(label);
            const families = [
              'RGB',
              'Video',
              'Digital',
              'Storage',
              'Network',
              'Internal',
            ];
            return PanasonicInput(
              id,
              named
                  ? label.replaceFirstMapped(
                      RegExp(r'^(HDMI|SDI)(\d+)$', caseSensitive: false),
                      (match) => '${match[1]!.toUpperCase()} ${match[2]}',
                    )
                  : '${families[int.parse(id[0]) - 1]} ${id[1]}',
              named: named,
            );
          }),
        ),
      );
    }
    final current = await readInput(ip, password, protocolClass, port: port);
    return PanasonicInputs(
      protocolClass: protocolClass,
      inputs: inputs,
      current: current,
    );
  }

  List<String> _inputIds(String response, int protocolClass) {
    if (!response.startsWith('%${protocolClass}INST=')) return [];
    final valid = RegExp(
      protocolClass == 2 ? r'^[1-6][1-9A-Z]$' : r'^[1-5][1-9]$',
    );
    final ids = response.substring(7).trim().split(RegExp(r'\s+'));
    return ids.every(valid.hasMatch) ? ids.toSet().toList() : [];
  }

  Future<String?> readInput(
    String ip,
    String password,
    int protocolClass, {
    int port = 4352,
  }) async {
    final response = await _queryPjlink(
      ip,
      password,
      '%${protocolClass}INPT ?',
      port: port,
    );
    final match = RegExp(r'^%[12]INPT=([1-6][1-9A-Z])$').firstMatch(response);
    return match?.group(1);
  }

  Future<bool> selectInput(
    String ip,
    String password,
    int protocolClass,
    String id, {
    int port = 4352,
  }) async {
    if (protocolClass != 1 && protocolClass != 2) return false;
    if (!RegExp(protocolClass == 2 ? r'^[1-6][1-9A-Z]$' : r'^[1-5][1-9]$')
        .hasMatch(id)) {
      return false;
    }
    final response = await _queryPjlink(
      ip,
      password,
      '%${protocolClass}INPT $id',
      port: port,
    );
    return response == '%${protocolClass}INPT=OK';
  }

  Future<String> _queryPjlink(
    String ip,
    String password,
    String query, {
    required int port,
  }) async {
    Socket? socket;
    try {
      socket = await _connect(ip, port, timeout: const Duration(seconds: 2));

      final buffer = StringBuffer();
      final lines = <String>[];
      Completer<void>? lineAvailable;

      void pumpLines() {
        var text = buffer.toString();
        var index = text.indexOf('\r');
        while (index >= 0) {
          lines.add(text.substring(0, index).trim());
          text = text.substring(index + 1);
          index = text.indexOf('\r');
        }
        buffer
          ..clear()
          ..write(text);
        if (lines.isNotEmpty &&
            lineAvailable != null &&
            !lineAvailable!.isCompleted) {
          lineAvailable!.complete();
        }
      }

      Future<String> readLine(Duration timeout) async {
        pumpLines();
        if (lines.isEmpty) {
          lineAvailable = Completer<void>();
          await Future.any([
            lineAvailable!.future,
            Future<void>.delayed(timeout),
          ]);
          lineAvailable = null;
        }
        return lines.isEmpty ? '' : lines.removeAt(0);
      }

      socket
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(
            (text) {
              buffer.write(text);
              pumpLines();
            },
            onError: (Object _) {
              if (lineAvailable != null && !lineAvailable!.isCompleted) {
                lineAvailable!.complete();
              }
            },
            onDone: () {
              if (lineAvailable != null && !lineAvailable!.isCompleted) {
                lineAvailable!.complete();
              }
            },
          );

      final greeting = await readLine(const Duration(seconds: 2));
      if (greeting.isEmpty) return 'N/A (PJLink timeout)';

      var command = '$query\r';
      if (greeting.startsWith('PJLINK 1')) {
        final parts = greeting.split(RegExp(r'\s+'));
        if (parts.length < 3) return 'N/A (PJLink bad greeting)';
        final challenge = parts[2];
        final digest = md5
            .convert(utf8.encode(challenge + password))
            .toString();
        command = '$digest$query\r';
      }

      if (_disposed) return 'N/A (PJLink unavailable)';
      socket.write(command);
      await socket.flush();

      var response = '';
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        final remaining = deadline.difference(DateTime.now());
        final line = await readLine(remaining);
        if (line.isEmpty) break;
        if (line.startsWith('${query.substring(0, 6)}=') ||
            line.startsWith('PJLINK ERRA')) {
          response = line;
          break;
        }
        response = line;
      }

      if (response.isEmpty) return 'N/A (PJLink timeout)';
      if (response.startsWith('PJLINK ERRA')) return 'N/A (PJLink auth failed)';
      return response;
    } catch (_) {
      return 'N/A (PJLink unavailable)';
    } finally {
      _sockets.remove(socket);
      socket?.destroy();
    }
  }

  String _decodePjlinkErrors(String mask) {
    final labels = [
      'Fan',
      'Light source',
      'Temperature',
      'Cover',
      'Filter',
      'Other',
    ];
    final parts = <String>[];
    for (var i = 0; i < labels.length; i += 1) {
      final value = mask[i];
      if (value == '1') {
        parts.add('${labels[i]} warning');
      } else if (value == '2') {
        parts.add('${labels[i]} error');
      }
    }
    return parts.isEmpty ? 'NO ERRORS' : parts.join('; ');
  }

  /// Executes the Panasonic four-lamp startup flow, including the reset
  /// wizard exposed by Web Control. [servicePassword] is used only in memory.
  Future<Map<String, dynamic>> igniteAllLamps(
    String ip,
    int port,
    String login,
    String password, {
    String servicePassword = '',
    int webPort = 80,
    void Function(String message)? onProgress,
  }) async {
    void progress(String message) => onProgress?.call(message);
    progress('Проверка состояния проектора');
    var power = await sendRawCommand(ip, port, login, password, 'QPW');
    if (power == '000') {
      progress('Включение проектора');
      await sendCommand(ip, port, login, password, 'PON');
    }

    final startupDeadline = DateTime.now().add(const Duration(minutes: 4));
    while (DateTime.now().isBefore(startupDeadline)) {
      await _advanceResetStartup(
        ip,
        webPort,
        login,
        password,
        onProgress: onProgress,
      );
      power = await sendRawCommand(ip, port, login, password, 'QPW');
      if (power == '001') break;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (power != '001') throw StateError('Проектор не вышел в рабочий режим');

    var lampMode = int.tryParse(
      (await sendRawCommand(ip, port, login, password, 'QSL') ?? '').trim(),
    );
    if (lampMode != 0) {
      progress('Выбор режима QUAD');
      // Lamp relay can force the projector back to DUAL and makes LPM return
      // ER401. Disable both relay timers before selecting QUAD.
      progress('Отключение LAMP RELAY');
      await sendCommand(ip, port, login, password, 'VXX:LRYI0=+00000');
      await sendCommand(ip, port, login, password, 'VXX:LRYI2=+00000');
      final selected = await _sendSingleCommand(
        ip,
        port,
        login,
        password,
        'LPM:0',
      );
      progress('Ответ LPM:0: $selected');
      if (isErrorCode(selected)) {
        if (servicePassword.isEmpty) {
          throw StateError('Требуется сервисный пароль для режима QUAD');
        }
        progress('Снятие ограничения MAX AVAILABLE LAMPS');
        await _configureQuadViaWeb(
          ip,
          webPort,
          login,
          password,
          servicePassword,
        );
        // Web Control only unlocks the lamp-selection setting. Apply QUAD
        // again after unlocking; the first LPM:0 is expected to return ER401.
        var retry = await _sendSingleCommand(
          ip,
          port,
          login,
          password,
          'LPM:0',
        );
        progress('Повторный ответ LPM:0: $retry');
        if (isErrorCode(retry)) {
          retry = await _sendSingleCommand(ip, port, login, password, 'LPM:00');
          progress('Ответ резервной команды LPM:00: $retry');
        }
      }
      lampMode = int.tryParse(
        (await sendRawCommand(ip, port, login, password, 'QSL') ?? '').trim(),
      );
      progress(
        'Проверка QSL после настройки: ${lampMode ?? 'нечисловой ответ'}',
      );
    }
    if (lampMode != 0) throw StateError('Не удалось подтвердить режим QUAD');

    progress('Ожидание 4/4 ламп');
    final lampDeadline = DateTime.now().add(const Duration(minutes: 4));
    while (DateTime.now().isBefore(lampDeadline)) {
      await _advanceResetStartup(
        ip,
        webPort,
        login,
        password,
        onProgress: onProgress,
      );
      final lamps = await sendRawCommand(ip, port, login, password, 'QLS');
      if (lamps?.trim() == '1') {
        progress('Подтверждено: горят 4/4 лампы');
        return {'ok': true, 'mode': 'quad', 'lampStatus': lamps};
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw StateError('Розжиг не подтверждён: 4/4 лампы не достигнуты');
  }

  Future<String> _webRequest(
    String ip,
    int webPort,
    String login,
    String password,
    String path,
  ) async {
    if (_disposed) throw StateError('Project closed');
    final client = HttpClient();
    _clients.add(client);
    try {
      final request = await client.get(ip, webPort, path);
      if (_disposed) {
        request.abort();
        throw StateError('Project closed');
      }
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Basic ${base64Encode(utf8.encode('$login:$password'))}',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 7),
      );
      if (response.statusCode >= 400) {
        throw StateError('Web Control HTTP ${response.statusCode}');
      }
      return await response.transform(utf8.decoder).join();
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  String _osdText(String html) => html
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  String _osdSelected(String html) {
    final rows = html
        .split(RegExp(r'<br\s*/?>', caseSensitive: false))
        .where(
          (row) => RegExp(
            "class=['\\\"]style40['\\\"]",
            caseSensitive: false,
          ).hasMatch(row),
        )
        .map(_osdText)
        .where((row) => row.isNotEmpty);
    if (rows.isNotEmpty) return rows.first;
    final match = RegExp(
      "<font[^>]*class=['\\\"]style(?:07|40)['\\\"][^>]*>([\\s\\S]*?)</font>",
      caseSensitive: false,
    ).firstMatch(html);
    return match == null ? '' : _osdText(match.group(1)!);
  }

  Future<String> _sendWebKey(
    String ip,
    int webPort,
    String login,
    String password,
    String key,
  ) => _webRequest(
    ip,
    webPort,
    login,
    password,
    '/cgi-bin/proj_ctl.cgi?key=${Uri.encodeQueryComponent(key)}&lang=e&osd=on',
  );

  Future<int> _advanceResetStartup(
    String ip,
    int webPort,
    String login,
    String password, {
    void Function(String message)? onProgress,
  }) async {
    var actions = 0;
    var html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    for (var step = 0; step < 12; step++) {
      final text = _osdText(html).toUpperCase();
      final warning =
          text.contains('LAMP IS NOT STANDARD') ||
          text.contains('FAILED TO READ LAMP DATA') ||
          text.contains('CONTINUE TO USE THIS LAMP');
      final initial = text.contains('INITIAL SETTING');
      final mainMenu = text.contains('MAIN MENU');
      if (warning) {
        html = await _sendWebKey(ip, webPort, login, password, 'left');
        final confirmedText = _osdText(html).toUpperCase();
        if (!confirmedText.contains('OK') ||
            !confirmedText.contains('CANCEL')) {
          throw StateError(
            'Не найдено подтверждение OK для предупреждения лампы',
          );
        }
        await _sendWebKey(ip, webPort, login, password, 'enter');
        onProgress?.call('Предупреждение лампы: OK подтверждён');
        actions++;
      } else if (initial) {
        final selected = _osdSelected(html).toUpperCase();
        if (text.contains('LANGUAGE') &&
            selected.isNotEmpty &&
            !selected.contains('ENGLISH')) {
          throw StateError('В мастере выбран не English: $selected');
        }
        await _sendWebKey(ip, webPort, login, password, 'enter');
        onProgress?.call(
          text.contains('LANGUAGE')
              ? 'Initial Setting: оставлен English'
              : 'Initial Setting: подтверждён Enter',
        );
        actions++;
      } else if (actions > 0 &&
          !mainMenu &&
          _osdSelected(html).isEmpty &&
          text.isNotEmpty) {
        await _sendWebKey(ip, webPort, login, password, 'enter');
        onProgress?.call('Информационный экран: подтверждён Enter');
        actions++;
        break;
      } else {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
      html = await _webRequest(
        ip,
        webPort,
        login,
        password,
        '/cgi-bin/get_osd.cgi?lang=e',
      );
    }
    return actions;
  }

  Future<void> _configureQuadViaWeb(
    String ip,
    int webPort,
    String login,
    String password,
    String servicePassword,
  ) async {
    if (!RegExp(r'^\d+$').hasMatch(servicePassword)) {
      throw StateError('Сервисный пароль должен состоять из цифр');
    }
    var html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    Future<String> key(String k) =>
        _sendWebKey(ip, webPort, login, password, k);
    Future<String> seek(String target, String current) async {
      var h = current;
      for (var i = 0; i < 40; i++) {
        if (_osdSelected(h).toUpperCase().contains(target)) return h;
        h = await key('down');
      }
      throw StateError('Web OSD: не найден пункт $target');
    }

    for (
      var i = 0;
      i < 6 && !_osdText(html).toUpperCase().contains('MAIN MENU');
      i++
    ) {
      html = await key('menu');
    }
    html = await seek('PROJECTOR SETUP', html);
    html = await key('enter');
    html = await seek('SERVICE PASSWORD', html);
    html = await key('enter');
    for (final d in servicePassword.split('')) {
      html = await key(d);
    }
    html = await key('enter');
    html = await key('menu');
    html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    if (_osdText(html).toUpperCase().contains('MAIN MENU')) {
      html = await seek('PROJECTOR SETUP', html);
      html = await key('enter');
    }
    html = await seek('MAX AVAILABLE LAMPS', html);
    for (var i = 0; i < 16 && !_osdSelected(html).contains('4'); i++) {
      html = await key('right');
    }
    html = await key('enter');
    html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    if (_osdText(html).toUpperCase().contains('MAIN MENU')) {
      html = await seek('PROJECTOR SETUP', html);
      html = await key('enter');
    }
    html = await seek('LAMP SELECT', html);
    for (
      var i = 0;
      i < 16 && !_osdSelected(html).toUpperCase().contains('QUAD');
      i++
    ) {
      html = await key('right');
    }
    await key('enter');
    await key('menu');
  }
}
