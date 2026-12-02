package me.zhanghai.android.files.bridge

import android.content.Intent
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.preference.PreferenceManager
import me.zhanghai.android.files.app.application
import me.zhanghai.android.files.folderbridge.FolderBridgeService
import me.zhanghai.android.files.folderbridge.PairedShares
import me.zhanghai.android.files.lanshare.LanShareService

/** Session permission, distinct from the user's saved sharing scopes.
 * A process/provider wake-up does not resume networking; a foreground visit does.
 * All lifecycle operations run on main. Automatic clients are guarded across worker threads.
 */
object BackgroundConnections {
    private val handler = Handler(Looper.getMainLooper())
    private val policy = ConnectionIdlePolicy()
    private var initialized = false
    @Volatile var active = false
        private set
    @Volatile private var lastPeerActivity = 0L
    private val clients = mutableSetOf<BridgeClient>()
    private val preferences get() = PreferenceManager.getDefaultSharedPreferences(application)
    private val preferenceListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == ConnectionIdlePolicy.PREFERENCE) handler.post { schedule() }
    }
    private val deadline = Runnable {
        if (remaining() == 0L) stop() else schedule()
    }

    fun initialize() {
        if (initialized) return
        initialized = true
        preferences.registerOnSharedPreferenceChangeListener(preferenceListener)
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) { resume() }
        })
    }

    /** Also used by an explicit Quick Settings start or new browser share. */
    fun resume() {
        synchronized(clients) { active = true }
        policy.resume(SystemClock.elapsedRealtime())
        schedule()
        BridgeConnectionService.start(application)
        PairedShares.ensureStarted(application)
    }

    fun stop() {
        // Close the gate before stopping services, so callbacks cannot restart them.
        val pending = synchronized(clients) {
            active = false
            clients.toList().also { clients.clear() }
        }
        policy.stop()
        handler.removeCallbacks(deadline)
        pending.forEach { it.close() }
        ScreenshotSync.stop(application)
        BridgeConnectionService.stop(application)
        FolderBridgeService.stop(application)
        application.stopService(Intent(application, LanShareService::class.java))
    }

    fun connectionChanged(connected: Boolean) {
        if (!active) return
        policy.connectionChanged(connected, SystemClock.elapsedRealtime())
        schedule()
    }

    /** Only authenticated guest requests / transferred bytes count, not LAN probes. */
    fun peerActivity() { if (active) lastPeerActivity = SystemClock.elapsedRealtime() }

    fun automaticClient(config: BridgeConfig): BridgeClient? = synchronized(clients) {
        if (!active) null else BridgeClient(config).also { clients.add(it) }
    }
    fun releaseClient(client: BridgeClient) {
        synchronized(clients) { clients.remove(client) }
        client.close()
    }
    private fun remaining(): Long? = policy.remaining(SystemClock.elapsedRealtime(),
        ConnectionIdlePolicy.timeout(preferences.getString(ConnectionIdlePolicy.PREFERENCE, "30")),
        lastPeerActivity)
    private fun schedule() {
        handler.removeCallbacks(deadline)
        remaining()?.let { handler.postDelayed(deadline, it) }
    }
}
