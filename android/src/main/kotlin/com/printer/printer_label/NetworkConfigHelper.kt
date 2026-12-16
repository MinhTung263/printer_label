package com.printer.printer_label

import android.os.SystemClock
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.SocketTimeoutException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

object NetworkConfigHelper {
    fun parseMac(macStr: String): ByteArray {
        val parts = macStr.split(":", "-")
        val bytes = ByteArray(6)
        if (parts.size == 6) {
            for (i in 0 until 6) {
                bytes[i] = (parts[i].toIntOrNull(16) ?: 0).toByte()
            }
        }
        return bytes
    }

    fun parseIp(ipStr: String): ByteArray {
        val parts = ipStr.split(".")
        val bytes = ByteArray(4)
        if (parts.size == 4) {
            for (i in 0 until 4) {
                bytes[i] = (parts[i].toIntOrNull() ?: 0).toByte()
            }
        }
        return bytes
    }

    /// Quét gói `XP0001FOUND` qua UDP 9000 để đọc cổng in TCP (byte 31..32 little-endian)
    /// mà `UdpDevice` của SDK Android không cung cấp.
    fun scanXpUdpPorts(
        byMac: ConcurrentHashMap<String, MutableMap<String, Any>>,
        portByMac: ConcurrentHashMap<String, Int>,
        lastAddAt: AtomicLong,
        durationMs: Long = 1400L,
    ) {
        runCatching {
            DatagramSocket().use { sock ->
                sock.broadcast = true
                sock.soTimeout = 250
                sendXpFindBroadcast(sock)
                receiveXpFoundPackets(sock, byMac, portByMac, lastAddAt, durationMs)
            }
        }
    }

    private fun sendXpFindBroadcast(sock: DatagramSocket) {
        val find = "XP0001FIND".toByteArray(Charsets.US_ASCII)
        val targets = linkedSetOf("255.255.255.255")
        runCatching {
            NetworkInterface.getNetworkInterfaces()?.toList()?.forEach { nif ->
                if (!nif.isUp || nif.isLoopback) return@forEach
                nif.interfaceAddresses?.forEach { ia ->
                    ia.broadcast?.hostAddress?.let { targets.add(it) }
                }
            }
        }
        for (host in targets) {
            runCatching {
                val addr = InetAddress.getByName(host)
                sock.send(DatagramPacket(find, find.size, addr, 9000))
            }
        }
    }

    private fun receiveXpFoundPackets(
        sock: DatagramSocket,
        byMac: ConcurrentHashMap<String, MutableMap<String, Any>>,
        portByMac: ConcurrentHashMap<String, Int>,
        lastAddAt: AtomicLong,
        durationMs: Long,
    ) {
        val buf = ByteArray(512)
        val deadline = SystemClock.elapsedRealtime() + durationMs
        while (SystemClock.elapsedRealtime() < deadline) {
            val pkt = DatagramPacket(buf, buf.size)
            try {
                sock.receive(pkt)
            } catch (_: SocketTimeoutException) {
                continue
            }
            if (pkt.length < 33) continue
            if (String(buf, 0, 11, Charsets.US_ASCII) != "XP0001FOUND") continue
            val mac = (11..16).joinToString(":") { "%02X".format(buf[it].toInt() and 0xFF) }
            val ip = (19..22).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
            val mask = (23..26).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
            val gw = (27..30).joinToString(".") { "${buf[it].toInt() and 0xFF}" }
            val rawPort = (buf[31].toInt() and 0xFF) or ((buf[32].toInt() and 0xFF) shl 8)
            val portVal = if (rawPort in 1..65535) rawPort else 9100
            val dhcp = pkt.length >= 34 && (buf[33].toInt() and 0xFF) == 1
            portByMac[mac] = portVal
            val existing = byMac[mac]
            if (existing != null) {
                existing["port"] = portVal
            } else {
                byMac[mac] = mutableMapOf(
                    "mac" to mac,
                    "ip" to ip,
                    "mask" to mask,
                    "gateway" to gw,
                    "port" to portVal,
                    "dhcp" to dhcp,
                )
            }
            lastAddAt.set(SystemClock.elapsedRealtime())
        }
    }
}
