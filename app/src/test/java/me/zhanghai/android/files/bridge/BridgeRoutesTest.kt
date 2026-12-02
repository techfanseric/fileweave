package me.zhanghai.android.files.bridge

import org.junit.Assert.*
import org.junit.Test

class BridgeRoutesTest {
    private val lan = BridgeConfig("192.168.1.20", 8787, "a".repeat(64), "T".repeat(43))
    private val tail = "100.69.12.40"

    @Test fun oldRecordRetainsBothRoutesAfterRoaming() {
        val legacy = BridgeConfig.fromJson(lan.json())
        val learned = legacy.rememberRoute(legacy, tail)
        assertEquals(listOf(lan.host, tail), learned.routes(emptyList()).map { it.host })
        val remote = learned.routes(emptyList()).last().rememberRoute(learned, tail)
        val restored = BridgeConfig.fromJson(remote.json())
        assertEquals(listOf(tail, lan.host), restored.routes(emptyList()).map { it.host })
        assertEquals(tail, restored.rememberRoute(restored, "").tailnetHost)
    }

    @Test fun currentBonjourAddressIsTriedOnlyForTheApprovedMac() {
        val learned = lan.rememberRoute(lan, tail)
        val current = BridgeDiscovery.MacEndpoint("mac", "192.168.1.33", 8788, lan.pin)
        val stranger = current.copy(name = "other", host = "192.168.1.2", pin = "b".repeat(64))
        val routes = learned.routes(listOf(current, stranger))
        assertEquals(listOf(current.host, lan.host, tail), routes.map { it.host })
        assertEquals(8788, routes.first().port)
        assertTrue(routes.all { it.pin == lan.pin && it.token == lan.token })
    }

    @Test fun advertisedTailnetAddressMustBeCanonicalSharedAddressIPv4() {
        for (value in listOf("100.64.0.1", "100.127.255.255", tail))
            assertTrue(value, BridgeConfig.isTailnetIPv4(value))
        for (value in listOf("100.63.255.255", "100.128.0.1", "100.064.0.1", "100.64.0.256",
            "127.0.0.1", "100.64.1.1@elsewhere", "evil.ts.net", ""))
            assertNull(value, lan.rememberRoute(lan, value).tailnetHost)
    }
}
