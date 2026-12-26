import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'christie_serial_protocol.dart';

/// Thrown when a Christie TCP 3002 projector rejects authentication or
/// requires `(UID "user" "pass")` login.
class ChristieAuthException implements Exception {
  const ChristieAuthException([this.message = 'Christie authentication failed']);
  final String message;
  @override
  String toString() => message;
}

/// Persistent serialized TCP 3002 client for one Christie projector endpoint.
///
/// Connects without credentials by default (documented Christie TCP 3002
/// behaviour). If [login] or [password] is supplied, authenticates with
/// `(UID "login" "password")` once per socket session.
class ChristieSerialClient {
  ChristieSerialClient({
    required this.host,
    this.port = kChristieSerialPort,
    this.login = '',
    this.password = '',
    this.connectTimeout = const Duration(seconds: 3),
    this.commandTimeout = const Duration(seconds: 2),
  });

  final String host;
  final int port;
  final String login;
  final String password;
  final Duration connectTimeout;
  final Duration commandTimeout;

  Socket? _socket;
  StreamSubscription<List<int>>? _subscription;
  String _buffer = '';
  final List<ChristieFrame> _incoming = [];
  Completer<void>? _dataAvailable;
  Future<void> _queue = Future.value();
  bool _disposed = false;
  bool _authenticated = false;

  bool matches({
    required String host,
    required int port,
    required String login,
    required String password,
  }) =>
      this.host == host &&
      this.port == port &&
      this.login == login &&
      this.password == password;

  void dispose() {
    _disposed = true;
    _closeSocket();
  }

  void _closeSocket() {
    _authenticated = false;
    _subscription?.cancel();
    _subscription = null;
    _socket?.destroy();
    _socket = null;
    _buffer = '';
    _incoming.clear();
    if (_dataAvailable != null && !_dataAvailable!.isCompleted) {
      _dataAvailable!.complete();
    }
    _dataAvailable = null;
  }

  void _notifyData() {
    if (_dataAvailable != null && !_dataAvailable!.isCompleted) {
      _dataAvailable!.complete();
    }
  }

  Future<void> _ensureSocket() async {
    if (_disposed) throw const SocketException('Client disposed');
    if (_socket != null) return;
    final socket = await Socket.connect(host, port, timeout: connectTimeout);
    if (_disposed) {
      socket.destroy();
      throw const SocketException('Client disposed');
    }
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;
    _buffer = '';
    _incoming.clear();
    _authenticated = false;

    _subscription = socket.listen(
      (chunk) {
        _buffer += utf8.decode(chunk, allowMalformed: true);
        final parsed = ChristieSerialProtocol.extractFrames(_buffer);
        _buffer = parsed.remainder;
        if (parsed.frames.isNotEmpty) {
          _incoming.addAll(parsed.frames);
          _notifyData();
        }
      },
      onError: (_) {
        _closeSocket();
      },
      onDone: () {
        _closeSocket();
      },
      cancelOnError: true,
    );

    if (login.isNotEmpty || password.isNotEmpty) {
      await _authenticate();
    }
  }

  Future<void> _authenticate() async {
    if (_authenticated) return;
    _incoming.clear();
    _writeFrame(ChristieSerialProtocol.loginCommand(login, password));
    // Christie projectors may stay silent on accepted `(UID ...)` or reply
    // with `(UID!...)` / `(ERR...)`. Pipeline `(PWR?)` right after as a
    // universal fence supported by every Christie model.
    _writeFrame(ChristieSerialProtocol.query('PWR'));
    final frames = await _readUntil(
      (f) => f.code == 'PWR' || ChristieSerialProtocol.isAuthError(f),
      timeout: commandTimeout,
    );
    if (frames.any(ChristieSerialProtocol.isAuthError)) {
      _closeSocket();
      throw const ChristieAuthException();
    }
    _authenticated = true;
  }

  void _writeFrame(String frame) {
    final socket = _socket;
    if (socket == null || _disposed) {
      throw const SocketException('Not connected');
    }
    socket.add(utf8.encode(frame));
  }

