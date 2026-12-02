package me.zhanghai.android.files.lanshare

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Metadata only on disk. Capability URLs exist only for a live service in this process. */
class ShareHistory(saved: String = "[]", private val now: () -> Long = System::currentTimeMillis) {
    data class Entry(val id: String, val names: List<String>, val startedAt: Long,
                     var stoppedAt: Long?, var url: String? = null)
    private val entries = mutableListOf<Entry>()
    init {
        try {
            val array = JSONArray(saved)
            for (i in 0 until minOf(array.length(), 100)) {
                val value = array.getJSONObject(i)
                val names = value.getJSONArray("names")
                entries.add(Entry(value.getString("id"), (0 until names.length()).map { names.getString(it) },
                    value.getLong("startedAt"), if (value.isNull("stoppedAt")) now() else value.getLong("stoppedAt")))
            }
        } catch (_: Exception) { entries.clear() }
    }
    @Synchronized fun begin(names: List<String>, url: String): String {
        stopCurrent()
        val id = UUID.randomUUID().toString()
        entries.add(0, Entry(id, names.take(100), now(), null, url))
        while (entries.size > 100) entries.removeAt(entries.lastIndex)
        return id
    }
    @Synchronized fun stopCurrent() {
        entries.filter { it.stoppedAt == null }.forEach { it.stoppedAt = now(); it.url = null }
    }
    @Synchronized fun updateURL(id: String, url: String) { entries.firstOrNull { it.id == id && it.stoppedAt == null }?.url = url }
    @Synchronized fun isActive(id: String) = entries.any { it.id == id && it.stoppedAt == null }
    @Synchronized fun clearStopped() { entries.removeAll { it.stoppedAt != null } }
    @Synchronized fun json(includeLiveURL: Boolean = false): String = JSONArray().apply {
        entries.forEach { entry -> put(JSONObject().put("id", entry.id).put("names", JSONArray(entry.names))
            .put("startedAt", entry.startedAt).put("stoppedAt", entry.stoppedAt ?: JSONObject.NULL)
            .apply { if (includeLiveURL && entry.stoppedAt == null) put("url", entry.url) }) }
    }.toString()
}
