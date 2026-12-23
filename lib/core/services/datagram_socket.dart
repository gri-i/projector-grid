import 'dart:io';

// dart:io's IOOverrides covers TCP but has no hook for RawDatagramSocket.
// Keep OSC and both sides of multicast discovery behind the same bind point.
abstract base class DatagramOverrides extends IOOverrides {
  Future<RawDatagramSocket> bindDatagram(InternetAddress address, int port);
}

Future<RawDatagramSocket> bindDatagram(InternetAddress address, int port) {
  final io = IOOverrides.current;
  if (io is DatagramOverrides) return io.bindDatagram(address, port);
  return RawDatagramSocket.bind(address, port, reuseAddress: true);
}
