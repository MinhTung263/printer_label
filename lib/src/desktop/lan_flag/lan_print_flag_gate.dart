import 'dart:async';
import 'dart:math';

import 'lan_flag_protocol.dart';
import 'lan_flag_transport.dart';
import 'printer_flag_state.dart';
import 'udp_lan_flag_transport.dart';

/// Cơ chế "Cướp cờ" ngang hàng qua UDP broadcast giữa nhiều thiết bị cùng Wi-Fi LAN
/// để xếp hàng tuần tự trước khi mở cổng TCP 9100 tới máy in nhiệt.
class LanPrintFlagGate {
  LanPrintFlagGate._({
    LanFlagTransport? transport,
    String? deviceId,
    Duration? electionWindow,
    Duration? holdTtl,
    Duration? maxWait,
    Duration? idleCloseAfter,
    Duration Function(int imageBytes)? cooldownForBytes,
    int Function()? nowMicros,
  })  : _transport = transport ?? UdpLanFlagTransport(),
        _deviceId = deviceId ?? LanFlagProtocol.generateDeviceId(_rng),
        _electionWindow = electionWindow ?? const Duration(milliseconds: 140),
        _holdTtl = holdTtl ?? const Duration(seconds: 8),
        _maxWait = maxWait ?? const Duration(seconds: 25),
        _idleCloseAfter = idleCloseAfter ?? const Duration(seconds: 60),
        _cooldownForBytes =
            cooldownForBytes ?? LanFlagProtocol.cooldownForBytes,
        _nowMicros = nowMicros ?? _systemMicros;

  // Chỉ dùng cho test.
  factory LanPrintFlagGate.forTest({
    required LanFlagTransport transport,
    required String deviceId,
    Duration electionWindow = const Duration(milliseconds: 25),
    Duration holdTtl = const Duration(milliseconds: 300),
    Duration maxWait = const Duration(seconds: 5),
    Duration idleCloseAfter = const Duration(seconds: 60),
    Duration Function(int imageBytes)? cooldownForBytes,
    int Function()? nowMicros,
  }) =>
      LanPrintFlagGate._(
        transport: transport,
        deviceId: deviceId,
        electionWindow: electionWindow,
        holdTtl: holdTtl,
        maxWait: maxWait,
        idleCloseAfter: idleCloseAfter,
        cooldownForBytes:
            cooldownForBytes ?? (_) => const Duration(milliseconds: 15),
        nowMicros: nowMicros,
      );

  static final LanPrintFlagGate instance = LanPrintFlagGate._();
  static final Random _rng = Random();

  static int _systemMicros() => DateTime.now().microsecondsSinceEpoch;

  final LanFlagTransport _transport;
  final String _deviceId;
  final Duration _electionWindow;
  final Duration _holdTtl;
  final Duration _maxWait;
  final Duration _idleCloseAfter;
  final Duration Function(int imageBytes) _cooldownForBytes;
  final int Function() _nowMicros;

  final Map<String, PrinterFlagState> _states = {};
  bool _started = false;
  int _activeRuns = 0;
  Timer? _idleTimer;

  /// Cướp cờ cho máy in [printerKey] rồi chạy [job].
  Future<bool> run({
    required String printerKey,
    required int imageBytes,
    required Future<bool> Function() job,
  }) async {
    final String key = printerKey.trim().toUpperCase();
    if (key.isEmpty) return job();

    _idleTimer?.cancel();
    _activeRuns++;
    var acquired = false;
    try {
      if (!await _ensureStarted()) return await job();
      acquired = await _acquire(key);
      final bool ok = await job();
      if (ok && acquired) {
        await _holdCooldown(key: key, imageBytes: imageBytes);
      }
      return ok;
    } finally {
      if (acquired) await _release(key);
      if (--_activeRuns <= 0) _scheduleIdleClose();
    }
  }

