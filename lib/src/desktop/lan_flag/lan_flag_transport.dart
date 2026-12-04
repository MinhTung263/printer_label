/// Giao diện tầng truyền gói tin UDP cho `LanPrintFlagGate`.
abstract class LanFlagTransport {
  /// Bắt đầu lắng nghe và chuyển gói tin tới [onMessage]. Trả `false` nếu không mở được.
  Future<bool> start(void Function(Map<String, Object?> message) onMessage);

  /// Phát gói tin [message] tới tất cả thiết bị cùng mạng LAN.
  Future<void> broadcast(Map<String, Object?> message);

  /// Đóng socket khi rảnh để tiết kiệm pin.
  Future<void> close();
}
