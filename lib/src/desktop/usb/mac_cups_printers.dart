import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../paper_status.dart';
import '../port_queue.dart';
import '../printer_port.dart';
import 'usb_printer_info.dart';

/// Máy in USB trên macOS qua CUPS có sẵn của hệ điều hành, KHÔNG cần driver
/// hãng: máy in cắm vào được tạo một hàng in RAW (`lpadmin -m raw`) — CUPS
/// chuyển nguyên byte ESC/POS xuống máy in. Địa chỉ `cups:<tên hàng in>`.
///
/// - [list]: hàng in đang có (máy USB lên đầu) + máy in USB CUPS thấy mà chưa
///   có hàng in ([UsbPrinterInfo.setupPort] là URI `usb://...`).
/// - [createRawQueue]: tạo hàng in — tài khoản quản trị của Mac (mặc định) tạo
///   được không cần mật khẩu; tài khoản thường thì macOS từ chối.
abstract final class MacCupsPrinters {
  static const prefix = 'cups:';

  /// Tên hàng in do app tạo.
  static const queuePrefix = 'EasyPOS_';

  static const _timeout = Duration(seconds: 15);

  static Future<List<UsbPrinterInfo>> list() async {
    final queues = parseLpstat(await _run('lpstat', ['-v']));
    final devices = parseLpinfo(
      await _run('lpinfo', ['--include-schemes', 'usb', '-v']),
    );
    final used = {for (final q in queues) q.uri};
    final items = [
      for (final q in queues)
        // Hàng in USB còn sót lại sau khi rút máy (CUPS không tự xoá): máy không còn cắm
        // thì không liệt kê — khách thấy "máy in ma" dù không cắm gì.
        if (!q.uri.startsWith('usb:') || devices.contains(q.uri))
          UsbPrinterInfo(
            address: '$prefix${q.name}',
            name: q.name.startsWith(queuePrefix)
                ? q.name.substring(queuePrefix.length).replaceAll('_', ' ')
                : q.name,
            detail: q.uri.startsWith('usb:') ? 'USB' : q.uri.split(':').first,
          ),
    ]..sort(
        (a, b) => (a.detail == 'USB' ? 0 : 1) - (b.detail == 'USB' ? 0 : 1),
      );
    return [
      ...items,
      for (final uri in devices)
        if (!used.contains(uri))
          UsbPrinterInfo(
            address: '',
            name: modelOf(uri),
            detail: 'USB · chưa có hàng in',
            setupPort: uri,
          ),
    ];
  }

  /// Lý do lần [createRawQueue] gần nhất thất bại (hiện cho người dùng); `null` khi
  /// vừa thành công.
  static String? lastError;

  /// Chạy lệnh hệ thống — thay được trong test.
  static Future<ProcessResult> Function(String cmd, List<String> args)
      processRunner = (cmd, args) => Process.run(cmd, args);

  /// Driver "Generic PostScript" có sẵn trong CUPS của macOS. macOS mới (14+) KHÔNG
  /// còn cho tạo hàng in `raw` ("Raw queues are no longer supported"), nên tạo hàng in
  /// bằng driver này: gửi byte bằng `lp -o raw` vẫn đi thẳng xuống máy in, không qua
  /// bộ lọc của driver.
  static const genericDriver = 'drv:///sample.drv/generic.ppd';

  /// Tạo hàng in cho máy in USB [uri] để gửi byte thô ESC/POS / TSPL. Trả địa chỉ
  /// hàng in mới, `null` khi không tạo được (xem [lastError]).
  ///
  /// Thử lần lượt: hàng in `raw` (macOS cũ) → driver Generic PostScript (macOS mới);
  /// cách nào bị từ chối vì thiếu quyền thì thử lại với hộp hỏi mật khẩu quản trị của
  /// macOS.
  static Future<String?> createRawQueue(String uri) async {
    lastError = null;
    final name = queueNameFor(uri);
    String? failure;
    for (final model in ['raw', genericDriver]) {
      var r = await _lpadmin(name, uri, model);
      if (r.exitCode != 0 && needsAuthorization('${r.stderr}')) {
        r = await _lpadminElevated(name, uri, model);
      }
      if (r.exitCode == 0) {
        if (await exists('$prefix$name')) return '$prefix$name';
        failure = 'Đã gửi lệnh tạo hàng in nhưng macOS chưa ghi nhận';
        continue;
      }
      failure = friendlyError('${r.stderr}');
      // macOS không còn hàng in raw: chuyển sang driver Generic ngay.
      if (!rawUnsupported('${r.stderr}') && model == 'raw') break;
    }
    lastError = failure ?? 'Không tạo được hàng in cho máy in USB';
    return null;
  }

