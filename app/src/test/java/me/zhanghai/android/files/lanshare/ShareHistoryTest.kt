package me.zhanghai.android.files.lanshare

import org.json.JSONArray
import org.junit.Assert.*
import org.junit.Test

class ShareHistoryTest {
    @Test fun replacementStopsOnlyThePreviousShare() {
        var now = 100L
        val history = ShareHistory(now = { now })
        val first = history.begin(listOf("first.txt"), "http://example/first")
        now = 200
        val second = history.begin(listOf("second.txt"), "http://example/second")
        assertFalse(history.isActive(first)); assertTrue(history.isActive(second))
        val entries = JSONArray(history.json(true))
        assertEquals(200, entries.getJSONObject(1).getLong("stoppedAt"))
        assertFalse(entries.getJSONObject(1).has("url"))
    }
    @Test fun clearStoppedPreservesLiveShareAndLink() {
        val history = ShareHistory()
        history.begin(listOf("old.txt"), "http://example/old")
        val active = history.begin(listOf("new.txt"), "http://example/live")
        history.clearStopped()
        assertEquals(1, JSONArray(history.json(true)).length())
        assertTrue(history.isActive(active))
        assertEquals("http://example/live", JSONArray(history.json(true)).getJSONObject(0).getString("url"))
    }
    @Test fun persistenceNeverContainsCapabilityAndRestartEndsLiveRecords() {
        val history = ShareHistory(now = { 100 })
        val id = history.begin(listOf("name.txt"), "http://example/?code=123456")
        val saved = history.json()
        assertFalse(saved.contains("123456")); assertFalse(saved.contains("url"))
        val restored = ShareHistory(saved, now = { 300 })
        assertFalse(restored.isActive(id))
        assertEquals(300, JSONArray(restored.json()).getJSONObject(0).getLong("stoppedAt"))
    }
    @Test fun stoppedLinksCannotBeRestoredByCodeRenewal() {
        val history = ShareHistory()
        val id = history.begin(listOf("one"), "old")
        history.updateURL(id, "new")
        assertEquals("new", JSONArray(history.json(true)).getJSONObject(0).getString("url"))
        history.stopCurrent(); history.updateURL(id, "revived")
        assertFalse(JSONArray(history.json(true)).getJSONObject(0).has("url"))
    }
    @Test fun boundedHistoryKeepsCurrentShare() {
        val history = ShareHistory()
        repeat(120) { history.begin(listOf("file-$it"), "url-$it") }
        assertEquals(100, JSONArray(history.json()).length())
        history.stopCurrent(); history.clearStopped()
        assertEquals("[]", history.json())
    }
}
