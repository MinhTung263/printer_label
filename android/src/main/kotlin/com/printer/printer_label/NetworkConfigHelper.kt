package com.printer.printer_label

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.SystemClock
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.SocketTimeoutException

object NetworkConfigHelper {
    private const val XP_UDP_PORT = 9000
    private const val DEFAULT_PRINT_PORT = 9100
    private const val XP_SAVE_LENGTH = 34

    fun parseMac(macStr: String): ByteArray {
        val clean = macStr.replace(":", "").replace("-", "").replace(" ", "").trim()
        val bytes = ByteArray(6)
        if (clean.length == 12 && clean.all { it.digitToIntOrNull(16) != null }) {
            for (i in 0 until 6) {
                bytes[i] = clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
            return bytes
        }
        val parts = macStr.split(":", "-", " ").filter { it.isNotEmpty() }
        if (parts.size == 6) {
            for (i in 0 until 6) {
                bytes[i] = (parts[i].trim().toIntOrNull(16) ?: 0).toByte()
            }
        }
        return bytes
    }

    fun parseIp(ipStr: String): ByteArray {
        val parts = ipStr.trim().split(".")
        val bytes = ByteArray(4)
        if (parts.size == 4) {
            for (i in 0 until 4) {
                bytes[i] = (parts[i].trim().toIntOrNull() ?: 0).coerceIn(0, 255).toByte()
            }
        }
        return bytes
    }

    private fun isValidMac(macStr: String): Boolean {
        val clean = macStr.replace(":", "").replace("-", "").replace(" ", "").trim()
        if (clean.length != 12 || !clean.all { it.digitToIntOrNull(16) != null }) return false
        return clean != "000000000000" && !clean.equals("FFFFFFFFFFFF", ignoreCase = true)
    }

    private fun isValidIp(ipStr: String): Boolean {
        val parts = ipStr.trim().split(".")
        if (parts.size != 4) return false
        return parts.all {
            val n = it.trim().toIntOrNull()
            n != null && n in 0..255
        }
    }

    /// Xây dựng gói UDP cấu hình mạng `XP0001SAVE` (đủ 34 byte, khớp iOS `POSNetConfigHelper`
    /// và Desktop `XprinterUdp`).
    ///
    /// - `[0..9]`   : "XP0001SAVE"
    /// - `[10..15]` : MAC (6 byte)
    /// - `[16..17]` : độ dài 34 little-endian (`0x22, 0x00`)
    /// - `[18..21]` : IP mới
    /// - `[22..25]` : Subnet mask
    /// - `[26..29]` : Gateway
    /// - `[30..31]` : Cổng TCP little-endian (9100 = `0x8C, 0x23` — sửa lỗi `0x8C, 23` của SDK AAR)
    /// - `[32]`     : DHCP (`1` = bật, `0` = tắt)
    /// - `[33]`     : Padding `0x00`
    fun buildXpSavePacket(
        mac: String,
        ip: String,
        mask: String = "255.255.255.0",
        gateway: String = "",
        dhcp: Boolean = false,
        port: Int = DEFAULT_PRINT_PORT,
    ): ByteArray? {
        if (!isValidMac(mac) || !isValidIp(ip)) return null
        val effectiveMask = if (mask.isNotBlank() && isValidIp(mask)) mask else "255.255.255.0"
        val effectiveGw = if (gateway.isNotBlank() && isValidIp(gateway)) parseIp(gateway) else ByteArray(4)
        val effectivePort = if (port in 1..65535) port else DEFAULT_PRINT_PORT

        val packet = ByteArray(XP_SAVE_LENGTH)
        val header = "XP0001SAVE".toByteArray(Charsets.US_ASCII)
        System.arraycopy(header, 0, packet, 0, 10)
        System.arraycopy(parseMac(mac), 0, packet, 10, 6)
        packet[16] = 0x22.toByte()
        packet[17] = 0x00.toByte()
        System.arraycopy(parseIp(ip), 0, packet, 18, 4)
        System.arraycopy(parseIp(effectiveMask), 0, packet, 22, 4)
        System.arraycopy(effectiveGw, 0, packet, 26, 4)
        packet[30] = (effectivePort and 0xFF).toByte()
        packet[31] = ((effectivePort shr 8) and 0xFF).toByte()
        packet[32] = if (dhcp) 0x01.toByte() else 0x00.toByte()
        packet[33] = 0x00.toByte()
        return packet
    }

    /// Đọc gói trả lời `XP0001FOUND` (>= 31 byte, tương thích cả firmware Xprinter đời cũ
    /// 31–32 byte không kèm port/DHCP lẫn máy 34 byte như PDIT / Xprinter mới).
    fun parseXpFoundPacket(buf: ByteArray, length: Int): MutableMap<String, Any>? {
        if (length < 31 || length > buf.size) return null
        if (String(buf, 0, 11, Charsets.US_ASCII) != "XP0001FOUND") return null
        val mac = (11..16).joinToString(":") { "%02X".format(buf[it].toInt() and 0xFF) }
        val ip = (19..22).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
        if (ip == "0.0.0.0") return null
        val mask = (23..26).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
        val gw = (27..30).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
        val rawPort = if (length >= 33) {
            (buf[31].toInt() and 0xFF) or ((buf[32].toInt() and 0xFF) shl 8)
        } else {
            DEFAULT_PRINT_PORT
        }
        val portVal = if (rawPort in 1..65535) rawPort else DEFAULT_PRINT_PORT
        val dhcp = length >= 34 && (buf[33].toInt() and 0xFF) == 1
        return mutableMapOf(
            "mac" to mac,
            "ip" to ip,
            "mask" to mask,
            "gateway" to gw,
            "port" to portVal,
            "dhcp" to dhcp,
        )
    }

    /// Gửi gói `XP0001SAVE` (34 byte chuẩn) qua UDP broadcast tới cổng 9000 từ socket tạm
    /// (không chiếm cổng 9000 nên không bị `BindException` như `PosUdpNet.udpNetConfig`).
    /// Gửi 3 nhịp tới `255.255.255.255`, broadcast từng giao diện mạng và `currentIp` (nếu có).
    /// Gắn socket vào Wi-Fi/Ethernet nếu có [context] để không đi nhầm sang 4G khi Wi-Fi không có Internet.
    fun sendXpUdpSave(
        mac: String,
        ip: String,
        mask: String = "255.255.255.0",
        gateway: String = "",
        dhcp: Boolean = false,
        currentIp: String? = null,
        port: Int = DEFAULT_PRINT_PORT,
        context: Context? = null,
    ): Boolean {
        val packet = buildXpSavePacket(
            mac = mac,
            ip = ip,
            mask = mask,
            gateway = gateway,
            dhcp = dhcp,
            port = port,
        ) ?: return false

        val targets = broadcastTargets().toMutableSet()
        if (!currentIp.isNullOrBlank() && isValidIp(currentIp)) {
            targets.add(currentIp.trim())
        }

        var anySent = false
        runCatching {
            DatagramSocket().use { sock ->
                bindDatagramToLocalNetwork(context, sock)
                sock.broadcast = true
                repeat(3) { attempt ->
                    for (host in targets) {
                        runCatching {
                            val addr = InetAddress.getByName(host)
                            sock.send(DatagramPacket(packet, packet.size, addr, XP_UDP_PORT))
                            anySent = true
                        }
                    }
                    if (attempt < 2) {
                        runCatching { Thread.sleep(30L) }
                    }
                }
            }
        }
        return anySent
    }

    /// Quét máy in `XP0001FIND` qua UDP 9000, đọc đủ MAC, IP, mask, gateway, cổng in TCP
    /// (`[31..32]` LE) và DHCP (`[33]`). Tự bind cổng 9000 (fallback cổng tạm nếu bận) rồi
    /// đóng ngay khi xong — không giữ socket treo 30s như `PosUdpNet.searchNetDevice`.
    fun scanXpUdp(
        durationMs: Long = 1500L,
        minWaitMs: Long = 700L,
        quietMs: Long = 600L,
        context: Context? = null,
    ): List<Map<String, Any>> {
        val byMac = LinkedHashMap<String, Map<String, Any>>()
        val sock = openScanSocket() ?: return emptyList()
        sock.use { s ->
            bindDatagramToLocalNetwork(context, s)
            s.broadcast = true
            s.soTimeout = 200
            val startedAt = SystemClock.elapsedRealtime()
            val deadline = startedAt + durationMs
            var lastAddAt = 0L
            var resent = false

            sendXpFindBroadcast(s)
            val buf = ByteArray(512)
            while (true) {
                val now = SystemClock.elapsedRealtime()
                if (now >= deadline) break
                if (lastAddAt != 0L && now - startedAt >= minWaitMs && now - lastAddAt >= quietMs) {
                    break
                }
                if (!resent && now - startedAt >= 300L) {
                    resent = true
                    sendXpFindBroadcast(s)
                }
                val pkt = DatagramPacket(buf, buf.size)
                try {
                    s.receive(pkt)
                } catch (_: SocketTimeoutException) {
                    continue
                } catch (_: Exception) {
                    break
                }
                val parsed = parseXpFoundPacket(buf, pkt.length) ?: continue
                val mac = parsed["mac"] as? String ?: continue
                if (byMac.putIfAbsent(mac, parsed) == null) {
                    lastAddAt = SystemClock.elapsedRealtime()
                }
            }
        }
        return byMac.values.toList()
    }

    private fun openScanSocket(): DatagramSocket? {
        runCatching {
            val s = DatagramSocket(null)
            s.reuseAddress = true
            s.bind(InetSocketAddress(XP_UDP_PORT))
            return s
        }
        return runCatching { DatagramSocket() }.getOrNull()
    }

    /// Gắn socket UDP vào mạng Wi-Fi / Ethernet đang nối (Android 6+) để broadcast
    /// `255.255.255.255` luôn đi ra đúng LAN kể cả khi điện thoại bật song song 4G
    /// và Wi-Fi không có Internet.
    private fun bindDatagramToLocalNetwork(context: Context?, sock: DatagramSocket) {
        if (context == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val cm = context.applicationContext
            .getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        runCatching {
            @Suppress("DEPRECATION")
            for (network in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(network) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
                ) {
                    network.bindSocket(sock)
                    return
                }
            }
        }
    }

    private fun broadcastTargets(): Set<String> {
        val targets = linkedSetOf("255.255.255.255")
        runCatching {
            NetworkInterface.getNetworkInterfaces()?.toList()?.forEach { nif ->
                if (!nif.isUp || nif.isLoopback) return@forEach
                nif.interfaceAddresses?.forEach { ia ->
                    ia.broadcast?.hostAddress?.let { targets.add(it) }
                }
            }
        }
        return targets
    }

    private fun sendXpFindBroadcast(sock: DatagramSocket) {
        val find = "XP0001FIND".toByteArray(Charsets.US_ASCII)
        for (host in broadcastTargets()) {
            runCatching {
                val addr = InetAddress.getByName(host)
                sock.send(DatagramPacket(find, find.size, addr, XP_UDP_PORT))
            }
        }
    }
}
