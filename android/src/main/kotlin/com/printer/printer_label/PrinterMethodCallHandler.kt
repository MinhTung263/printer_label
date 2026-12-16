package com.printer.printer_label

import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.NonNull
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import net.posprinter.IDeviceConnection

class PrinterMethodCallHandler(private val plugin: PrinterLabelPlugin) : MethodCallHandler {

    @RequiresApi(Build.VERSION_CODES.HONEYCOMB_MR1)
    override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: Result) {
        try {
            when (call.method) {
                "getPlatformVersion" -> result.success("Android ${Build.VERSION.RELEASE}")
    
                "bluetooth_enabled" -> {
                    result.success(plugin.bluetoothManager.getBluetoothAdapter()?.isEnabled == true)
                }

                "request_bluetooth_enable" -> {
                    val adapter = plugin.bluetoothManager.getBluetoothAdapter()
                    if (adapter == null) {
                        result.success(false)
                    } else if (adapter.isEnabled) {
                        result.success(true)
                    } else {
                        plugin.bluetoothManager.requestBluetoothEnable { success ->
                            result.success(success)
                        }
                    }
                }
    
                "checkConnect" -> {
                    val deviceId = call.argument<String>("device_id")
                    if (deviceId != null) {
                        result.success(plugin.isPrinterAvailable(deviceId))
                    } else {
                        // Trả về toàn bộ danh sách kết nối đang hoạt động dưới dạng map { deviceId: true/false }
                        val map = plugin.statusKeys().associateWith { plugin.isPrinterAvailable(it) }
                        result.success(map)
                    }
                }
    
                "disconnect" -> {
                    val deviceId = call.argument<String>("device_id")
                    if (deviceId.isNullOrEmpty()) {
                        plugin.disconnectAll(result)
                    } else {
                        plugin.disconnectPrinter(deviceId, result)
                    }
                }
    
                "connect_lan" -> {
                    val ipAddress = call.argument<String>("ip_address")
                    if (ipAddress.isNullOrEmpty()) {
                        result.success(false)
                        return
                    }
                    plugin.connectNet(ipAddress, result)
                }
    
                "connect_bt" -> {
                    val macAddress = call.argument<String>("mac_address")
                    if (macAddress.isNullOrEmpty()) {
                        result.success(false)
                        return
                    }
                    plugin.bluetoothManager.connectBt(macAddress, result)
                }

                "connect_usb" -> {
                    val deviceId = call.argument<String>("device_id")
                    if (deviceId.isNullOrEmpty()) {
                        result.success(false)
                        return
                    }
                    plugin.connectUsb(deviceId, result)
                }
    
                "set_auto_request_usb_permission" -> {
                    plugin.autoRequestUsbPermission = call.argument<Boolean>("enabled") ?: true
                    result.success(true)
                }

                "set_hold_usb_permission_queue" -> {
                    plugin.holdUsbPermissionQueue = call.argument<Boolean>("enabled") ?: false
                    if (!plugin.holdUsbPermissionQueue) plugin.releaseUsbPermissionQueue()
                    result.success(true)
                }

                "release_usb_permission_queue" -> {
                    plugin.releaseUsbPermissionQueue(call.argument<String>("device_id"))
                    result.success(true)
                }

                "get_usb_printers_needing_permission" -> {
                    result.success(plugin.getUsbPrintersNeedingPermission())
                }

                "get_usb_printers" -> {
                    // Đọc IEEE 1284 qua USB có thể mất tới ~1s mỗi máy: chạy nền.
                    kotlin.concurrent.thread {
                        val list = runCatching { plugin.getUsbPrinters() }.getOrDefault(emptyList())
                        android.os.Handler(android.os.Looper.getMainLooper()).post { result.success(list) }
                    }
                }

                "request_usb_permissions" -> {
                    val deviceId = call.argument<String>("device_id")
                    plugin.requestUsbPermissions(result, deviceId)
                }

                "auto_connect_built_in" -> {
                    plugin.isBuiltInPrinterDisabled = false
                    plugin.bluetoothManager.autoConnectBuiltIn(result)
                }
 

                "has_built_in_printer" -> {
                    result.success(hasBuiltInPrinter(plugin.mContext))
                }
    
                "get_built_in_printer_paper_size" -> {
                    result.success(getBuiltInPrinterPaperSize(plugin.mContext))
                }
    
                "get_bluetooth_devices" -> {
                    val filterPrinterOnly = call.argument<Boolean>("filter_printer_only") ?: true
                    plugin.bluetoothManager.getBluetoothDevices(result, filterPrinterOnly)
                }
    
                "print_label" -> {
                    if (UrovoPrinterManager.isUrovoDevice() && !plugin.isBuiltInPrinterDisabled) {
                        plugin.printLabelUrovo(call, result)
                    } else {
                        runPrintJob(call, result) { conn, targetResult ->
                            plugin.printLabel(call, conn, targetResult)
                        }
                    }
                }
    
                "print_text" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printText(call, conn, targetResult)
                    }
                }
    
                "print_barcode" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printBarcode(call, conn, targetResult)
                    }
                }
    
                "print_qrcode" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printQRCode(call, conn, targetResult)
                    }
                }
    
                "print_text_esc" -> {
                    // Máy Urovo tích hợp chỉ in khi được chọn tường minh (device_id == "BUILT_IN").
                    if (isBuiltInTarget(call) && UrovoPrinterManager.isUrovoDevice() && !plugin.isBuiltInPrinterDisabled) {
                        plugin.printTextESCUrovo(call, result)
                    } else {
                        runPrintJob(call, result) { conn, targetResult ->
                            plugin.printThermal.printTextESC(call, conn, targetResult)
                        }
                    }
                }
                "print_barcode_esc" -> {
                    if (isBuiltInTarget(call) && UrovoPrinterManager.isUrovoDevice() && !plugin.isBuiltInPrinterDisabled) {
                        plugin.printBarcodeESCUrovo(call, result)
                    } else {
                        runPrintJob(call, result) { conn, targetResult ->
                            plugin.printThermal.printBarcodeESC(call, conn, targetResult)
                        }
                    }
                }
                "print_qrcode_esc" -> {
                    if (isBuiltInTarget(call) && UrovoPrinterManager.isUrovoDevice() && !plugin.isBuiltInPrinterDisabled) {
                        plugin.printQrCodeESCUrovo(call, result)
                    } else {
                        runPrintJob(call, result) { conn, targetResult ->
                            plugin.printThermal.printQRCodeESC(call, conn, targetResult)
                        }
                    }
                }

                "print_image_esc" -> {
                    if (isBuiltInTarget(call) && UrovoPrinterManager.isUrovoDevice() && !plugin.isBuiltInPrinterDisabled) {
                        plugin.printImageESCUrovo(call, result)
                    } else {
                        runPrintJob(call, result) { conn, targetResult ->
                            val isTargetBuiltIn = plugin.bluetoothManager.isConnectionToBuiltInPrinter(conn)
                            plugin.printThermal.printImageESC(call, conn, targetResult, isTargetBuiltIn)
                        }
                    }
                }

                "open_drawer" -> {
                    // App chỉ định MÁY IN cụ thể -> két nằm ở máy in đó, KHÔNG phải cổng
                    // RJ11 của máy POS. Bỏ qua đường máy POS.
                    //
                    // `CashBoxManager.openCashBox()` trả true ngay sau khi gọi được API của
                    // hãng, KHÔNG kiểm tra có két cắm vào cổng hay không. Trên máy POS mà két
                    // cắm ở MÁY IN, nhánh này kích một cổng trống rồi trả true -> `return`
                    // luôn -> lệnh ESC p KHÔNG BAO GIỜ tới máy in, mà app vẫn nhận success.
                    val drawerDeviceId = call.argument<String>("device_id")
                    if (drawerDeviceId.isNullOrEmpty() || drawerDeviceId == "BUILT_IN") {
                        try {
                            if (CashBoxManager.isSupportedDevice()) {
                                val success = CashBoxManager.openCashBox(plugin.mContext)
                                if (success) {
                                    result.success(true)
                                    return
                                }
                            }
                        } catch (t: Throwable) {
                            // Đảm bảo không bao giờ văng app nếu gặp lỗi thiết bị không hỗ trợ
                        }
                    }
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printThermal.openDrawer(call, conn, targetResult)
                    }
                }

                "send_raw_bytes" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printThermal.sendRawBytes(call, conn, targetResult)
                    }
                }

                "identify_lan_printer" -> {
                    val ip = call.argument<String>("ip_address")
                    val port = call.argument<Int>("port") ?: 9100
                    val rawBytes = call.argument<Any>("bytes")
                    val bytes: ByteArray? = when (rawBytes) {
                        is ByteArray -> rawBytes
                        is List<*> -> (rawBytes as List<Int>).map { it.toByte() }.toByteArray()
                        else -> null
                    }
                    if (ip.isNullOrEmpty() || bytes == null) {
                        result.success(false)
                        return
                    }
                    Thread {
                        try {
                            val socket = java.net.Socket()
                            // 5s (không phải 2s): Wi-Fi đông hay trễ vọt >1–2s, SYN đầu mất
                            // thì Android phải chờ ~1s mới gửi lại.
                            socket.connect(java.net.InetSocketAddress(ip, port), 5000)
                            socket.outputStream.write(bytes)
                            socket.outputStream.flush()
                            Thread.sleep(300)
                            socket.close()
                            android.os.Handler(android.os.Looper.getMainLooper()).post {
                                result.success(true)
                            }
                        } catch (e: Exception) {
                            android.os.Handler(android.os.Looper.getMainLooper()).post {
                                result.success(false)
                            }
                        }
                    }.start()
                }

                "paper_status" -> {
                    val id = call.argument<String>("device_id")
                    result.success(if (id.isNullOrEmpty()) null else PrinterThermal.PaperStatusStore.get(id))
                }

                "probe_bluetooth" -> {
                    val mac = call.argument<String>("mac_address")
                    if (mac.isNullOrEmpty()) {
                        result.success(false)
                        return
                    }
                    plugin.probeBluetooth(mac, result)
                }

                "check_printer_status" -> {
                    // Hỏi trạng thái thật thì BẮT BUỘC phải có socket. Máy in LAN dùng chung
                    // đã nhả socket sau lần in trước nên phải mở lại, nếu không sẽ báo
                    // "offline" cho một máy in vẫn hoạt động bình thường.
                    // Chạy trên luồng nền: mở lại socket LAN có thể mất vài giây (mạng yếu),
                    // chặn main thread ở đây là treo UI / ANR.
                    kotlin.concurrent.thread {
                        var conn = plugin.getConn(call)
                        if (conn == null || !conn.isConnect) {
                            val deviceId = call.argument<String>("device_id")
                            val ip = deviceId?.let { plugin.rawId(it) }
                            // Chỉ mở lại khi đang bật chế độ nhả socket; nếu không, device sẵn có
                            // vẫn dùng được và tạo device mới sẽ làm gián đoạn kết nối đang tốt.
                            if (plugin.releaseLanSocketAfterPrint && ip != null &&
                                plugin.registeredLanPrinters.contains(ip)) {
                                conn = plugin.ensureLanConnectedSync(ip)
                            }
                        }
                        val target = conn
                        Handler(Looper.getMainLooper()).post {
                            if (target == null || !target.isConnect) {
                                result.success("offline")
                                return@post
                            }
                            val type = call.argument<String>("type") ?: "TSPL"
                            if (type == "ESC") {
                                plugin.checkStatusESC(target, result)
                            } else {
                                plugin.checkStatusTSPL(target, result)
                            }
                        }
                    }
                }
    
                "print_barcode_esc" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printThermal.printBarcodeESC(call, conn, targetResult)
                    }
                }
    
                "print_qrcode_esc" -> {
                    runPrintJob(call, result) { conn, targetResult ->
                        plugin.printThermal.printQRCodeESC(call, conn, targetResult)
                    }
                }
    
                "print_all" -> {
                    val connectionTypeStr = call.argument<String>("connection_type")
                    val filterType = connectionTypeStr?.let { str ->
                        ConnectionType.values().find { it.displayName() == str }
                    }
                    val targetConns = plugin.getFilteredConnections(filterType)
                    if (targetConns.isEmpty()) {
                        result.error("NO_ACTIVE", "No active connections", null); return
                    }
                    when (call.argument<String>("type")) {
                        "TSPL" -> targetConns.forEach { conn -> plugin.printLabel(call, conn, NoOpResult) }
                        "ESC" -> targetConns.forEach { conn ->
                            plugin.printThermal.printImageESC(
                                call,
                                conn,
                                NoOpResult,
                                plugin.bluetoothManager.isConnectionToBuiltInPrinter(conn)
                            )
                        }
    
                        else -> {
                            result.error("UNKNOWN_TYPE", "Unknown print type", null); return
                        }
                    }
                    result.success(true)
                }

                "get_lan_printer_info" -> {
                    val ip = call.argument<String>("ip") ?: ""
                    val port = call.argument<Int>("port") ?: 9100
                    if (ip.isEmpty()) {
                        result.success(null)
                    } else {
                        kotlin.concurrent.thread {
                            val info = LanPrinterProbe.probe(ip, port)
                            Handler(Looper.getMainLooper()).post {
                                result.success(info)
                            }
                        }
                    }
                }

                // Chạy nền giữ app in được khi tắt màn hình (xem PrintKeepAliveService).
                "start_keep_alive" -> {
                    val ctx = plugin.mContext
                    if (ctx == null) {
                        result.success(false)
                    } else {
                        val start = {
                            try {
                                PrintKeepAliveService.start(
                                    ctx,
                                    title = call.argument<String>("title") ?: "",
                                    text = call.argument<String>("text") ?: "",
                                    channelName = call.argument<String>("channel_name") ?: "",
                                    stopLabel = call.argument<String>("stop_label"),
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                // Android 12+: không cho bật foreground service khi app ở nền.
                                result.success(false)
                            }
                        }
                        // Android 13+: thông báo chạy nền chỉ hiện khi có quyền thông báo.
                        // Từ chối vẫn bật dịch vụ (vẫn chạy nền, chỉ không thấy thông báo).
                        if (call.argument<Boolean>("request_permission") == true) {
                            plugin.requestNotificationPermission { start() }
                        } else {
                            start()
                        }
                    }
                }

                "recognize_text" -> {
                    val ctx = plugin.mContext
                    val path = call.argument<String>("path")
                    if (ctx == null || path.isNullOrEmpty()) {
                        result.success(null)
                    } else {
                        TextRecognitionHelper.recognize(ctx, path) { result.success(it) }
                    }
                }

                "device_id" -> {
                    val ctx = plugin.mContext
                    result.success(ctx?.let { DeviceNameHelper.deviceId(it) })
                }

                "device_name" -> {
                    val ctx = plugin.mContext
                    result.success(ctx?.let { DeviceNameHelper.read(it) })
                }

                "can_auto_restart" -> {
                    val ctx = plugin.mContext
                    result.success(ctx != null && AgentAutoStart.canLaunchFromBackground(ctx))
                }

                "request_auto_restart" -> {
                    val ctx: android.content.Context? = plugin.activity ?: plugin.mContext
                    result.success(ctx?.let { AgentAutoStart.requestPermission(it) } ?: false)
                }

                "stop_keep_alive" -> {
                    plugin.mContext?.let { PrintKeepAliveService.stop(it) }
                    result.success(true)
                }

                "is_keep_alive_running" -> result.success(PrintKeepAliveService.isRunning)

                // Tối ưu pin: ứng dụng bị tối ưu thì Android (nhất là máy Xiaomi / Oppo...) dừng dịch vụ
                // nền sau một lúc tắt màn hình — trạm in ngừng nhận lệnh.
                "is_ignoring_battery_optimizations" -> {
                    val ctx = plugin.mContext
                    val ok = if (ctx == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                        true
                    } else {
                        val pm = ctx.getSystemService(android.content.Context.POWER_SERVICE)
                            as? android.os.PowerManager
                        pm?.isIgnoringBatteryOptimizations(ctx.packageName) ?: true
                    }
                    result.success(ok)
                }

                // Mở danh sách "Tối ưu hoá pin" (không cần quyền đặc biệt — người dùng chọn app).
                "open_battery_optimization_settings" -> {
                    val ctx: android.content.Context? = plugin.activity ?: plugin.mContext
                    val opened = runCatching {
                        val intent = android.content.Intent(
                            android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS
                        ).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
                        ctx?.startActivity(intent)
                        ctx != null
                    }.getOrDefault(false)
                    result.success(opened)
                }

                // Wi-Fi hiện tại / xung quanh để gợi ý chuyển đúng Wi-Fi của máy in.
                "current_wifi" -> {
                    val ctx = plugin.mContext
                    result.success(ctx?.let { WifiHelper.current(it) })
                }

                "nearby_wifi" -> {
                    val ctx = plugin.mContext
                    if (ctx == null) {
                        result.success(emptyList<String>())
                    } else {
                        kotlin.concurrent.thread {
                            val list = WifiHelper.nearby(ctx)
                            Handler(Looper.getMainLooper()).post { result.success(list) }
                        }
                    }
                }

                "nearby_wifi_networks" -> {
                    val ctx = plugin.mContext
                    if (ctx == null) {
                        result.success(emptyList<Map<String, Any?>>())
                    } else {
                        kotlin.concurrent.thread {
                            val list = WifiHelper.nearbyNetworks(ctx)
                            Handler(Looper.getMainLooper()).post { result.success(list) }
                        }
                    }
                }

                "join_printer_wifi" -> {
                    val ctx = plugin.mContext
                    val ssid = call.argument<String>("ssid").orEmpty()
                    if (ctx == null || ssid.isEmpty()) {
                        result.success(false)
                    } else {
                        PrinterWifiJoiner.join(
                            ctx,
                            ssid,
                            call.argument<String>("password").orEmpty(),
                            call.argument<Int>("timeout_ms") ?: 15000,
                            call.argument<Boolean>("stay") ?: false,
                        ) { ok, _ -> result.success(ok) }
                    }
                }

                "leave_printer_wifi" -> {
                    val ctx = plugin.mContext
                    kotlin.concurrent.thread {
                        // Chờ mọi lệnh in LAN gửi xong rồi mới trả Wi-Fi — rút mạng
                        // giữa chừng thì máy in nhận thiếu dữ liệu, không in ra.
                        plugin.connections.values
                            .filterIsInstance<LanSocketConnection>()
                            .forEach { runCatching { it.awaitIdle(10_000) } }
                        Thread.sleep(800) // máy in đọc nốt bộ đệm socket
                        Handler(Looper.getMainLooper()).post {
                            ctx?.let { PrinterWifiJoiner.leave(it) }
                            result.success(true)
                        }
                    }
                }

                "open_wifi_settings" -> {
                    val ctx: android.content.Context? = plugin.activity ?: plugin.mContext
                    result.success(ctx?.let { WifiHelper.openSettings(it) } ?: false)
                }

                "is_usb_attached" -> {
                    val deviceId = call.argument<String>("device_id")
                    result.success(!deviceId.isNullOrEmpty() && plugin.isUsbAttached(deviceId))
                }

                "scan_net_printers" -> {
                    // Một số máy Android lọc gói broadcast / multicast tới (tiết kiệm điện Wi-Fi)
                    // trừ khi app giữ MulticastLock: không có thì máy in trả lời tin
                    // `XP0001FIND` mà app không nhận được (không thấy máy in, nhất là máy
                    // khác dải IP). Giữ khoá trong lúc quét, nhả ngay sau đó.
                    val multicastLock = runCatching {
                        val ctx: android.content.Context? = plugin.activity ?: plugin.mContext
                        (ctx?.applicationContext?.getSystemService(android.content.Context.WIFI_SERVICE)
                            as? android.net.wifi.WifiManager)
                            ?.createMulticastLock("printer_label_scan")
                            ?.apply {
                                setReferenceCounted(false)
                                acquire()
                            }
                    }.getOrNull()
                    // Callback của SDK chạy trên thread khác. `UdpDevice` của SDK không có trường
                    // `port`, nên chạy song song một socket UDP `XP0001FIND` để đọc byte [31..32]
                    // (cổng in little-endian) ngay trong cùng cửa sổ MulticastLock.
                    val byMac = java.util.concurrent.ConcurrentHashMap<String, MutableMap<String, Any>>()
                    val portByMac = java.util.concurrent.ConcurrentHashMap<String, Int>()
                    val lastAddAt = java.util.concurrent.atomic.AtomicLong(0L)
                    net.posprinter.POSPrinter.searchNetDevice { udpDevice ->
                        if (udpDevice != null) {
                            val mac = udpDevice.macStr?.uppercase() ?: ""
                            val map = mutableMapOf<String, Any>(
                                "mac" to (udpDevice.macStr ?: ""),
                                "ip" to (udpDevice.ipStr ?: ""),
                                "mask" to (udpDevice.maskStr ?: ""),
                                "gateway" to (udpDevice.gatewayStr ?: ""),
                                "dhcp" to udpDevice.isDhcp
                            )
                            portByMac[mac]?.let { map["port"] = it }
                            if (mac.isNotEmpty()) {
                                byMac.putIfAbsent(mac, map)
                            }
                            lastAddAt.set(android.os.SystemClock.elapsedRealtime())
                        }
                    }
                    // Đọc raw `XP0001FOUND` song song để lấy đúng cổng in TCP (byte 31..32 LE).
                    kotlin.concurrent.thread(name = "xp-udp-port-scan") {
                        NetworkConfigHelper.scanXpUdpPorts(byMac, portByMac, lastAddAt)
                    }
                    // Trước đây chờ cứng 1,5s. Giờ trả sớm: đã có máy trả lời và 0,6s không
                    // có thêm máy nào (máy in thường trả lời trong vài trăm ms) — kết quả
                    // hiện nhanh hơn rõ khi có máy; không có máy nào thì vẫn chờ đủ 1,5s.
                    val startedAt = android.os.SystemClock.elapsedRealtime()
                    val handler = Handler(Looper.getMainLooper())
                    val tick = object : Runnable {
                        override fun run() {
                            val now = android.os.SystemClock.elapsedRealtime()
                            val last = lastAddAt.get()
                            val quiet = last != 0L && now - startedAt >= 700 && now - last >= 600
                            if (quiet || now - startedAt >= 1500) {
                                runCatching { multicastLock?.takeIf { it.isHeld }?.release() }
                                val out = byMac.values.map { it.toMap() }
                                result.success(out)
                            } else {
                                handler.postDelayed(this, 100)
                            }
                        }
                    }
                    handler.postDelayed(tick, 100)
                }

                "set_net_ip" -> {
                    val mac = call.argument<String>("mac") ?: ""
                    val ip = call.argument<String>("ip") ?: ""
                    val mask = call.argument<String>("mask") ?: "255.255.255.0"
                    val gateway = call.argument<String>("gateway") ?: ""
                    val dhcp = call.argument<Boolean>("dhcp") ?: false

                    // Chạy trên background thread — gửi UDP có thể block.
                    // Chỉ gửi UDP XP0001SAVE theo MAC tới cổng 9000 (không vào cổng in 9100
                    // nên không in rác). Trả `true` = đã gửi được gói, KHÔNG phải máy in đã
                    // đổi IP — Dart (`changeLanPrinterIp`) tự xác minh sau khi gửi.
                    // Không có MAC thì không có cách gửi an toàn trên Android -> `false`.
                    kotlin.concurrent.thread {
                        var sent = false
                        if (mac.isNotEmpty() && ip.isNotEmpty()) {
                            try {
                                net.posprinter.POSPrinter.udpNetConfig(
                                    NetworkConfigHelper.parseMac(mac),
                                    NetworkConfigHelper.parseIp(ip),
                                    NetworkConfigHelper.parseIp(mask),
                                    if (gateway.isNotEmpty()) NetworkConfigHelper.parseIp(gateway)
                                    else ByteArray(4),
                                    dhcp
                                )
                                sent = true
                            } catch (_: Exception) {
                            }
                        }
                        Handler(Looper.getMainLooper()).post {
                            result.success(sent)
                        }
                    }
                }
    
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("METHOD_CALL_ERROR", e.message, null)
        }
    }

    /** Lệnh in có chủ đích nhắm tới máy in tích hợp không (device_id == "BUILT_IN"). */
    private fun isBuiltInTarget(call: MethodCall): Boolean =
        call.argument<String>("device_id") == "BUILT_IN"

    private fun runPrintJob(call: MethodCall, result: Result, job: (IDeviceConnection, Result) -> Unit) {
        kotlin.concurrent.thread {
            val conns = plugin.resolveConnectionsForPrint(call)
            if (conns.isEmpty()) {
                // Máy in LAN: báo đúng nguyên nhân (mạng yếu / máy in bận / khác mạng) thay
                // vì một câu chung chung. Mã lỗi giữ nguyên NO_CONNECTION để Dart cũ không vỡ;
                // lý do chi tiết nằm trong message và details["reason"].
                val ip = call.argument<String>("device_id")?.let { plugin.rawId(it) }
                val reason = ip?.let { plugin.lanLastFailure[it] }
                val message = if (ip != null && reason != null) plugin.lanFailureMessage(ip)
                    else "No connected printer found"
                Handler(Looper.getMainLooper()).post {
                    result.error("NO_CONNECTION", message, reason?.let { mapOf("reason" to it.name, "ip" to ip) })
                }
                return@thread
            }

            val validConns = conns
            val total = validConns.size
            val successCount = java.util.concurrent.atomic.AtomicInteger(0)
            val finishCount = java.util.concurrent.atomic.AtomicInteger(0)
            val isResultDelivered = java.util.concurrent.atomic.AtomicBoolean(false)
            val lastError = java.util.concurrent.atomic.AtomicReference<Pair<String, String?>>(Pair("PRINT_ERROR", "Printing failed"))

            // Đăng ký TẤT CẢ job trước khi chạy bất kỳ job nào. Nếu đăng ký bên trong
            // thread thì job đầu có thể in xong và nhả socket TRƯỚC khi job sau kịp tăng
            // bộ đếm -> socket bị đóng giữa chừng, job sau phải mở lại và đụng đúng socket
            // vừa bị chiếm ("Máy in đang bận, thử lại sau ...").
            validConns.forEach { conn -> plugin.retainLanSocket(conn) }

            // Một lượt in dài được Dart chia thành nhiều lô, mỗi lô là một lời gọi native
            // RIÊNG và NỐI TIẾP nhau. Bộ đếm job vì thế thật sự về 0 ở khoảng trống giữa
            // các lô, nên refcount (vốn chỉ chặn được các job CHỒNG nhau) không giữ nổi
            // socket: render lô sau lâu hơn LAN_IDLE_CLOSE_DELAY_MS -> socket đóng thật ->
            // lô kế mở lại và đụng socket chưa giải phóng hẳn ("đang bận, thử lại sau...")
            // -> lệnh TSPL bị cắt dở, tem in ra lệch hoặc hỏng.
            // Vì vậy chỉ nhả khi Dart báo đây là lô CUỐI. Thiếu cờ (lời gọi lẻ, hoặc client
            // cũ) coi như lô cuối để giữ nguyên hành vi trước đây.
            val isLastBatch = call.argument<Boolean>("is_last_batch") ?: true

            validConns.forEach { conn ->
                kotlin.concurrent.thread {
                    // Nhả socket LAN khi job này kết thúc (thành công hay lỗi) để điện thoại
                    // khác kết nối được. Phải nhả trong callback chứ KHÔNG phải sau khi
                    // job() trả về: job() tự chạy luồng nền riêng nên trả về trước khi in
                    // xong — đóng lúc đó sẽ cắt socket giữa lúc đang truyền.
                    // Chỉ nhả đúng 1 lần dù callback có bị gọi nhiều lần.
                    val released = java.util.concurrent.atomic.AtomicBoolean(false)
                    fun releaseOnce() {
                        // Lô giữa vẫn phải TRẢ bộ đếm (nếu không sẽ rò, socket không bao giờ
                        // đóng nữa), chỉ là không được đóng socket.
                        if (released.compareAndSet(false, true)) {
                            plugin.releaseLanSocket(conn, closeWhenIdle = isLastBatch)
                        }
                    }

                    val jobResult = object : Result {
                        override fun success(res: Any?) {
                            successCount.incrementAndGet()
                            finishCount.incrementAndGet()
                            releaseOnce()

                            // Nếu có ít nhất 1 thiết bị in thành công, phản hồi thành công ngay lập tức cho Flutter
                            if (isResultDelivered.compareAndSet(false, true)) {
                                Handler(Looper.getMainLooper()).post {
                                    result.success(true)
                                }
                            }
                        }

                        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                            lastError.set(Pair(errorCode, errorMessage))
                            val currentFinished = finishCount.incrementAndGet()
                            releaseOnce()

                            // Chỉ trả về lỗi nếu TẤT CẢ các thiết bị đều thất bại
                            if (currentFinished == total && successCount.get() == 0) {
                                if (isResultDelivered.compareAndSet(false, true)) {
                                    Handler(Looper.getMainLooper()).post {
                                        val err = lastError.get()
                                        result.error(err.first, err.second ?: "Printing failed", null)
                                    }
                                }
                            }
                        }

                        override fun notImplemented() {
                            val currentFinished = finishCount.incrementAndGet()
                            releaseOnce()
                            if (currentFinished == total && successCount.get() == 0) {
                                if (isResultDelivered.compareAndSet(false, true)) {
                                    Handler(Looper.getMainLooper()).post {
                                        val err = lastError.get()
                                        result.error(err.first, err.second ?: "Printing failed", null)
                                    }
                                }
                            }
                        }
                    }
                    try {
                        job(conn, jobResult)
                    } catch (e: Exception) {
                        jobResult.error("PRINT_ERROR", e.message, null)
                    }
                }
            }
        }
    }

    companion object {
        private val NoOpResult = object : Result {
            override fun success(result: Any?) {}
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
            override fun notImplemented() {}
        }
    }
}
