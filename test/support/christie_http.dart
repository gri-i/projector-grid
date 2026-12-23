import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

extension ChristieHttp on HttpServer {
  /// Stream.listen does not await asynchronous handlers. Stop dispatching new
  /// requests and drain the existing ones before the test disposes its client
  /// and force-closes the server. Handler failures still reach the test zone.
  void serveChristie(Future<void> Function(HttpRequest) handle) {
    final active = <Future<void>>{};
    final subscription = listen((request) async {
      final response = handle(request);
      active.add(response);
      try {
        await response;
      } finally {
        active.remove(response);
      }
    });
    // Registered after resource cleanup, so this runs first (LIFO).
    addTearDown(() async {
      await subscription.cancel();
      await Future.wait(active);
    });
  }
}
