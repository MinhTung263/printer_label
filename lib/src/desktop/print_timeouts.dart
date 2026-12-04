/// Hạn chờ gửi dữ liệu tới máy in, nới theo dung lượng (cùng công thức app di động:
/// `PrintNativeTimeouts.printFor`).
abstract final class PrintTimeouts {
  static const Duration base = Duration(seconds: 60);
  static const Duration max = Duration(minutes: 10);

  /// Tốc độ nhận tối thiểu (≈ máy in rất chậm / Wi-Fi yếu).
  static const int _minBytesPerSecond = 8 * 1024;

  /// [base] + thời gian nhận [bytes] byte × [quantity] bản ở tốc độ tối thiểu, tối đa [max].
  static Duration printFor(int bytes, {int quantity = 1}) {
    final total = bytes * (quantity < 1 ? 1 : quantity);
    final d = base + Duration(milliseconds: total * 1000 ~/ _minBytesPerSecond);
    return d > max ? max : d;
  }
}
