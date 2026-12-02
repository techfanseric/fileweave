package me.zhanghai.android.files.bridge

import java.net.InetAddress
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TailnetDiscoveryTest {
    private val peer = InetAddress.getByName("100.69.42.1")
    private val pin = "ab".repeat(32)
    private fun message() = JSONObject().put("service", "fileweave-mac").put("v", 1)
        .put("name", "办公室 Mac").put("port", 8787).put("pin", pin)
    private fun parse(data: ByteArray, source: InetAddress = peer) =
        TailnetDiscovery.parseAnnouncement(source, data, data.size)

    @Test fun sourceSuppliesHost() {
        val bytes = message().put("host", "example.org").toString().toByteArray()
        assertEquals(BridgeDiscovery.MacEndpoint("办公室 Mac", "100.69.42.1", 8787, pin), parse(bytes))
        for (other in listOf("192.168.1.2", "100.128.1.2", "127.0.0.1", "fd7a:115c:a1e0::1")) {
            assertNull(parse(bytes, InetAddress.getByName(other)))
        }
    }

    @Test fun invalidOrTruncatedAnnouncementsAreIgnored() {
        for ((field, value) in listOf("service" to "other", "v" to 2, "port" to "8787",
            "name" to "This\nMac", "port" to -1, "port" to 65536, "pin" to "ab")) {
            assertNull(parse(message().put(field, value).toString().toByteArray()))
        }
        assertNull(parse(message().put("padding", " ".repeat(768)).toString().toByteArray()))
        val valid = message().toString().toByteArray()
        assertNull(TailnetDiscovery.parseAnnouncement(peer, valid, valid.size - 1))
        assertNull(parse(byteArrayOf(-1, -1)))
    }
}
