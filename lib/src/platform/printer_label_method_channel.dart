import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../src.dart';

/// Implementation of the printer communication protocol using [MethodChannel] and [EventChannel].
class MethodChannelPrinterLabel extends PrinterLabelPlatform {
  final MethodChannel _channel = MethodChannel(PrinterChannel.method.name);
  final EventChannel _scanChannel = EventChannel(PrinterChannel.btScan.name);
  final EventChannel _usbChannel = EventChannel(PrinterChannel.usbEvents.name);

  // Cached streams to prevent recreating them on every getter access
  Stream<BluetoothDeviceModel>? _bluetoothScanStream;
  bool? _currentScanFilterPrinterOnly;
  Stream<UsbConnectionEvent>? _usbDeviceStream;

  @override
  Future<bool> bluetoothEnabled() async {
    return await _channel.invokeMethod<bool>(
          PrinterMethod.bluetooth_enabled.name,
        ) ??
        false;
  }

  @override
  Future<bool> requestBluetoothEnable() async {
    if (!Platform.isAndroid) return false;
    return await _channel.invokeMethod<bool>(
          PrinterMethod.request_bluetooth_enable.name,
        ) ??
        false;
  }

  @override
  Future<bool> checkConnect({String? deviceId}) async {
    final targetId = deviceId?.trim();
    if (targetId == null || targetId.isEmpty) return false;
    return await _channel.invokeMethod<bool>(PrinterMethod.checkConnect.name, {
          "device_id": targetId,
        }) ??
        false;
  }

  @override
  Future<PrinterStatus> checkPrinterStatus({
    String? deviceId,
    String? type,
  }) async {
    final targetId = deviceId?.trim();
    final String? statusStr = await _channel
        .invokeMethod<String>(PrinterMethod.check_printer_status.name, {
          if (targetId != null && targetId.isNotEmpty) "device_id": targetId,
          if (type != null && type.isNotEmpty) "type": type,
        });
    return PrinterStatus.fromValue(statusStr);
  }

  @override
  Future<bool> probeBluetooth({required String macAddress}) async {
    final String mac = macAddress.trim();
    if (mac.isEmpty) return false;
    return await _channel.invokeMethod<bool>(
          PrinterMethod.probe_bluetooth.name,
          {'mac_address': mac},
        ) ??
        false;
  }

  @override
  Future<String?> lastPaperStatus({required String deviceId}) =>
      _channel.invokeMethod<String>(PrinterMethod.paper_status.name, {
        'device_id': deviceId,
      });

  @override
  Future<Map<String, bool>> getAllConnections() async {
    final result = await _channel.invokeMethod<Map>(
      PrinterMethod.checkConnect.name,
    );
    if (result == null) return {};
    return result.map((key, value) => MapEntry(key.toString(), value == true));
  }

  @override
  Future<bool> disconnectPrinter({String? deviceId}) async {
    final targetId = deviceId?.trim();
    return await _channel.invokeMethod<bool>(PrinterMethod.disconnect.name, {
          "device_id": (targetId == null || targetId.isEmpty) ? null : targetId,
        }) ??
        false;
  }

  @override
  @Deprecated('Use disconnectPrinter instead')
  Future<bool> disconectPrinter({String? deviceId}) async {
    return await disconnectPrinter(deviceId: deviceId);
  }

  @override
  Future<bool> connectLan({required String ipAddress}) async {
    final targetIp = ipAddress.trim();
    if (targetIp.isEmpty) return false;
    return await _channel.invokeMethod<bool>(PrinterMethod.connect_lan.name, {
          "ip_address": targetIp,
        }) ??
        false;
  }

  @override
  Future<bool> connectUsb({required String deviceId}) async {
    if (!Platform.isAndroid) return false;
    final targetId = deviceId.trim();
    if (targetId.isEmpty) return false;
    return await _channel.invokeMethod<bool>(PrinterMethod.connect_usb.name, {
          "device_id": targetId,
        }) ??
        false;
  }

