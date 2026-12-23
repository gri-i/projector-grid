enum ChristieSettingsResult { accepted, rejected, unknown }

class ChristieNetworkSettings {
  const ChristieNetworkSettings(this.ip, this.netmask, this.gateway);
  final String ip, netmask, gateway;
  static int? address(String text) {
    final parts = text.split('.');
    if (parts.length != 4) return null;
    var result = 0;
    for (final part in parts) {
      if (!RegExp(r'^(0|[1-9][0-9]{0,2})$').hasMatch(part)) return null;
      final value = int.parse(part);
      if (value > 255) return null;
      result = (result << 8) | value;
    }
    return result;
  }

  String? get error {
    final host = address(ip), mask = address(netmask), route = address(gateway);
    if (host == null ||
        host >> 24 == 0 ||
        host >> 24 == 127 ||
        host >> 24 >= 224) {
      return 'Enter a valid unicast IPv4 address.';
    }
    if (mask == null) return 'Enter a valid subnet mask.';
    final inverse = 0xffffffff ^ mask;
    if (mask == 0 || inverse < 3 || (inverse & (inverse + 1)) != 0) {
      return 'Use a contiguous subnet mask (/1 to /30).';
    }
    bool usable(int value) =>
        (value & inverse) != 0 && (value & inverse) != inverse;
    if (!usable(host)) {
      return 'The IP cannot be the network or broadcast address.';
    }
    if (route == null ||
        (route != 0 &&
            ((route & mask) != (host & mask) ||
                !usable(route) ||
                route == host))) {
      return 'Gateway must be a different host in this subnet, or 0.0.0.0.';
    }
    return null;
  }

  Map<String, Object> toJson() => {
    'ip': ip,
    'netmask': netmask,
    'gateway': gateway,
  };
}
