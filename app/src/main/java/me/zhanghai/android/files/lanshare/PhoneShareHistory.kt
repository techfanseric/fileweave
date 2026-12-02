package me.zhanghai.android.files.lanshare

import android.content.Context
import android.os.Handler
import android.os.Looper
import me.zhanghai.android.files.app.application
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

object PhoneShareHistory {
    private val preferences = application.getSharedPreferences("share_history", Context.MODE_PRIVATE)
    private val history = ShareHistory(preferences.getString("entries", "[]") ?: "[]")
    init { save() } // A process restart ends any formerly active service; never resurrect links.
    private fun save() { preferences.edit().putString("entries", history.json()).apply() }
    @Synchronized fun begin(names: List<String>, url: String): String = history.begin(names, url).also { save() }
    @Synchronized fun updateURL(id: String, url: String) { history.updateURL(id, url); save() }
    @Synchronized fun stopCurrent() { history.stopCurrent(); save() }
    @Synchronized fun snapshot(): String = JSONObject().put("entries", JSONArray(history.json(true))).toString()
    fun request(body: String?): String {
        if (body == null) return snapshot()
        val request = JSONObject(body)
        val done = CountDownLatch(1)
        var error: Throwable? = null
        Handler(Looper.getMainLooper()).post {
            try {
                when (request.getString("action")) {
                    "stop" -> LanShareService.stopShare(request.getString("id"))
                    "stop_all" -> LanShareService.stopAllShares()
                    "clear" -> synchronized(this) { history.clearStopped(); save() }
                    else -> error("Unknown share history operation")
                }
            } catch (failure: Throwable) { error = failure } finally { done.countDown() }
        }
        check(done.await(5, TimeUnit.SECONDS)) { "Phone is busy" }
        error?.let { throw IllegalStateException(it.message, it) }
        return snapshot()
    }
}
