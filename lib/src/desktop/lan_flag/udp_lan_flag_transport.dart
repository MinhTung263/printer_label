import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'lan_flag_transport.dart';

/// Tầng UDP broadcast thật trên cổng LAN cố định, gửi song song `255.255.255.255`
/// lẫn địa chỉ broadcast từng subnet IPv4.
class UdpLanFlagTransport implements LanFlagTransport {
  UdpLanFlagTransport({this.port = defaultPort});

  static const int defaultPort = 59100;

  final int port;
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  List<InternetAddress> _targets = [InternetAddress('255.255.255.255')];
  DateTime _targetsRefreshedAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  Future<bool> start(
    void Function(Map<String, Object?> message) onMessage,
  ) async {
    if (_socket != null) return true;
    try {
      final RawDatagramSocket sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reusePort: !Platform.isWindows,
      );
      sock.broadcastEnabled = true;
      _socket = sock;
      _sub = sock.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? dg = sock.receive();
        while (dg != null) {
          _decodeAndForward(dg.data, onMessage);
          dg = sock.receive();
        }
      });
      unawaited(_refreshBroadcastTargets());
      return true;
    } on Object {
      await close();
      return false;
    }
  }

  void _decodeAndForward(
    Uint8List data,
    void Function(Map<String, Object?> message) onMessage,
  ) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(data));
      if (decoded is Map<Object?, Object?>) {
        final mapped = <String, Object?>{
          for (final entry in decoded.entries)
            if (entry.key is String) entry.key! as String: entry.value,
        };
        onMessage(mapped);
      }
    } on Object {
      // Bỏ qua gói tin lạ trên cùng cổng UDP.
    }
  }

  Future<void> _refreshBroadcastTargets() async {
    final now = DateTime.now();
    if (now.difference(_targetsRefreshedAt) < const Duration(seconds: 30)) {
      return;
    }
    _targetsRefreshedAt = now;
    final found = <String, InternetAddress>{
      '255.255.255.255': InternetAddress('255.255.255.255'),
    };
    try {
      final List<NetworkInterface> ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final iface in ifaces) {
        for (final InternetAddress addr in iface.addresses) {
          final List<String> parts = addr.address.split('.');
          if (parts.length == 4 && parts[0] != '127') {
            final bcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
            found[bcast] = InternetAddress(bcast);
          }
        }
      }
    } on Object {
      // Giữ mặc định 255.255.255.255.
    }
    _targets = found.values.toList();
  }

  @override
  Future<void> broadcast(Map<String, Object?> message) async {
    final RawDatagramSocket? sock = _socket;
    if (sock == null) return;
    await _refreshBroadcastTargets();
    final List<int> bytes = utf8.encode(jsonEncode(message));
    for (final InternetAddress target in _targets) {
      try {
        sock.send(bytes, target, port);
      } on Object {
        // Một interface gửi lỗi không chặn các interface khác.
      }
    }
  }

  @override
  Future<void> close() async {
    await _sub?.cancel();
    _sub = null;
    _socket?.close();
    _socket = null;
  }
}