  Future<List<ChristieFrame>> _readUntil(
    bool Function(ChristieFrame) stop, {
    required Duration timeout,
  }) async {
    final collected = <ChristieFrame>[];
    final deadline = DateTime.now().add(timeout);
    while (!_disposed && _socket != null) {
      while (_incoming.isNotEmpty) {
        final frame = _incoming.removeAt(0);
        collected.add(frame);
        if (stop(frame)) return collected;
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      final waiter = Completer<void>();
      _dataAvailable = waiter;
      await Future.any([waiter.future, Future<void>.delayed(remaining)]);
      if (identical(_dataAvailable, waiter)) _dataAvailable = null;
    }
    return collected;
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  /// Sends a single-response query such as `(PWR?)` or `(LHO?)`.
  Future<ChristieFrame?> query(
    String code, {
    String suffix = '',
    Duration? timeout,
  }) => _serialized(() async {
    final upper = code.toUpperCase();
    try {
      await _ensureSocket();
      _incoming.clear();
      _writeFrame(ChristieSerialProtocol.query(upper, suffix: suffix));
      final frames = await _readUntil(
        (f) => !f.isAsyncNotification && (f.code == upper || f.isError),
        timeout: timeout ?? commandTimeout,
      );
      for (final f in frames) {
        if (ChristieSerialProtocol.isAuthError(f)) {
          throw const ChristieAuthException();
        }
      }
      return frames
          .where((f) => !f.isAsyncNotification && (f.code == upper || f.isError))
          .lastOrNull;
    } on ChristieAuthException {
      rethrow;
    } catch (_) {
      _closeSocket();
      rethrow;
    }
  });

  /// Sends a multi-frame query such as `(SST+TEMP?)` or `(SIN?L)`.
  ///
  /// Pipelines a single-frame `(PWR?)` fence right after the query so we know
  /// immediately when all frames of the burst have arrived on the TCP stream,
  /// avoiding an artificial idle-wait per group.
  Future<List<ChristieFrame>> queryMulti(
    String code, {
    String suffix = '',
    Duration? timeout,
  }) => _serialized(() async {
    final upper = code.toUpperCase();
    final fenceCode = upper == 'PWR' ? 'SHU' : 'PWR';
    try {
      await _ensureSocket();
      _incoming.clear();
      _writeFrame(ChristieSerialProtocol.query(upper, suffix: suffix));
      _writeFrame(ChristieSerialProtocol.query(fenceCode));
      final frames = await _readUntil(
        (f) => f.code == fenceCode || ChristieSerialProtocol.isAuthError(f),
        timeout: timeout ?? commandTimeout,
      );
      for (final f in frames) {
        if (ChristieSerialProtocol.isAuthError(f)) {
          throw const ChristieAuthException();
        }
      }
      return [
        for (final f in frames)
          if (f.code == upper && !f.isError) f,
      ];
    } on ChristieAuthException {
      rethrow;
    } catch (_) {
      _closeSocket();
      rethrow;
    }
  });

  /// Sends a set/action command such as `(SHU 0)` or `(LMV+HSTP 10)`.
  ///
  /// Christie projectors stay silent on accepted set commands and reply with
  /// `(ERR...)` on rejected ones; pipelining `(PWR?)` lets us detect errors
  /// deterministically in one round-trip.
  Future<bool> set(
    String code, [
    Object? value,
    Duration? timeout,
  ]) => _serialized(() async {
    if (ChristieSerialProtocol.isForbidden(code)) return false;
    try {
      await _ensureSocket();
      _incoming.clear();
      _writeFrame(ChristieSerialProtocol.command(code, value));
      _writeFrame(ChristieSerialProtocol.query('PWR'));
      final frames = await _readUntil(
        (f) => f.code == 'PWR' || ChristieSerialProtocol.isAuthError(f),
        timeout: timeout ?? commandTimeout,
      );
      for (final f in frames) {
        if (ChristieSerialProtocol.isAuthError(f)) {
          throw const ChristieAuthException();
        }
        if (f.isError && !f.isAsyncNotification) return false;
      }
      return frames.any((f) => f.code == 'PWR');
    } on ChristieAuthException {
      rethrow;
    } catch (_) {
      _closeSocket();
      return false;
    }
  });

  /// Sends a raw ASCII Christie command (e.g. `(LMV+HRUN 1)` or `(PWR 1)`).
  Future<bool> sendRaw(String rawCommand, {Duration? timeout}) =>
      _serialized(() async {
        if (ChristieSerialProtocol.isForbidden(rawCommand)) return false;
        try {
          await _ensureSocket();
          _incoming.clear();
          _writeFrame(ChristieSerialProtocol.normalizeRaw(rawCommand));
          _writeFrame(ChristieSerialProtocol.query('PWR'));
          final frames = await _readUntil(
            (f) => f.code == 'PWR' || ChristieSerialProtocol.isAuthError(f),
            timeout: timeout ?? commandTimeout,
          );
          for (final f in frames) {
            if (ChristieSerialProtocol.isAuthError(f)) {
              throw const ChristieAuthException();
            }
            if (f.isError && !f.isAsyncNotification) return false;
          }
          return frames.any((f) => f.code == 'PWR');
        } on ChristieAuthException {
          rethrow;
        } catch (_) {
          _closeSocket();
          return false;
        }
      });

  /// Fire-and-forget write used for real-time continuous motor start/stop
  /// (`(LMV+HRUN 1)` / `(LMV+HRUN 0)`) where minimum latency matters.
  Future<bool> sendImmediate(String rawCommand) => _serialized(() async {
    try {
      await _ensureSocket();
      _writeFrame(ChristieSerialProtocol.normalizeRaw(rawCommand));
      return true;
    } catch (_) {
      _closeSocket();
      return false;
    }
  });
}