  static List<String> _lpadminArgs(String name, String uri, String model) => [
        '-p',
        name,
        '-E',
        '-v',
        uri,
        '-m',
        model,
        '-o',
        'printer-is-shared=false',
      ];

  static Future<ProcessResult> _lpadmin(
    String name,
    String uri,
    String model,
  ) async {
    try {
      return await processRunner(
        'lpadmin',
        _lpadminArgs(name, uri, model),
      ).timeout(_timeout);
    } catch (e) {
      return ProcessResult(0, 1, '', '$e');
    }
  }

  /// Chạy `lpadmin` qua hộp mật khẩu quản trị của macOS (`osascript ... with
  /// administrator privileges`): tài khoản không có quyền sẵn vẫn cài được sau khi
  /// nhập mật khẩu một lần. Người dùng bấm Huỷ thì thất bại.
  static Future<ProcessResult> _lpadminElevated(
    String name,
    String uri,
    String model,
  ) async {
    final command = [
      'lpadmin',
      ..._lpadminArgs(name, uri, model),
    ].map(shellQuote).join(' ');
    try {
      return await processRunner('osascript', [
        '-e',
        'do shell script ${appleScriptQuote(command)} with administrator privileges',
      ]).timeout(const Duration(minutes: 2));
    } catch (e) {
      return ProcessResult(0, 1, '', '$e');
    }
  }

  /// Câu lỗi của `lpadmin` do thiếu quyền (cần hỏi mật khẩu quản trị).
  static bool needsAuthorization(String stderr) {
    final s = stderr.toLowerCase();
    return s.contains('unauthorized') ||
        s.contains('forbidden') ||
        s.contains('not authorized') ||
        s.contains('authentication') ||
        s.contains('permission denied');
  }

  /// macOS mới không còn tạo được hàng in `raw`.
  static bool rawUnsupported(String stderr) =>
      stderr.toLowerCase().contains('raw queues are no longer supported');

  /// Câu lỗi dễ hiểu cho người dùng.
  static String friendlyError(String stderr) {
    final s = stderr.trim();
    if (s.isEmpty) return 'Không tạo được hàng in cho máy in USB';
    if (rawUnsupported(s)) {
      return 'macOS này không còn cho tạo hàng in thô; đang dùng cách khác';
    }
    if (s.toLowerCase().contains('user canceled') ||
        s.toLowerCase().contains('-128')) {
      return 'Bạn đã huỷ nhập mật khẩu quản trị';
    }
    if (needsAuthorization(s)) {
      return 'Cần mật khẩu quản trị của máy Mac để cài máy in USB';
    }
    // Dòng cuối của stderr thường là lý do thật.
    return s.split('\n').where((l) => l.trim().isNotEmpty).last.trim();
  }

  /// Bọc [s] trong nháy đơn cho shell (`'` → `'\''`).
  static String shellQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";

  /// Bọc [s] thành chuỗi AppleScript (thoát `\` và `"`).
  static String appleScriptQuote(String s) =>
      '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

  static Future<bool> exists(String address) async {
    final name = address.substring(prefix.length);
    return parseLpstat(await _run('lpstat', ['-v'])).any((q) => q.name == name);
  }

  /// Hàng in còn và máy in USB của nó đang cắm (hàng in mạng: chỉ cần còn).
  static Future<bool> present(String address) async {
    final name = address.substring(prefix.length);
    final queue = parseLpstat(
      await _runCached('lpstat', ['-v']),
    ).where((q) => q.name == name).firstOrNull;
    if (queue == null) return false;
    if (!queue.uri.startsWith('usb:')) return true;
    final devices = parseLpinfo(
      await _runCached('lpinfo', ['--include-schemes', 'usb', '-v']),
    );
    return devices.contains(queue.uri);
  }

