import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:printer_label/desktop.dart';

/// Bus UDP giả lập trong bộ nhớ để nhiều [LanPrintFlagGate] ảo giao tiếp với nhau trong test.
class _FakeLanBus {
  final List<void Function(Map<String, Object?>)> _listeners = [];

  LanFlagTransport attach({bool failStart = false}) =>
      _FakeLanTransport(bus: this, failStart: failStart);

  void broadcast(Map<String, Object?> msg) {
    final copy = Map<String, Object?>.of(msg);
    for (final void Function(Map<String, Object?>) listener in List.of(
      _listeners,
    )) {
      scheduleMicrotask(() => listener(copy));
    }
  }
}

class _FakeLanTransport implements LanFlagTransport {
  _FakeLanTransport({required this.bus, this.failStart = false});

  final _FakeLanBus bus;
  final bool failStart;
  void Function(Map<String, Object?>)? _cb;

  @override
  Future<bool> start(
    void Function(Map<String, Object?> message) onMessage,
  ) async {
    if (failStart) return false;
    _cb = onMessage;
    bus._listeners.add(onMessage);
    return true;
  }

  @override
  Future<void> broadcast(Map<String, Object?> message) async {
    bus.broadcast(message);
  }

  @override
  Future<void> close() async {
    if (_cb != null) {
      bus._listeners.remove(_cb);
      _cb = null;
    }
  }
}

void main() {
  test(
    '10 thiết bị cùng tranh cờ 1 máy in: chạy tuần tự tuyệt đối (maxConcurrent == 1), đủ 10/10',
    () async {
      final bus = _FakeLanBus();
      var active = 0;
      var maxConcurrent = 0;
      var completed = 0;

      final List<LanPrintFlagGate> devices = [
        for (var i = 1; i <= 10; i++)
          LanPrintFlagGate.forTest(
            transport: bus.attach(),
            deviceId: 'dev_${i.toString().padLeft(2, '0')}',
            electionWindow: const Duration(milliseconds: 20),
            holdTtl: const Duration(milliseconds: 400),
            cooldownForBytes: (_) => const Duration(milliseconds: 10),
          ),
      ];

      final List<bool> results = await Future.wait([
        for (final dev in devices)
          dev.run(
            printerKey: 'AA:BB:CC:00:00:01',
            imageBytes: 120000,
            job: () async {
              active++;
              if (active > maxConcurrent) maxConcurrent = active;
              await Future<void>.delayed(const Duration(milliseconds: 12));
              completed++;
              active--;
              return true;
            },
          ),
      ]);

      for (final dev in devices) {
        await dev.dispose();
      }

      expect(results.every((ok) => ok), isTrue);
      expect(completed, 10);
      expect(
        maxConcurrent,
        1,
        reason: 'Không bao giờ có 2 thiết bị cùng gửi vào 1 máy in LAN',
      );
    },
  );

  test(
    '2 máy in LAN khác nhau: chạy song song hoàn toàn không chờ nhau',
    () async {
      final bus = _FakeLanBus();
      final gateA = LanPrintFlagGate.forTest(
        transport: bus.attach(),
        deviceId: 'dev_A',
      );
      final gateB = LanPrintFlagGate.forTest(
        transport: bus.attach(),
        deviceId: 'dev_B',
      );
      final aStarted = Completer<void>();
      final bStarted = Completer<void>();

      final Future<bool> runA = gateA.run(
        printerKey: 'AA:BB:CC:00:00:01',
        imageBytes: 100000,
        job: () async {
          aStarted.complete();
          await bStarted.future.timeout(const Duration(milliseconds: 500));
          return true;
        },
      );
      final Future<bool> runB = gateB.run(
        printerKey: 'AA:BB:CC:00:00:02',
        imageBytes: 100000,
        job: () async {
          await aStarted.future.timeout(const Duration(milliseconds: 500));
          bStarted.complete();
          return true;
        },
      );

      final List<bool> results = await Future.wait([runA, runB]);
      expect(results, [true, true]);
      await gateA.dispose();
      await gateB.dispose();
    },
  );

  test(
    'máy giữ cờ bị rớt mạng/không phát RELEASE: máy sau tự cướp lại sau TTL, không treo',
    () async {
      final bus = _FakeLanBus();
      // Giả lập máy A đang cầm cờ nhưng bị tắt nguồn đột ngột (báo HELD 1 lần rồi im bặt).
      final LanFlagTransport ghost = bus.attach();
      var replied = false;
      await ghost.start((msg) {
        if (msg['t'] == 'C' && !replied) {
          replied = true;
          unawaited(
            ghost.broadcast({
              't': 'H',
              'p': msg['p'],
              'id': 'ghost_dev',
              'left': 120,
            }),
          );
        }
      });

      final gateB = LanPrintFlagGate.forTest(
        transport: bus.attach(),
        deviceId: 'dev_B',
        electionWindow: const Duration(milliseconds: 20),
        holdTtl: const Duration(milliseconds: 200),
      );

      final sw = Stopwatch()..start();
      final bool ok = await gateB.run(
        printerKey: '192.168.1.249',
        imageBytes: 100000,
        job: () async => true,
      );
      sw.stop();

      expect(ok, isTrue);
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(120));
      expect(sw.elapsedMilliseconds, lessThan(1000));
      await gateB.dispose();
      await ghost.close();
    },
  );

  test(
    'job thất bại (trả false): nhả cờ ngay lập tức, không giữ cooldown',
    () async {
      final bus = _FakeLanBus();
      final gate = LanPrintFlagGate.forTest(
        transport: bus.attach(),
        deviceId: 'dev_fail',
        electionWindow: const Duration(milliseconds: 15),
        cooldownForBytes: (_) => const Duration(seconds: 5),
      );

      final sw = Stopwatch()..start();
      final bool ok = await gate.run(
        printerKey: '192.168.1.249',
        imageBytes: 2000000,
        job: () async => false,
      );
      sw.stop();

      expect(ok, isFalse);
      expect(
        sw.elapsedMilliseconds,
        lessThan(500),
        reason: 'In lỗi thì nhả cờ ngay, không chờ cooldown 5s',
      );
      await gate.dispose();
    },
  );

  test(
    'OS/Wi-Fi chặn mở cổng UDP: fallback chạy job luôn, không lỗi',
    () async {
      final bus = _FakeLanBus();
      final gate = LanPrintFlagGate.forTest(
        transport: bus.attach(failStart: true),
        deviceId: 'dev_blocked',
      );

      final bool ok = await gate.run(
        printerKey: '192.168.1.249',
        imageBytes: 100000,
        job: () async => true,
      );
      expect(ok, isTrue);
      await gate.dispose();
    },
  );

  test('cooldown thích ứng theo dung lượng ảnh bill', () {
    expect(
      LanFlagProtocol.cooldownForBytes(150000),
      const Duration(milliseconds: 800),
    );
    expect(
      LanFlagProtocol.cooldownForBytes(800000),
      const Duration(milliseconds: 1500),
    );
    expect(
      LanFlagProtocol.cooldownForBytes(2500000),
      const Duration(milliseconds: 2500),
    );
  });
}
