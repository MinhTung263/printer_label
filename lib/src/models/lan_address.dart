/// Địa chỉ mạng LAN của máy in (`host` + `port`, mặc định `9100`).
///
/// Quy ước chuẩn lưu trữ (tương thích ngược với dữ liệu cũ):
/// - Cổng `9100` → chỉ lưu IP trần (`192.168.1.50`).
/// - Cổng khác `9100` → lưu dạng `ip:port` (`192.168.1.50:9101`).
class LanAddress {
  static const int defaultPort = 9100;

  final String host;
  final int port;

  const LanAddress({required this.host, this.port = defaultPort});

  /// Cổng TCP hợp lệ (`1..65535`).
  static bool isValidPort(int? port) =>
      port != null && port >= 1 && port <= 65535;

  /// Kiểm tra [value] có phải IPv4 thuần hợp lệ không.
  static bool isValidIpv4(String? value) {
    if (value == null) return false;
    final parts = value.trim().split('.');
    if (parts.length != 4) return false;
    for (final part in parts) {
      if (part.isEmpty || part.length > 3) return false;
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return false;
    }
    return true;
  }

  /// Tách địa chỉ dạng `192.168.1.50`, `192.168.1.50:9101`, `LAN:192.168.1.50`
  /// hoặc `LAN:192.168.1.50:9101`.
  ///
  /// Trả `null` nếu host không phải IPv4 hợp lệ hoặc port ngoài `1..65535`.
  static LanAddress? tryParse(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('LAN:')) s = s.substring(4).trim();
    if (s.isEmpty) return null;

    final colon = s.indexOf(':');
    if (colon < 0) {
      return isValidIpv4(s) ? LanAddress(host: s) : null;
    }
    // Không cho phép nhiều dấu ':' (tránh nhận nhầm MAC/IPv6).
    if (s.indexOf(':', colon + 1) >= 0) return null;
    final host = s.substring(0, colon).trim();
    final portText = s.substring(colon + 1).trim();
    if (!isValidIpv4(host) || portText.isEmpty) return null;
    final port = int.tryParse(portText);
    if (!isValidPort(port)) return null;
    return LanAddress(host: host, port: port!);
  }

  /// Tách lỏng cho đường kết nối / key (giữ host kể cả khi chưa kiểm IPv4).
  static LanAddress parseLoose(String raw, {int fallbackPort = defaultPort}) {
    var s = raw.trim();
    if (s.startsWith('LAN:')) s = s.substring(4).trim();
    final colon = s.lastIndexOf(':');
    if (colon <= 0) {
      return LanAddress(host: s, port: fallbackPort);
    }
    final host = s.substring(0, colon).trim();
    final parsedPort = int.tryParse(s.substring(colon + 1).trim());
    if (isValidPort(parsedPort)) {
      return LanAddress(host: host, port: parsedPort!);
    }
    return LanAddress(host: s, port: fallbackPort);
  }

  /// Format chuẩn từ [host] và [port] (`9100` → chỉ `host`, khác `9100` → `host:port`).
  static String format(String host, {int? port}) {
    final clean = host.trim();
    if (clean.isEmpty) return '';
    final p = isValidPort(port) ? port! : defaultPort;
    return p == defaultPort ? clean : '$clean:$p';
  }

  /// Địa chỉ chuẩn hoá để lưu trữ / làm khoá kết nối.
  String get normalized => format(host, port: port);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LanAddress && host == other.host && port == other.port;

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => normalized;
}