  /// Đóng socket UDP khi không còn dùng.
  Future<void> dispose() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    _started = false;
    _states.clear();
    await _transport.close();
  }

  Future<bool> _ensureStarted() async {
    if (_started) return true;
    final bool ok = await _transport.start(_onMessage);
    if (ok) _started = true;
    return ok;
  }

  void _scheduleIdleClose() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleCloseAfter, () {
      if (_activeRuns <= 0) unawaited(dispose());
    });
  }

  Future<void> _holdCooldown({
    required String key,
    required int imageBytes,
  }) async {
    final Duration cooldown = _cooldownForBytes(imageBytes);
    if (cooldown <= Duration.zero) return;
    _states[key]?.holdUntil = DateTime.now().add(cooldown);
    await Future<void>.delayed(cooldown);
  }

  void _onMessage(Map<String, Object?> msg) {
    final Object? rawKey = msg['p'];
    final Object? rawId = msg['id'];
    final Object? rawType = msg['t'];
    if (rawKey is! String || rawId is! String || rawType is! String) return;
    if (rawId == _deviceId) return;

    final PrinterFlagState? st = _states[rawKey];
    if (st == null) return;
    switch (rawType) {
      case LanFlagProtocol.typeClaim:
        _handleClaim(key: rawKey, otherId: rawId, msg: msg, state: st);
      case LanFlagProtocol.typeHeld:
        st.contested = true;
        if (msg['left'] is num) st.hintedLeftMs = (msg['left']! as num).toInt();
      case LanFlagProtocol.typeRelease:
        st.notifyReleased();
    }
  }

  void _handleClaim({
    required String key,
    required String otherId,
    required Map<String, Object?> msg,
    required PrinterFlagState state,
  }) {
    if (state.holding) {
      final DateTime? until = state.holdUntil;
      final int leftMs = until == null
          ? _holdTtl.inMilliseconds
          : max(100, until.difference(DateTime.now()).inMilliseconds);
      unawaited(
        _transport.broadcast(
          LanFlagProtocol.heldMessage(
            key: key,
            deviceId: _deviceId,
            leftMs: leftMs,
          ),
        ),
      );
      return;
    }
    final int? myTs = state.wantTs;
    if (myTs == null) return;
    final int otherTs = (msg['ts'] is num) ? (msg['ts']! as num).toInt() : 0;
    if (LanFlagProtocol.otherWinsElection(
      otherTs: otherTs,
      otherId: otherId,
      myTs: myTs,
      myId: _deviceId,
    )) {
      state.contested = true;
    }
  }

  Future<bool> _acquire(String key) async {
    final PrinterFlagState st = _states.putIfAbsent(key, PrinterFlagState.new);
    final DateTime deadline = DateTime.now().add(_maxWait);

    while (DateTime.now().isBefore(deadline)) {
      final int ts = _nowMicros();
      st
        ..contested = false
        ..hintedLeftMs = null
        ..releaseWaiter = Completer<void>()
        ..wantTs = ts;

      final Map<String, Object?> claim = LanFlagProtocol.claimMessage(
        key: key,
        deviceId: _deviceId,
        ts: ts,
        ttlMs: _holdTtl.inMilliseconds,
      );
      await _broadcastTwice(claim);
      await Future<void>.delayed(_electionWindow);

      if (!st.contested) {
        st
          ..holding = true
          ..holdUntil = DateTime.now().add(_holdTtl)
          ..wantTs = null
          ..releaseWaiter = null;
        return true;
      }
      st.wantTs = null;
      if (!await _waitForReleaseOrTtl(state: st, deadline: deadline)) break;
    }

    st
      ..wantTs = null
      ..releaseWaiter = null;
    return false;
  }

  Future<bool> _waitForReleaseOrTtl({
    required PrinterFlagState state,
    required DateTime deadline,
  }) async {
    final int waitMs = min(
      _holdTtl.inMilliseconds,
      max(150, state.hintedLeftMs ?? _holdTtl.inMilliseconds),
    );
    final Duration remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return false;
    final waitDur = Duration(milliseconds: waitMs);
    final cap = remaining < waitDur ? remaining : waitDur;
    await state.releaseWaiter?.future.timeout(cap, onTimeout: () {});
    await Future<void>.delayed(Duration(milliseconds: 15 + _rng.nextInt(55)));
    return true;
  }

  Future<void> _release(String key) async {
    final PrinterFlagState? st = _states[key];
    if (st != null) {
      st
        ..holding = false
        ..holdUntil = null;
    }
    await _broadcastTwice(
      LanFlagProtocol.releaseMessage(key: key, deviceId: _deviceId),
    );
  }

  Future<void> _broadcastTwice(Map<String, Object?> msg) async {
    await _transport.broadcast(msg);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _transport.broadcast(msg);
  }
}
