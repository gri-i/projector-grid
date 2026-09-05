import 'dart:io';
import 'dart:convert';
import 'dart:async';

import 'package:crypto/crypto.dart';

enum ProbeResult { online, unauthorized, offline, unprotected }

class PanasonicProtocolService {
  /// Reads PJLink error status independently of the Panasonic NTCONTROL
  /// telemetry channel. PJLink uses TCP 4352 and may require MD5 auth.
  Future<String> queryPjlinkErrors(
    String ip,
    String password, {
    int port = 4352,
  }) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(seconds: 2),
      );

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

      socket.listen(
        (data) {
          buffer.write(utf8.decode(data, allowMalformed: true));
          pumpLines();
        },
        onDone: () {
          if (lineAvailable != null && !lineAvailable!.isCompleted) {
            lineAvailable!.complete();
          }
        },
      );

      final greeting = await readLine(const Duration(seconds: 2));
      if (greeting.isEmpty) return 'N/A (PJLink timeout)';

      var command = '%1ERST?\r';
      if (greeting.startsWith('PJLINK 1')) {
        final parts = greeting.split(RegExp(r'\s+'));
        if (parts.length < 3) return 'N/A (PJLink bad greeting)';
        final token = parts[2].trim();
        final digest = md5.convert(utf8.encode(password + token)).toString();
        command = '$digest%1ERST?\r';
      }

      socket.write(command);
      await socket.flush();

      var response = '';
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        final remaining = deadline.difference(DateTime.now());
        final line = await readLine(remaining);
        if (line.isEmpty) break;
        if (line.startsWith('%1ERST=') || line.startsWith('PJLINK ERRA')) {
          response = line;
          break;
        }
        response = line;
      }

      if (response.isEmpty) return 'N/A (PJLink timeout)';
      if (response.startsWith('PJLINK ERRA')) return 'N/A (PJLink auth failed)';
      final match = RegExp(r'ERST=([0-9A-Fa-f]+)').firstMatch(response);
      if (match == null) return response;
      final decoded = _decodePjlinkErrors(match.group(1)!);
      return decoded == 'NO ERRORS' ? decoded : 'PJLink $decoded';
    } catch (_) {
      return 'N/A (PJLink unavailable)';
    } finally {
      await socket?.close();
    }
  }

  String _decodePjlinkErrors(String mask) {
    final normalized = mask.trim().padRight(6, '0').substring(0, 6);
    final labels = ['fan', 'lamp', 'temperature', 'cover', 'filter', 'other'];
    final parts = <String>[];
    for (var i = 0; i < normalized.length && i < labels.length; i += 1) {
      final value = normalized[i];
      if (value == '1') {
        parts.add('${labels[i]} warning');
      } else if (value == '2') {
        parts.add('${labels[i]} error');
      } else if (value != '0') {
        parts.add('${labels[i]}=$value');
      }
    }
    return parts.isEmpty ? 'NO ERRORS' : parts.join(', ');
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
      if (selected.startsWith('ER')) {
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
        if (retry.startsWith('ER')) {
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
    final client = HttpClient();
    try {
      final request = await client.get(ip, webPort, path);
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

  Future<void> _configureQuadViaWebLegacy(
    String ip,
    int webPort,
    String login,
    String password,
    String servicePassword,
  ) async {
    var html = await _sendWebKey(ip, webPort, login, password, 'menu');
    var text = _osdText(html).toUpperCase();
    for (var i = 0; i < 6 && !text.contains('PROJECTOR SETUP'); i++) {
      html = await _sendWebKey(ip, webPort, login, password, 'down');
      text = _osdText(html).toUpperCase();
    }
    html = await _sendWebKey(ip, webPort, login, password, 'enter');
    text = _osdText(html).toUpperCase();
    for (var i = 0; i < 8 && !text.contains('SERVICE PASSWORD'); i++) {
      html = await _sendWebKey(ip, webPort, login, password, 'down');
      text = _osdText(html).toUpperCase();
    }
    await _sendWebKey(ip, webPort, login, password, 'enter');
    for (final digit in servicePassword.split('')) {
      await _sendWebKey(ip, webPort, login, password, digit);
    }
    await _sendWebKey(ip, webPort, login, password, 'enter');
    await _sendWebKey(ip, webPort, login, password, 'menu');
    html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    text = _osdText(html).toUpperCase();
    if (text.contains('MAIN MENU')) {
      html = await _sendWebKey(ip, webPort, login, password, 'down');
      html = await _sendWebKey(ip, webPort, login, password, 'enter');
    }
    text = _osdText(html).toUpperCase();
    for (var i = 0; i < 8 && !text.contains('MAX AVAILABLE LAMPS'); i++) {
      html = await _sendWebKey(ip, webPort, login, password, 'down');
      text = _osdText(html).toUpperCase();
    }
    await _sendWebKey(ip, webPort, login, password, 'right');
    await _sendWebKey(ip, webPort, login, password, 'enter');
    html = await _webRequest(
      ip,
      webPort,
      login,
      password,
      '/cgi-bin/get_osd.cgi?lang=e',
    );
    text = _osdText(html).toUpperCase();
    for (var i = 0; i < 8 && !text.contains('LAMP SELECT'); i++) {
      html = await _sendWebKey(ip, webPort, login, password, 'down');
      text = _osdText(html).toUpperCase();
    }
    await _sendWebKey(ip, webPort, login, password, 'right');
    await _sendWebKey(ip, webPort, login, password, 'enter');
    await _sendWebKey(ip, webPort, login, password, 'menu');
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
    if (modelResponse == 'Timeout' ||
        modelResponse.contains('Error') ||
        modelResponse.isEmpty) {
      return null;
    }
    if (modelResponse == 'ERRA') {
      return {'ip': ip, 'name': ip, 'status': 'auth_error'};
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

  /// Probes a projector to determine its reachability and auth status without
  /// fetching full telemetry. Returns [ProbeResult.online] if reachable with valid
  /// credentials, [ProbeResult.unprotected] if reachable in non-protected mode,
  /// [ProbeResult.unauthorized] if reachable but auth fails, and [ProbeResult.offline]
  /// if not reachable at all.
  Future<ProbeResult> probeProjector(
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
    if (response == 'Timeout' ||
        response.contains('Error') ||
        response.isEmpty) {
      return ProbeResult.offline;
    }
    if (response == 'ERRA') {
      return ProbeResult.unauthorized;
    }
    if (response.startsWith('ER')) {
      return ProbeResult.offline;
    }
    return isProtected ? ProbeResult.online : ProbeResult.unprotected;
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
  Future<(String, bool)> _sendSingleCommandEx(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    Socket? socket;
    StreamSubscription? subscription;
    try {
      socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(seconds: 4),
      );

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
      );

      final initResponse = await currentCompleter.future.timeout(
        const Duration(seconds: 5),
      );

      if (!initResponse.startsWith('NTCONTROL')) {
        await subscription.cancel();
        return ('Error: Invalid Handshake', false);
      }

      // Detect protected mode from the handshake: "NTCONTROL 1 TOKEN" vs "NTCONTROL 0"
      final isProtected = initResponse.contains(' 1 ');
      String commandPrefix = '00';
      if (isProtected) {
        final tokenMatch = RegExp(r'NTCONTROL\s1\s([0-9a-fA-F]{8})')
            .firstMatch(initResponse);
        if (tokenMatch != null) {
          final token = tokenMatch.group(1)!;
          final hashStr = '$login:$password:$token';
          commandPrefix = '${md5.convert(utf8.encode(hashStr))}00';
        }
      }

      currentCompleter = Completer<String>();
      processBuffer();

      final fullCmd = '$commandPrefix$cmd\r';
      socket.add(ascii.encode(fullCmd));
      await socket.flush();

      final response = await currentCompleter.future.timeout(
        const Duration(seconds: 5),
      );

      // Responses are always prefixed with '00' regardless of auth mode.
      // Strip exactly 2 chars from the front rather than searching for '00',
      // which could match inside a model name and strip the wrong amount.
      final trimmed = response.trim();
      final result = trimmed.startsWith('00') && trimmed.length > 2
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

  /// Sends an action command to the projector without expecting complex telemetry back.
  Future<bool> sendCommand(
    String ip,
    int port,
    String login,
    String password,
    String cmd,
  ) async {
    final response = await _sendSingleCommand(ip, port, login, password, cmd);
    if (response == 'Timeout' || response.startsWith('ER')) {
      return false;
    }
    return true;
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
    if (response == 'Timeout' || response.startsWith('ER')) {
      return null;
    }
    return response;
  }

  /// Polls all essential telemetry points for the Monitoring Table
  Future<Map<String, dynamic>?> pollProjectorTelemetry(
    String ip,
    int port,
    String login,
    String password,
  ) async {
    final modelResponse = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QID',
    );
    if (modelResponse == 'Timeout' ||
        modelResponse.contains('Error') ||
        modelResponse.contains('ERRA')) {
      return null;
    }

    final Map<String, dynamic> telemetry = {};
    telemetry['modelName'] = modelResponse;

    telemetry['serialNumber'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QSN',
    );
    telemetry['power'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QPW',
    );
    telemetry['shutter'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QSH',
    );
    telemetry['input'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QIN',
    );
    telemetry['signal'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QVX:NSGS1',
    );
    telemetry['runtime'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QVX:RTMS1',
    );
    telemetry['intakeTemp'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QTM:0',
    );
    telemetry['exhaustTemp'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QTM:1',
    );
    telemetry['acVoltage'] = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QVX:VMOI2',
    );
    // QVX:ERRS2 is not implemented by the NTCONTROL command set on these
    // models and returns ER401 on every poll.  Keep the field explicit so the
    // UI does not mistake an unsupported diagnostic query for a hardware
    // fault.  PJLink ERST? can be added separately when PJLink is configured.
    telemetry['errors'] = await queryPjlinkErrors(ip, password);
    final lampStatus = await _sendSingleCommand(
      ip,
      port,
      login,
      password,
      'QLS',
    );
    telemetry['activeLamps'] = _activeLampCount(lampStatus);

    return telemetry;
  }

  /// Panasonic QLS encodes the active lamp combination as a number.
  static int _activeLampCount(String value) => switch (value.trim()) {
    '1' => 4,
    '2' || '3' => 2,
    '4' || '5' || '6' || '7' => 3,
    '8' || '9' || '10' || '11' => 1,
    '0' => 0,
    _ => -1,
  };
}
