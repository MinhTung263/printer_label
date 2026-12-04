import 'dart:math';

/// Các gói tin & quy tắc bầu chọn của giao thức "Cướp cờ" UDP (`CLAIM / HELD / RELEASE`).
abstract final class LanFlagProtocol {
  static const String typeClaim = 'C';
  static const String typeHeld = 'H';
  static const String typeRelease = 'R';

  /// Thời gian giữ cờ sau khi gửi ảnh thành công để máy in kịp xả RAM đệm ra giấy.
  static Duration cooldownForBytes(int imageBytes) {
    if (imageBytes > 1200000) return const Duration(milliseconds: 2500);
    if (imageBytes > 400000) return const Duration(milliseconds: 1500);
    return const Duration(milliseconds: 800);
  }

  static Map<String, Object?> claimMessage({
    required String key,
    required String deviceId,
    required int ts,
    required int ttlMs,
  }) =>
      {'t': typeClaim, 'p': key, 'id': deviceId, 'ts': ts, 'ttl': ttlMs};

  static Map<String, Object?> heldMessage({
    required String key,
    required String deviceId,
    required int leftMs,
  }) =>
      {'t': typeHeld, 'p': key, 'id': deviceId, 'left': leftMs};

  static Map<String, Object?> releaseMessage({
    required String key,
    required String deviceId,
  }) =>
      {'t': typeRelease, 'p': key, 'id': deviceId};

  /// Trả `true` nếu thiết bị kia có quyền ưu tiên cao hơn (`ts` nhỏ hơn, hoặc cùng `ts` mà `id` nhỏ hơn).
  static bool otherWinsElection({
    required int otherTs,
    required String otherId,
    required int myTs,
    required String myId,
  }) =>
      otherTs < myTs || (otherTs == myTs && otherId.compareTo(myId) < 0);

  static String generateDeviceId(Random rng) {
    final int rand = rng.nextInt(1 << 30);
    return 'ep_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${rand.toRadixString(36)}';
  }
}