  /// `device for Q: usb://...` (dòng của `lpstat -v`, cả bản tiếng Anh).
  static List<({String name, String uri})> parseLpstat(String out) {
    final re = RegExp(r'^device for ([^:]+):\s*(\S+)', multiLine: true);
    return [
      for (final m in re.allMatches(out))
        (name: m.group(1)!.trim(), uri: m.group(2)!.trim()),
    ];
  }

  /// URI thiết bị (`usb://...`) của hàng in [address]; `null` khi không có hàng in đó.
  static Future<String?> uriOf(String address) async {
    final name = address.substring(prefix.length);
    return parseLpstat(
      await _run('lpstat', ['-v']),
    ).where((q) => q.name == name).firstOrNull?.uri;
  }

  /// Chuỗi định danh IEEE 1284 (`device-id`) của máy in USB đang cắm sau hàng in [address]
  /// (`cups:<tên>`); `null` khi không có / máy chưa cắm.
  static Future<String?> deviceIdOf(String address) async {
    final name = address.substring(prefix.length);
    final uri = parseLpstat(
      await _run('lpstat', ['-v']),
    ).where((q) => q.name == name).firstOrNull?.uri;
    if (uri == null) return null;
    final out = await _run('lpinfo', ['-l', '--include-schemes', 'usb', '-v']);
    return parseLpinfoDeviceIds(out)[uri];
  }

  /// `lpinfo -l -v`: các khối `Device: uri = ...` + `device-id = ...` → `{uri: device-id}`.
  static Map<String, String> parseLpinfoDeviceIds(String out) {
    final map = <String, String>{};
    String? uri;
    for (final line in out.split('\n')) {
      final u = RegExp(r'^\s*Device:\s*uri\s*=\s*(\S+)').firstMatch(line);
      if (u != null) {
        uri = u.group(1);
        continue;
      }
      final d = RegExp(r'^\s*device-id\s*=\s*(.*)$').firstMatch(line);
      if (d != null && uri != null && d.group(1)!.trim().isNotEmpty) {
        map[uri] = d.group(1)!.trim();
      }
    }
    return map;
  }

  /// URI máy in USB trong `lpinfo -v` (`direct usb://Hãng/Model?serial=...`).
  static List<String> parseLpinfo(String out) => [
        for (final line in out.split('\n'))
          if (RegExp(r'^\s*direct\s+usb://').hasMatch(line))
            line.trim().split(RegExp(r'\s+'))[1],
      ];

  /// `usb://XPrinter/XP-80C?serial=123` → `XPrinter XP-80C`.
  static String modelOf(String uri) {
    final path = Uri.decodeComponent(
      uri.replaceFirst(RegExp('^usb://'), '').split('?').first,
    );
    final name = path.replaceAll('/', ' ').trim();
    return name.isEmpty ? 'Máy in USB' : name;
  }

  /// Tên hàng in hợp lệ với CUPS (chữ, số, `_`), kèm đuôi serial để hai máy
  /// cùng model không trùng tên.
  static String queueNameFor(String uri) {
    String clean(String s) => s
        .replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final model = clean(modelOf(uri));
    final serial = clean(Uri.tryParse(uri)?.queryParameters['serial'] ?? '');
    final tail =
        serial.length > 6 ? serial.substring(serial.length - 6) : serial;
    final base = model.isEmpty ? 'USB' : model;
    return '$queuePrefix$base${tail.isEmpty ? '' : '_$tail'}';
  }

  static final Map<String, (DateTime, String)> _cache = {};

  /// Như [_run] nhưng dùng lại kết quả vừa chạy trong [ttl] — dò rút / cắm dày (mỗi 1,5s, nhiều
  /// máy in) không đẻ hàng loạt tiến trình `lpstat` / `lpinfo`.
  static Future<String> _runCached(
    String cmd,
    List<String> args, {
    Duration ttl = const Duration(milliseconds: 1000),
  }) async {
    final key = '$cmd ${args.join(' ')}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().difference(hit.$1) < ttl) return hit.$2;
    final out = await _run(cmd, args);
    _cache[key] = (DateTime.now(), out);
    return out;
  }

  static Future<String> _run(String cmd, List<String> args) async {
    try {
      final r = await processRunner(cmd, args).timeout(_timeout);
      return '${r.stdout}';
    } catch (_) {
      return '';
    }
  }
}

