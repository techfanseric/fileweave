package me.zhanghai.android.files.bridge

import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import androidx.core.content.ContextCompat
import androidx.lifecycle.LiveData
import androidx.lifecycle.MutableLiveData
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import me.zhanghai.android.files.R
import me.zhanghai.android.files.app.application
import me.zhanghai.android.files.compat.mainExecutorCompat
import me.zhanghai.android.files.util.valueCompat
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Foreground-started Mac session: discovery, pairing and background sync live here.
 * BackgroundConnections owns its Stop/idle deadline; process creation alone never starts it.
 *
 * The service owns the long-lived client and its state is published as LiveData
 * for the UI; user-triggered transfers still run through their own short-lived
 * clients in the activities.
 */
class BridgeConnectionService : Service() {
    private var discovery: BridgeDiscovery? = null
    private val nearby = linkedSetOf<BridgeDiscovery.MacEndpoint>()
    private val retry = BridgeRetry()
    private var loop: Job? = null
    private var pairingJob: Job? = null
    private var pairingBridge: BridgeClient? = null
    private var pairingConfirmed = false
    private var automaticPairingAttempted = false
    private var config: BridgeConfig? = null
    private var client: BridgeClient? = null
    private var connectingClient: BridgeClient? = null
    private var destroyed = false
    private var lastRefresh = 0L
    private var lastFilesRefresh = 0L
    private var lastDiscoveryRestart = 0L
    private var discoveryFailed = false
    private var connecting = AtomicBoolean(false)
    private var lastMacClipboard: String? = null
    private val handler = android.os.Handler(android.os.Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val settleDiscovery = Runnable { autoConnect() }

    override fun onBind(intent: Intent): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        MacLinkNotification.startForeground(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!BackgroundConnections.active) { stopSelf(); return START_NOT_STICKY }
        if (loop?.isActive != true) {
            updateState { it.copy(phase = Phase.DISCOVERING) }
            loop = scope.launch { runLoop() }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        destroyed = true
        scope.cancel()
        connectingClient?.close(); connectingClient = null
        loop?.cancel(); loop = null
        pairingJob?.cancel(); pairingJob = null
        discovery?.stop(); discovery = null
        pairingBridge?.close(); pairingBridge = null
        client?.close(); client = null
        handler.removeCallbacksAndMessages(null)
        BackgroundConnections.connectionChanged(false)
        ScreenshotSync.stop(application)
        MacLinkNotification.stopForeground(this)
        _state.value = State()
        instance = null
        super.onDestroy()
    }

    private suspend fun runLoop() {
        config = BridgeStore.read(application)
        restartDiscovery()
        autoConnect()
        while (true) {
            delay(if (_state.valueCompat.connected) REFRESH_INTERVAL_MILLIS else 5_000L)
            if (discoveryFailed && now() - lastDiscoveryRestart >= 10_000) {
                discoveryFailed = false
                lastDiscoveryRestart = now()
                discovery?.retryBonjour()
            }
            if (_state.valueCompat.connected) {
                if (now() - lastRefresh >= REFRESH_INTERVAL_MILLIS) refresh()
            } else {
                autoConnect()
            }
        }
    }

    private fun now() = android.os.SystemClock.elapsedRealtime()

    private fun restartDiscovery() {
        discovery?.stop()
        nearby.clear()
        publishCandidates()
        discoveryFailed = false
        lastDiscoveryRestart = now()
        discovery = BridgeDiscovery(application, { endpoint ->
            if (!nearby.add(endpoint)) return@BridgeDiscovery
            if (endpoint.pin == config?.pin) retry.reset()
            publishCandidates()
            handler.removeCallbacks(settleDiscovery)
            handler.postDelayed(settleDiscovery, 1500)
        }, { endpoint ->
            // A Bonjour record can disappear while the pinned TLS connection over Tailscale is healthy.
            if (nearby.remove(endpoint)) publishCandidates()
        }, { discoveryFailed = true }).also { it.start() }
    }

    private fun pairingChoices(): Map<String, BridgeDiscovery.MacEndpoint> {
        val devices = nearby.sortedBy { BridgeConfig.isTailnetIPv4(it.host) }.distinctBy { it.pin }
        val nameCounts = devices.groupingBy { it.name }.eachCount()
        return devices.associateBy { if (nameCounts[it.name] == 1) it.name else "${it.name} (${it.host})" }
    }

    private fun publishCandidates() {
        updateState { it.copy(nearbyMacs = pairingChoices().keys.sorted()) }
    }

    private fun autoConnect() {
        if (destroyed || !BackgroundConnections.active || _state.valueCompat.connected || connecting.get() || pairingJob?.isActive == true || !retry.ready(now())) return
        val saved = config
        if (saved == null) {
            if (!automaticPairingAttempted) {
                pairingChoices().values.singleOrNull()?.let(::beginPairing)
            }
            return
        }
        connect(saved.routes(nearby))
    }

    private data class MacSession(val name: String, val files: List<Pair<String, Long>>, val route: BridgeConfig)

    private suspend fun openSession(routes: List<BridgeConfig>): Pair<BridgeClient, MacSession> {
        val previous = config
        var failure: Exception? = null
        for (route in routes) {
            val bridge = BridgeClient(route)
            connectingClient = bridge
            try {
                val session = withContext(Dispatchers.IO) {
                    val status = bridge.json("status", timeoutSeconds = 4)
                    require(status.getInt("protocol") == 1)
                    MacSession(status.getString("name"), readFiles(bridge),
                        route.rememberRoute(previous, status.optString("tailnetHost")))
                }
                return bridge to session
            } catch (error: Exception) {
                bridge.close()
                connectingClient = null
                if (error is CancellationException || error is BridgeHttpException && error.status == 401) throw error
                failure = error
            }
        }
        throw checkNotNull(failure)
    }

    private fun connect(routes: List<BridgeConfig>) {
        if (!connecting.compareAndSet(false, true)) return
        scope.launch {
            try {
                val (bridge, session) = openSession(routes)
                BridgeStore.save(application, session.route)
                client?.close()
                client = bridge
                config = session.route
                retry.reset()
                lastRefresh = now()
                me.zhanghai.android.files.folderbridge.PairedShares.ensureStarted(this@BridgeConnectionService)
                lastFilesRefresh = lastRefresh
                // Mac 配对更换后，旧共享证书在 Mac 侧已失去绑定：重启已在运行的共享
                // 服务，让它按新配对重新签发并广播。刚启动或已停止的服务不归这里管：
                // 前者的启动流程自己会重签，后者尊重用户关掉共享的选择。
                val folderState = me.zhanghai.android.files.folderbridge.FolderBridgeService
                    .statusLiveData.value?.state
                if (me.zhanghai.android.files.folderbridge.FolderBridgeKeys.isEnrollmentStale(application) &&
                    folderState == me.zhanghai.android.files.folderbridge.FolderBridgeService.State.RUNNING
                ) {
                    me.zhanghai.android.files.folderbridge.FolderBridgeService.stop(application)
                    handler.postDelayed({
                        me.zhanghai.android.files.folderbridge.FolderBridgeService.start(application)
                    }, 1_000)
                }
                updateState { it.copy(connected = true, phase = Phase.CONNECTED, macName = session.name, files = session.files) }
                // 连接就绪后才开始观察新截屏；内部会先看截屏推送开关。
                ScreenshotSync.start(application)
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                recover(error)
            } finally {
                connectingClient?.takeUnless { it === client }?.close()
                connectingClient = null
                connecting.set(false)
            }
        }
    }

    private suspend fun refresh() {
        val bridge = client ?: return
        lastRefresh = now()
        val refreshFiles = now() - lastFilesRefresh >= 30_000
        val previousFiles = _state.valueCompat.files
        try {
            val current = config ?: return
            val (files, macClipboard, route) = withContext(Dispatchers.IO) {
                val files = if (refreshFiles) readFiles(bridge) else previousFiles
                val text = bridge.json("clipboard", timeoutSeconds = 6).optString("text")
                val route = if (refreshFiles) {
                    val status = bridge.json("status", timeoutSeconds = 4)
                    current.rememberRoute(current, status.optString("tailnetHost"))
                } else current
                Triple(files, text, route)
            }
            if (route != current) {
                BridgeStore.save(application, route)
                config = route
            }
            if (refreshFiles) lastFilesRefresh = now()
            updateState { it.copy(files = files) }
            if (macClipboard.isNotEmpty() && macClipboard != lastMacClipboard) {
                lastMacClipboard = macClipboard
                // A background service may write the clipboard; reading it still needs
                // focus, which is why the phone -> Mac direction stays user-triggered.
                AutomaticClipboard.receive(this, macClipboard)
                updateState { it.copy(macClipboard = macClipboard) }
            }
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            recover(error)
        }
    }

    private fun recover(error: Exception) {
        client?.close(); client = null
        // 连接断开同步停掉截屏观察：Mac 已不可达，继续上传只会必然失败。
        ScreenshotSync.stop(application)
        retry.failed(now())
        updateState { it.copy(connected = false, phase = Phase.RETRYING, lastError = error.message) }
        // A verified server rejecting the old credential restarts zero-touch pairing.
        if (error is BridgeHttpException && error.status == 401) {
            BridgeStore.forget(application)
            config = null
            automaticPairingAttempted = false
        }
    }

    private suspend fun choosePairingClient(endpoint: BridgeDiscovery.MacEndpoint): BridgeClient {
        val routes = listOf(endpoint) + nearby.filter { it.pin == endpoint.pin && it != endpoint }
        for (candidate in routes.dropLast(1)) {
            val bridge = BridgeClient(candidate.config("0".repeat(43)))
            pairingBridge = bridge
            val reachable = withContext(Dispatchers.IO) {
                try { bridge.reachableForPairing() } catch (_: java.io.IOException) { false }
            }
            if (reachable) return bridge
            bridge.close()
        }
        return BridgeClient(routes.last().config("0".repeat(43))).also { pairingBridge = it }
    }

    private fun beginPairing(endpoint: BridgeDiscovery.MacEndpoint) {
        if (destroyed || !BackgroundConnections.active || connecting.get() || pairingJob?.isActive == true) return
        automaticPairingAttempted = true
        pairingConfirmed = false
        val nonce = android.util.Base64.encodeToString(
            ByteArray(32).also(java.security.SecureRandom()::nextBytes),
            android.util.Base64.URL_SAFE or android.util.Base64.NO_WRAP or android.util.Base64.NO_PADDING
        )
        updateState { it.copy(phase = Phase.PAIRING, pairingName = endpoint.name,
            pairingCode = null, phoneConfirmed = false, pairingIssue = null) }
        pairingJob = scope.launch {
            var approved: BridgeConfig? = null
            var requestId: String? = null
            var failure = R.string.fw_pair_expired
            try {
                val bridge = choosePairingClient(endpoint)
                val id = withContext(Dispatchers.IO) {
                    bridge.pairingRequest("pair/start", org.json.JSONObject().put("nonce", nonce)
                        .put("name", android.os.Build.MODEL.take(80))).getString("id")
                }
                requestId = id
                val code = BridgePairingCode.create(endpoint.pin, nonce)
                updateState { it.copy(pairingCode = code) }
                val deadline = android.os.SystemClock.elapsedRealtime() + 120_000
                while (android.os.SystemClock.elapsedRealtime() < deadline) {
                    delay(1000)
                    val result = withContext(Dispatchers.IO) {
                        bridge.pairingRequest("pair/poll", org.json.JSONObject().put("id", id).put("nonce", nonce))
                    }
                    if (result.getString("state") == "approved" && pairingConfirmed) {
                        approved = bridge.config.copy(token = result.getString("token"))
                        break
                    }
                }
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                failure = when ((error as? BridgeHttpException)?.status) {
                    403 -> R.string.fw_pair_declined
                    404 -> R.string.fw_pair_expired
                    else -> R.string.fw_pair_failed
                }
            } finally {
                val bridge = pairingBridge
                if (!destroyed && BackgroundConnections.active && approved == null && requestId != null && bridge != null) {
                    withContext(kotlinx.coroutines.NonCancellable + Dispatchers.IO) {
                        try {
                            bridge.pairingRequest("pair/cancel",
                                org.json.JSONObject().put("id", requestId).put("nonce", nonce))
                        } catch (_: Exception) { }
                    }
                }
                bridge?.close()
                if (pairingBridge === bridge) pairingBridge = null
            }
            updateState { it.copy(pairingName = null, pairingCode = null, phoneConfirmed = false,
                pairingIssue = if (approved == null) failure else null, phase = Phase.RETRYING) }
            approved?.let { proposed ->
                try {
                    BridgeStore.save(application, proposed)
                    config = proposed
                    connect(listOf(proposed))
                } catch (_: Exception) {
                    updateState { it.copy(phase = Phase.RETRYING) }
                }
            } ?: run {
                retry.failed(now())
                updateState { it.copy(phase = Phase.RETRYING) }
            }
        }
    }

    private fun confirmPairing() {
        if (pairingJob?.isActive != true || _state.valueCompat.pairingCode == null) return
        pairingConfirmed = true
        updateState { it.copy(phoneConfirmed = true) }
    }

    private fun cancelPairing() {
        pairingJob?.cancel()
        pairingConfirmed = false
        updateState { it.copy(phase = Phase.DISCOVERING, pairingName = null, pairingCode = null,
            phoneConfirmed = false, pairingIssue = null) }
    }

    private fun readFiles(bridge: BridgeClient): List<Pair<String, Long>> {
        val array = bridge.json("files", timeoutSeconds = 8).getJSONArray("files")
        return (0 until array.length()).map { array.getJSONObject(it) }
            .map { it.getString("name") to it.getLong("size") }
    }

    private fun updateState(mutate: (State) -> State) {
        mainExecutorCompat.execute {
            if (destroyed || !BackgroundConnections.active) return@execute
            _state.value = mutate(_state.valueCompat)
            BackgroundConnections.connectionChanged(_state.valueCompat.connected)
        }
    }

    enum class Phase { DISCOVERING, PAIRING, CONNECTED, RETRYING }

    data class State(
        val phase: Phase = Phase.DISCOVERING,
        val connected: Boolean = false,
        val macName: String? = null,
        val files: List<Pair<String, Long>> = emptyList(),
        val macClipboard: String? = null,
        val lastError: String? = null,
        val nearbyMacs: List<String> = emptyList(),
        val pairingName: String? = null,
        val pairingCode: String? = null,
        val phoneConfirmed: Boolean = false,
        val pairingIssue: Int? = null,
    )

    companion object {
        const val REFRESH_INTERVAL_MILLIS = 5_000L

        @Volatile
        private var instance: BridgeConnectionService? = null

        private val _state = MutableLiveData(State())
        val stateLiveData: LiveData<State>
            get() = _state

        fun pairWith(name: String) {
            val service = instance ?: return
            service.pairingChoices()[name]?.let(service::beginPairing)
        }

        fun confirmPairingCode() { instance?.confirmPairing() }
        fun cancelPairingRequest() { instance?.cancelPairing() }

        fun start(context: Context) {
            if (!BackgroundConnections.active) return
            ContextCompat.startForegroundService(
                context, Intent(context, BridgeConnectionService::class.java)
            )
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BridgeConnectionService::class.java))
        }
    }
}
