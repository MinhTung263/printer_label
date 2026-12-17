package com.printer.printer_label

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkConfigHelperTest {
    @Test
    fun buildXpSavePacket_producesValid34BytePacketWithPort9100() {
        val pkt = NetworkConfigHelper.buildXpSavePacket(
            mac = "00:1A:EF:CB:2C:B0",
            ip = "192.168.1.240",
            mask = "255.255.255.0",
            gateway = "192.168.1.1",
            dhcp = false,
        )
        assertNotNull(pkt)
        pkt!!
        assertEquals(34, pkt.size)
        assertEquals("XP0001SAVE", String(pkt, 0, 10, Charsets.US_ASCII))
        assertEquals(0x00, pkt[10].toInt() and 0xFF)
        assertEquals(0x1A, pkt[11].toInt() and 0xFF)
        assertEquals(0xEF, pkt[12].toInt() and 0xFF)
        assertEquals(0xCB, pkt[13].toInt() and 0xFF)
        assertEquals(0x2C, pkt[14].toInt() and 0xFF)
        assertEquals(0xB0, pkt[15].toInt() and 0xFF)
        // Length 34 LE = 0x22, 0x00
        assertEquals(0x22, pkt[16].toInt() and 0xFF)
        assertEquals(0x00, pkt[17].toInt() and 0xFF)
        // IP 192.168.1.240
        assertEquals(192, pkt[18].toInt() and 0xFF)
        assertEquals(168, pkt[19].toInt() and 0xFF)
        assertEquals(1, pkt[20].toInt() and 0xFF)
        assertEquals(240, pkt[21].toInt() and 0xFF)
        // Mask 255.255.255.0
        assertEquals(255, pkt[22].toInt() and 0xFF)
        assertEquals(0, pkt[25].toInt() and 0xFF)
        // Gateway 192.168.1.1
        assertEquals(192, pkt[26].toInt() and 0xFF)
        assertEquals(1, pkt[29].toInt() and 0xFF)
        // Port 9100 LE = 0x8C, 0x23 (not 0x17!)
        assertEquals(0x8C, pkt[30].toInt() and 0xFF)
        assertEquals(0x23, pkt[31].toInt() and 0xFF)
        // DHCP = off, padding = 0
        assertEquals(0x00, pkt[32].toInt() and 0xFF)
        assertEquals(0x00, pkt[33].toInt() and 0xFF)
    }

    @Test
    fun buildXpSavePacket_rejectsInvalidMacOrIp() {
        assertNull(NetworkConfigHelper.buildXpSavePacket(mac = "", ip = "192.168.1.10"))
        assertNull(NetworkConfigHelper.buildXpSavePacket(mac = "00:00:00:00:00:00", ip = "192.168.1.10"))
        assertNull(NetworkConfigHelper.buildXpSavePacket(mac = "00:1A:EF:CB:2C:B0", ip = "bad"))
    }

    @Test
    fun parseXpFoundPacket_readsPditPayloadAndPort() {
        val raw = ByteArray(34)
        System.arraycopy("XP0001FOUND".toByteArray(Charsets.US_ASCII), 0, raw, 0, 11)
        val mac = byteArrayOf(0x00, 0x1A, 0xEF.toByte(), 0xCB.toByte(), 0x2C, 0xB0.toByte())
        System.arraycopy(mac, 0, raw, 11, 6)
        raw[17] = 0x22
        raw[18] = 0x00
        raw[19] = 192.toByte(); raw[20] = 168.toByte(); raw[21] = 123; raw[22] = 100
        raw[23] = 255.toByte(); raw[24] = 255.toByte(); raw[25] = 255.toByte(); raw[26] = 0
        raw[27] = 192.toByte(); raw[28] = 168.toByte(); raw[29] = 123; raw[30] = 1
        // Port 9101 LE = 0x8D, 0x23
        raw[31] = 0x8D.toByte(); raw[32] = 0x23
        raw[33] = 0

        val parsed = NetworkConfigHelper.parseXpFoundPacket(raw, raw.size)
        assertNotNull(parsed)
        assertEquals("00:1A:EF:CB:2C:B0", parsed!!["mac"])
        assertEquals("192.168.123.100", parsed["ip"])
        assertEquals("255.255.255.0", parsed["mask"])
        assertEquals("192.168.123.1", parsed["gateway"])
        assertEquals(9101, parsed["port"])
        assertFalse(parsed["dhcp"] as Boolean)
    }

    @Test
    fun parseXpFoundPacket_handlesDhcpEnabled() {
        val raw = ByteArray(34)
        System.arraycopy("XP0001FOUND".toByteArray(Charsets.US_ASCII), 0, raw, 0, 11)
        raw[11] = 0x00; raw[12] = 0x1A; raw[13] = 0xEF.toByte()
        raw[19] = 192.toByte(); raw[20] = 168.toByte(); raw[21] = 1; raw[22] = 50
        raw[31] = 0x8C.toByte(); raw[32] = 0x23
        raw[33] = 1

        val parsed = NetworkConfigHelper.parseXpFoundPacket(raw, raw.size)
        assertNotNull(parsed)
        assertEquals(9100, parsed!!["port"])
        assertTrue(parsed["dhcp"] as Boolean)
    }

    @Test
    fun parseXpFoundPacket_supportsLegacy31ByteXprinterReply() {
        val raw = ByteArray(31)
        System.arraycopy("XP0001FOUND".toByteArray(Charsets.US_ASCII), 0, raw, 0, 11)
        val mac = byteArrayOf(0x00, 0x61, 0xE2.toByte(), 0x1F, 0xC9.toByte(), 0x43)
        System.arraycopy(mac, 0, raw, 11, 6)
        raw[19] = 192.toByte(); raw[20] = 168.toByte(); raw[21] = 1; raw[22] = 88
        raw[23] = 255.toByte(); raw[24] = 255.toByte(); raw[25] = 255.toByte(); raw[26] = 0
        raw[27] = 192.toByte(); raw[28] = 168.toByte(); raw[29] = 1; raw[30] = 1

        val parsed = NetworkConfigHelper.parseXpFoundPacket(raw, raw.size)
        assertNotNull(parsed)
        assertEquals("00:61:E2:1F:C9:43", parsed!!["mac"])
        assertEquals("192.168.1.88", parsed["ip"])
        assertEquals(9100, parsed["port"])
        assertFalse(parsed["dhcp"] as Boolean)
    }
}