/// Phiên gửi liên tục tới một máy in USB qua backend `usb` của CUPS.
///
/// Vì sao không dùng `lp` cho từng lệnh: mỗi lệnh `lp` thành một việc in của CUPS, và backend USB giữ máy
/// in KHÔNG DƯỚI 7 GIÂY sau mỗi việc ("Waiting for read thread to exit") — in liên tiếp thì mỗi phiếu
/// cách nhau ≥7s (đã đo: việc thứ hai bắt đầu sau 7,2s). Dữ liệu thật ra tới máy in ngay đầu việc; phần
/// chờ nằm SAU khi gửi xong. Nên mở MỘT backend, đưa dữ liệu vào stdin (`/dev/stdin`) và giữ mở: các
/// phiếu sau đi thẳng vào máy in (độ trễ ~0). Hết [idle] không có phiếu thì đóng (backend thoát sau ≤7s).
class MacUsbSession {
  MacUsbSession._(this.process, this.queue);

  /// Đường dẫn backend USB của CUPS (đổi được để kiểm thử bằng backend giả).
  static String backendPath = '/usr/libexec/cups/backend/usb';

  /// Không có phiếu trong chừng này thì đóng phiên (nhả máy in cho chương trình khác).
  static Duration idle = const Duration(seconds: 90);

  static final Map<String, MacUsbSession> _sessions = {};

  final Process process;
  final String queue;
  final List<String> log = [];
  bool closed = false;
  bool closing = false;
  bool connected = false;
  Timer? _idleTimer;
  final Completer<void> _connected = Completer<void>();

  static bool get available =>
      Platform.isMacOS && File(backendPath).existsSync();

  /// Phiên đang mở và đã nối máy in của hàng in [queue] (không mở mới); `null` nếu chưa có.
  static MacUsbSession? peek(String queue) {
    final s = _sessions[queue];
    return s != null && s.connected && !s.closed && !s.closing ? s : null;
  }

  /// Phiên đang mở của hàng in [queue] (hoặc mở mới); `null` khi không mở được.
  static Future<MacUsbSession?> of(String queue, String uri) async {
    var s = _sessions[queue];
    if (s != null && s.closing && !s.closed) {
      // Phiên cũ đang đóng (backend còn giữ máy in tới ≤7s): chờ thoát rồi mở phiên mới.
      await s.process.exitCode.timeout(
        const Duration(seconds: 12),
        onTimeout: () => -1,
      );
    }
    s = _sessions[queue];
    if (s != null && !s.closed && !s.closing) return s;
    _sessions.remove(queue);
    if (!available) return null;
    try {
      final p = await Process.start(
        backendPath,
        [
          '1',
          Platform.environment['USER'] ?? 'easypos',
          'EasyPOS',
          '1',
          '',
          '/dev/stdin',
        ],
        environment: {'DEVICE_URI': uri},
      );
      s = MacUsbSession._(p, queue);
      _sessions[queue] = s;
      s._watch();
      return s;
    } catch (_) {
      return null;
    }
  }

  void _watch() {
    void onLine(String line) {
      if (log.length > 60) log.removeAt(0);
      log.add(line);
      if (!connected && line.contains('Sending data to printer')) {
        connected = true;
        if (!_connected.isCompleted) _connected.complete();
      }
    }

    unawaited(
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach(onLine),
    );
    unawaited(process.stdout.drain<void>());
    unawaited(
      process.exitCode.then((_) {
        closed = true;
        if (identical(_sessions[queue], this)) _sessions.remove(queue);
        if (!_connected.isCompleted) {
          _connected.completeError(StateError('backend thoát'));
        }
      }),
    );
  }