  @override
  Future<void> setAutoRequestUsbPermission(bool enabled) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>(
      PrinterMethod.set_auto_request_usb_permission.name,
      {"enabled": enabled},
    );
  }

  @override
  Future<void> setHoldUsbPermissionQueue(bool enabled) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>(
      PrinterMethod.set_hold_usb_permission_queue.name,
      {"enabled": enabled},
    );
  }

  @override
  Future<void> releaseUsbPermissionQueue({String? deviceId}) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod<bool>(
      PrinterMethod.release_usb_permission_queue.name,
      {"device_id": deviceId},
    );
  }

  @override
  Future<List<UsbPrinterInfo>> getUsbPrinters() async {
    if (!Platform.isAndroid) return const [];
    final raw = await _channel.invokeListMethod<Map<dynamic, dynamic>>(
      PrinterMethod.get_usb_printers.name,
    );
    return (raw ?? const []).map(UsbPrinterInfo.fromMap).toList();
  }

  @override
  Future<List<UsbPrinterInfo>> getUsbPrintersNeedingPermission() async {
    if (!Platform.isAndroid) return const [];
    final raw = await _channel.invokeListMethod<Map<dynamic, dynamic>>(
      PrinterMethod.get_usb_printers_needing_permission.name,
    );
    return (raw ?? const []).map(UsbPrinterInfo.fromMap).toList();
  }

  @override
  Future<int> requestUsbPermissions({String? deviceId}) async {
    if (!Platform.isAndroid) return 0;
    return await _channel.invokeMethod<int>(
          PrinterMethod.request_usb_permissions.name,
          deviceId != null ? {'device_id': deviceId} : null,
        ) ??
        0;
  }

  @override
  Future<bool> startBluetoothScan() async {
    return await _channel.invokeMethod<bool>(PrinterMethod.scan_bt.name) ??
        false;
  }

  @override
  Future<bool> stopBluetoothScan() async {
    return await _channel.invokeMethod<bool>(PrinterMethod.stop_scan_bt.name) ??
        false;
  }

  @override
  Future<String?> get platformVersion async {
    final String? version = await _channel.invokeMethod<String>(
      PrinterMethod.getPlatformVersion.name,
    );
    return version;
  }

  @override
  Future<void> printLabel({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required LabelModel labelModel,
  }) async {
    final data = {
      ...labelModel.toJson(),
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_label.name, data);
  }

  @override
  Future<void> printImage({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required ImageModel imageModel,
  }) async {
    final data = {
      ...imageModel.toJson(),
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_image.name, data);
  }

  @override
  Future<void> printESC({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required PrintThermalModel printThermalModel,
    int quantity = 1,
  }) async {
    final data = {
      ...printThermalModel.toJson(),
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
      if (quantity > 1) "quantity": quantity,
    };
    try {
      await _channel.invokeMethod<void>(
        PrinterMethod.print_image_esc.name,
        data,
      );
    } catch (e, stack) {
      debugPrint("Error printing ESC: $e\n$stack");
      rethrow;
    }
  }

  @override
  Future<bool> openDrawer({
    String? deviceId,
    PrinterConnectionType? connectionType,
  }) async {
    try {
      final res = await _channel
          .invokeMethod<bool>(PrinterMethod.open_drawer.name, {
            if (deviceId != null) 'device_id': deviceId,
            if (connectionType != null) 'connection_type': connectionType.name,
          });
      return res ?? false;
    } catch (e, stack) {
      debugPrint("Error opening drawer: $e\n$stack");
      return false;
    }
  }

  @override
  Future<bool> connectBluetooth({required String macAddress}) async {
    final targetMac = macAddress.trim();
    if (targetMac.isEmpty) return false;
    return await _channel.invokeMethod<bool>(PrinterMethod.connect_bt.name, {
          "mac_address": targetMac,
        }) ??
        false;
  }

  @override
  Future<bool> autoConnectBuiltIn() async {
    return await _channel.invokeMethod<bool>(
          PrinterMethod.auto_connect_built_in.name,
        ) ??
        false;
  }

  @override
  Future<bool> disconnectBuiltIn() async {
    return await disconnectPrinter(deviceId: 'BUILT_IN');
  }

  @override
  Future<bool> hasBuiltInPrinter() async {
    return await _channel.invokeMethod<bool>(
          PrinterMethod.has_built_in_printer.name,
        ) ??
        false;
  }

  @override
  Future<int> getBuiltInPrinterPaperSize() async {
    return await _channel.invokeMethod<int>(
          PrinterMethod.get_built_in_printer_paper_size.name,
        ) ??
        0;
  }

  @override
  Future<List<BluetoothDeviceModel>> getBluetoothDevices({
    bool filterPrinterOnly = true,
  }) async {
    final result = await _channel.invokeMethod<List>(
      PrinterMethod.get_bluetooth_devices.name,
      {'filter_printer_only': filterPrinterOnly},
    );
    if (result == null) return [];
    return result.map((e) {
      final map = Map<Object?, Object?>.from(e as Map);
      return BluetoothDeviceModel.fromMap({
        'name': map['name']?.toString() ?? 'Unknown',
        'identifier': map['identifier']?.toString(),
        'mac': map['mac']?.toString(),
      });
    }).toList();
  }

  @override
  Stream<BluetoothDeviceModel> bluetoothScanStream({
    bool filterPrinterOnly = true,
  }) {
    // Nếu filterPrinterOnly thay đổi → tạo lại stream mới với arguments mới
    if (_bluetoothScanStream == null ||
        _currentScanFilterPrinterOnly != filterPrinterOnly) {
      _currentScanFilterPrinterOnly = filterPrinterOnly;
      _bluetoothScanStream = _scanChannel
          .receiveBroadcastStream({'filter_printer_only': filterPrinterOnly})
          .map((e) {
            final map = Map<Object?, Object?>.from(e as Map);
            return BluetoothDeviceModel.fromMap({
              'name': map['name']?.toString() ?? 'Unknown',
              'identifier': map['identifier']?.toString(),
              'mac': map['mac']?.toString(),
            });
          });
    }
    return _bluetoothScanStream!;
  }

  @override
  Stream<UsbConnectionEvent> get usbDeviceStream {
    _usbDeviceStream ??= _usbChannel.receiveBroadcastStream().map((e) {
      final map = Map<Object?, Object?>.from(e as Map);
      return UsbConnectionEvent(
        deviceId: (map['device_id'] ?? '').toString(),
        connected: map['connected'] == true,
        name: switch ((map['name'] as String?)?.trim()) {
          final n? when n.isNotEmpty => n,
          _ => null,
        },
      );
    });
    return _usbDeviceStream!;
  }

  @override
  Future<void> printText({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String text,
    int x = 0,
    int y = 0,
    int font = 0,
    int rotation = 0,
    int sizeX = 1,
    int sizeY = 1,
    int width = 40,
    int height = 30,
  }) async {
    final data = {
      "text": text,
      "x": x,
      "y": y,
      "font": font,
      "rotation": rotation,
      "sizeX": sizeX,
      "sizeY": sizeY,
      "width": width,
      "height": height,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_text.name, data);
  }

  @override
  Future<void> printTextESC({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String text,
  }) async {
    final data = {
      "text": text,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_text_esc.name, data);
  }

  @override
  Future<void> printBarcode({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String code,
    int x = 0,
    int y = 0,
    int height = 100,
    String type = "128",
    int width = 40,
    int heightMM = 30,
  }) async {
    final data = {
      "code": code,
      "x": x,
      "y": y,
      "height": height,
      "type": type,
      "width": width,
      "heightMM": heightMM,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_barcode.name, data);
  }

  @override
  Future<void> printQRCode({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String code,
    int x = 0,
    int y = 0,
    int size = 4,
    int width = 40,
    int heightMM = 30,
  }) async {
    final data = {
      "code": code,
      "x": x,
      "y": y,
      "size": size,
      "width": width,
      "heightMM": heightMM,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(PrinterMethod.print_qrcode.name, data);
  }

  @override
  Future<void> printBarcodeESC({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String code,
    String type = "128",
    int width = 2,
    int height = 162,
  }) async {
    final data = {
      "code": code,
      "type": type,
      "width": width,
      "height": height,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(
      PrinterMethod.print_barcode_esc.name,
      data,
    );
  }

  @override
  Future<void> printQRCodeESC({
    String? deviceId,
    PrinterConnectionType? connectionType,
    required String code,
    int size = 8,
  }) async {
    final data = {
      "code": code,
      "size": size,
      if (deviceId != null) "device_id": deviceId,
      if (connectionType != null) "connection_type": connectionType.value,
    };
    await _channel.invokeMethod<void>(
      PrinterMethod.print_qrcode_esc.name,
      data,
    );
  }

  @override
  Future<List<Map<String, String>>> scanNetPrinters() async {
    final result = await _channel.invokeMethod<List>('scan_net_printers');
    if (result == null) return [];
    return result.map((e) {
      final map = Map<Object?, Object?>.from(e as Map);
      return {
        'mac': map['mac']?.toString() ?? '',
        'ip': map['ip']?.toString() ?? '',
        'mask': map['mask']?.toString() ?? '',
        'gateway': map['gateway']?.toString() ?? '',
        'name': map['name']?.toString() ?? '',
        'dhcp': map['dhcp']?.toString() ?? 'false',
        if (map['port'] != null) 'port': map['port'].toString(),
      };
    }).toList();
  }

  @override
  Future<bool> setNetIp({
    required String mac,
    required String ip,
    String mask = "255.255.255.0",
    String gateway = "",
    bool dhcp = false,
    String? currentIp,
  }) async {
    final data = {
      'mac': mac,
      'ip': ip,
      'mask': mask,
      'gateway': gateway,
      'dhcp': dhcp,
      if (currentIp != null) 'current_ip': currentIp,
    };
    return await _channel.invokeMethod<bool>('set_net_ip', data) ?? false;
  }

  @override
  Future<Map<String, dynamic>?> getLanPrinterInfo({
    required String ip,
    int port = 9100,
  }) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'get_lan_printer_info',
        {'ip': ip, 'port': port},
      );
      return result;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> sendRawBytes({
    required String deviceId,
    required List<int> bytes,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>(
        PrinterMethod.send_raw_bytes.name,
        {'device_id': deviceId, 'bytes': Uint8List.fromList(bytes)},
      );
      return result ?? false;
    } catch (e, stack) {
      debugPrint("Error sending raw bytes: $e\n$stack");
      return false;
    }
  }

  @override
  Future<bool> identifyLanPrinter({
    required String ipAddress,
    required List<int> bytes,
    int port = 9100,
  }) async {
    try {
      final result = await _channel.invokeMethod<bool>('identify_lan_printer', {
        'ip_address': ipAddress,
        'port': port,
        'bytes': Uint8List.fromList(bytes),
      });
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  final StreamController<void> _keepAliveStopped =
      StreamController<void>.broadcast();
  bool _callHandlerSet = false;

  /// Nhận lệnh native gọi ngược lên Dart (hiện chỉ có báo dừng chạy nền).
  void _ensureCallHandler() {
    if (_callHandlerSet) return;
    _callHandlerSet = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'keep_alive_stopped_by_user') {
        _keepAliveStopped.add(null);
      }
      return null;
    });
  }

  @override
  Future<bool> startKeepAlive({
    required String title,
    required String text,
    required String channelName,
    String? stopLabel,
    bool requestPermission = false,
  }) async {
    if (!Platform.isAndroid) return false;
    _ensureCallHandler();
    try {
      final result = await _channel.invokeMethod<bool>('start_keep_alive', {
        'title': title,
        'text': text,
        'channel_name': channelName,
        'stop_label': stopLabel,
        'request_permission': requestPermission,
      });
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> stopKeepAlive() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('stop_keep_alive');
    } catch (_) {}
  }

  @override
  Future<bool> setKeepScreenOn(bool on) async {
    if (!Platform.isIOS) return false;
    try {
      return await _channel.invokeMethod<bool>('set_keep_screen_on', {
            'on': on,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'is_ignoring_battery_optimizations',
          ) ??
          true;
    } catch (_) {
      return true;
    }
  }

  @override
  Future<bool> openBatteryOptimizationSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'open_battery_optimization_settings',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isKeepAliveRunning() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('is_keep_alive_running') ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Stream<void> get keepAliveStoppedByUser {
    _ensureCallHandler();
    return _keepAliveStopped.stream;
  }

  @override
  Future<bool> isUsbAttached(String deviceId) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('is_usb_attached', {
            'device_id': deviceId,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Map<String, Object?>?> currentWifi() async {
    try {
      final r = await _channel.invokeMethod<Map<Object?, Object?>>(
        'current_wifi',
      );
      return r?.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<Map<String, Object?>>> nearbyWifiNetworks() async {
    if (!Platform.isAndroid) return const [];
    try {
      final r = await _channel.invokeMethod<List<Object?>>(
        'nearby_wifi_networks',
      );
      return [
        for (final e in r ?? const [])
          if (e is Map) e.map((k, v) => MapEntry(k.toString(), v)),
      ];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<String>> nearbyWifi() async {
    if (!Platform.isAndroid) return const [];
    try {
      final r = await _channel.invokeMethod<List<Object?>>('nearby_wifi');
      return [
        for (final s in r ?? const [])
          if (s is String) s,
      ];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<bool> openWifiSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('open_wifi_settings') ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> joinPrinterWifi({
    required String ssid,
    required String password,
    required Duration timeout,
    bool stay = false,
  }) async {
    try {
      return await _channel
              .invokeMethod<bool>('join_printer_wifi', {
                'ssid': ssid,
                'password': password,
                'timeout_ms': timeout.inMilliseconds,
                'stay': stay,
              })
              .timeout(timeout + const Duration(seconds: 10)) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> leavePrinterWifi() async {
    try {
      await _channel.invokeMethod<bool>('leave_printer_wifi');
    } catch (_) {}
  }

  @override
  Future<String?> recognizeText(String imagePath) async {
    try {
      return await _channel.invokeMethod<String>('recognize_text', {
        'path': imagePath,
      });
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> deviceId() async {
    if (!Platform.isAndroid) return null;
    try {
      final id = await _channel.invokeMethod<String>('device_id');
      return (id?.trim().isEmpty ?? true) ? null : id!.trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> deviceName() async {
    if (!Platform.isAndroid) return null;
    try {
      final name = await _channel.invokeMethod<String>('device_name');
      return (name?.trim().isEmpty ?? true) ? null : name!.trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> canAutoRestart() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('can_auto_restart') ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestAutoRestart() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('request_auto_restart') ?? false;
    } catch (_) {
      return false;
    }
  }
}