  /// Chờ backend nối được máy in (lần gửi đầu của phiên).
  Future<bool> waitConnected(Duration timeout) async {
    try {
      await _connected.future.timeout(timeout);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Đưa [data] vào máy in; ném lỗi nếu phiên đã hỏng.
  Future<void> write(Uint8List data) async {
    if (closed || closing) throw StateError('phiên USB đã đóng');
    _idleTimer?.cancel();
    process.stdin.add(data);
    await process.stdin.flush();
    _idleTimer = Timer(idle, close);
  }

  /// Đóng phiên (backend thoát sau ≤7s).
  Future<void> close() async {
    if (closing || closed) return;
    closing = true;
    _idleTimer?.cancel();
    try {
      await process.stdin.close();
    } catch (_) {}
  }

  /// Bỏ phiên ngay (hỏng / treo).
  void kill() {
    closing = true;
    closed = true;
    _idleTimer?.cancel();
    _sessions.remove(queue);
    process.kill(ProcessSignal.sigkill);
  }

  /// Nhật ký stderr của phiên hàng in [queue] (chẩn đoán / kiểm thử); rỗng khi không có phiên.
  static List<String> sessionLog(String queue) =>
      List.of(_sessions[queue]?.log ?? const <String>[]);

  /// Đóng mọi phiên (thoát app / kiểm thử).
  static Future<void> closeAll() async {
    for (final s in List.of(_sessions.values)) {
      await s.close();
    }
  }
}

/// Gửi byte ESC/POS / TSPL tới máy in USB qua CUPS: ưu tiên phiên backend liên tục
/// ([MacUsbSession], không trễ giữa các phiếu), không được thì `lp -o raw`.
class MacCupsPrinterPort implements PrinterPort {
  MacCupsPrinterPort(this.address);

  final String address;

  String get _queue => address.substring(MacCupsPrinters.prefix.length);

  @override
  String get id => address;

  @override
  Future<void> send(Uint8List data, {bool checkStatus = true}) =>
      PortQueue.run(id, () async {
        if (await _viaSession(data)) return;
        await _viaLp(data);
      });

  /// Gửi qua phiên liên tục; `false` = không dùng được (rơi về `lp`).
  Future<bool> _viaSession(Uint8List data) async {
    if (!MacUsbSession.available) return false;
    // Đã có phiên nối sẵn: ghi thẳng, khỏi hỏi lại CUPS (tiết kiệm ~0,2s mỗi phiếu).
    final open = MacUsbSession.peek(_queue);
    if (open != null) {
      try {
        await open.write(data);
        return true;
      } catch (_) {
        open.kill(); // phiên hỏng: mở lại bên dưới
      }
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final uri = await MacCupsPrinters.uriOf(address);
      // Hàng in mạng / máy chưa cắm: để `lp` xử lý và báo lỗi rõ.
      if (uri == null || !uri.startsWith('usb:')) return false;
      final session = await MacUsbSession.of(_queue, uri);
      if (session == null) return false;
      try {
        if (!session.connected &&
            !await session.waitConnected(const Duration(seconds: 4))) {
          session.kill();
          return false;
        }
        await session.write(data);
        return true;
      } catch (_) {
        // Phiên hỏng (máy in rút / bật lại): mở phiên mới, thử lại một lần.
        session.kill();
      }
    }
    return false;
  }

  Future<void> _viaLp(Uint8List data) async {
    if (!await MacCupsPrinters.exists(address)) {
      throw UsbPrinterNotFound(address);
    }
    final p = await Process.start('lp', [
      '-d',
      _queue,
      '-o',
      'raw',
      '-t',
      'EasyPOS',
    ]);
    // Gửi + đóng + chờ `lp` thoát, TẤT CẢ trong một giới hạn thời gian: trước đây chờ
    // `stdin.close()` không giới hạn nên `lp` ngừng đọc là kẹt mãi. Đọc hết stdout /
    // stderr để `lp` không bị nghẽn ống, nuốt lỗi ghi (EPIPE khi `lp` thoát sớm).
    final err = StringBuffer();
    unawaited(p.stdout.drain<void>());
    unawaited(p.stderr.transform(utf8.decoder).forEach(err.write));
    Future<int> run() async {
      try {
        p.stdin.add(data);
        await p.stdin.close();
      } catch (_) {
        // lp đóng ống sớm: lấy mã thoát bên dưới.
      }
      return p.exitCode;
    }

    final code = await run().timeout(
      sendTimeout,
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    if (code != 0) {
      throw ProcessException(
        'lp',
        ['-d', _queue],
        code == -1
            ? 'lp không phản hồi sau ${sendTimeout.inSeconds}s'
            : 'lp lỗi: ${err.toString().trim()}',
        code,
      );
    }
  }

  /// Tối đa chờ `lp` nhận hết dữ liệu và thoát.
  static const Duration sendTimeout = Duration(seconds: 20);

  /// CUPS không trả trạng thái giấy của máy ESC/POS — không hỏi giấy.
  @override
  Future<PaperStatus> queryStatus() async => PaperStatus.unknown;
}
