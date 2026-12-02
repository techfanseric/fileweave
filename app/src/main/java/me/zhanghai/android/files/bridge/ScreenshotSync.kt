package me.zhanghai.android.files.bridge

import android.content.ContentUris
import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.FileObserver
import android.os.Handler
import android.os.HandlerThread
import android.provider.MediaStore
import androidx.core.content.ContextCompat
import androidx.lifecycle.Observer
import java.io.File
import java.io.InputStream
import me.zhanghai.android.files.folderbridge.ScreenshotBackend
import me.zhanghai.android.files.settings.Settings
import me.zhanghai.android.files.util.valueCompat
import org.json.JSONArray
import org.json.JSONObject

/** Event-driven sync of new images and finished videos inside supported screenshot folders.
 * No gallery-wide uploads or background polling; API 29+ excludes pending media rows.
 * Legacy devices observe completed writes in the same directory.
 */
object ScreenshotSync {
    /** 只认落库时间在此窗口内的图片，防止迟到的重复通知翻出陈旧行。 */
    private const val RECENT_WINDOW_SECONDS = 30L

    /**
     * 进程内去重表容量：MediaStore 对同一次落盘可能连发多次通知（插入、扫描完成
     * 等），32 条足以覆盖一次通知风暴；超量整体清空——截屏低频，老 key 留着没有
     * 意义，这比逐条过期简单且不会无界增长。
     */
    private const val MAX_REMEMBERED = 32

    /** 服务侧期望：连接成功为 true，断开/停用为 false。仅在主线程访问。 */
    private var serviceConnected = false

    /** 观察器是否真正注册（开关关闭时为 false，即使服务仍连接）。仅在主线程访问。 */
    @Volatile private var observing = false
    private var appContext: Context? = null
    private var handlerThread: HandlerThread? = null
    @Volatile private var worker: Handler? = null
    private var contentObserver: ContentObserver? = null
    private val fileObservers = mutableListOf<FileObserver>()
    private var settingsObserved = false
    private var startedAtSeconds = 0L

    private enum class Result { SENDING, SENT, FAILED }
    private class Capture(val name: String, val pin: String, val open: () -> InputStream?) {
        val time = System.currentTimeMillis()
        var result = Result.SENDING
        var uploading = false
    }
    private val captures = LinkedHashMap<String, Capture>()

    /** 让截屏推送开关即时生效：关掉立刻注销观察者，重开且仍连接则立刻恢复。 */
    private val settingObserver = Observer<Boolean> { enabled ->
        if (enabled) {
            if (serviceConnected) startObserving()
        } else {
            stopObserving()
        }
    }

    /** 连接成功后由 BridgeConnectionService 调用；重复调用无副作用。 */
    fun start(context: Context) {
        val app = context.applicationContext
        ContextCompat.getMainExecutor(app).execute {
            if (!BackgroundConnections.active) return@execute
            serviceConnected = true
            // 单例随进程存活，持应用级 Context 即可，不持有任何组件引用。
            appContext = app
            if (!settingsObserved) {
                // 常驻单例随进程存活，观察器只注册一次，不需要反注册。
                Settings.SCREENSHOT_SYNC.observeForever(settingObserver)
                settingsObserved = true
            }
            if (Settings.SCREENSHOT_SYNC.valueCompat) startObserving()
        }
    }

    /** 断开或停用时由 BridgeConnectionService 调用；重复调用无副作用。 */
    fun stop(context: Context) {
        ContextCompat.getMainExecutor(context.applicationContext).execute {
            serviceConnected = false
            stopObserving()
        }
    }

    private fun startObserving() {
        if (observing) return
        val app = appContext ?: return
        observing = true
        startedAtSeconds = System.currentTimeMillis() / 1000
        val thread = HandlerThread("FileWeave-screenshot-sync").apply { start() }
        handlerThread = thread
        worker = Handler(thread.looper)
        if (Build.VERSION.SDK_INT >= 29) {
            val images = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val observer = object : ContentObserver(worker) {
                override fun onChange(selfChange: Boolean, uri: Uri?) {
                    // 本应用不写 MediaStore，selfChange 理论上不会出现；防御性忽略，
                    // 只处理系统截图管道或其他应用落库引起的通知。
                    if (!selfChange) scanRecent(app)
                }
            }
            // 对整个图片库树注册（notifyForDescendants），具体圈定在查询条件里完成。
            app.contentResolver.registerContentObserver(images, true, observer)
            app.contentResolver.registerContentObserver(
                MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), true, observer)
            contentObserver = observer
        } else {
            observeScreenshotsDirectory(app)
        }
    }

    /** API 23–28：没有 RELATIVE_PATH，直接观察支持目录的文件事件。 */
    @Suppress("DEPRECATION")
    private fun observeScreenshotsDirectory(app: Context) {
        for (relative in ScreenshotBackend.DIRECTORIES) {
            val directory = File(Environment.getExternalStorageDirectory(), relative)
            val observer = object : FileObserver(directory.absolutePath, FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO) {
                override fun onEvent(event: Int, path: String?) {
                    if (path != null) worker?.post { uploadLegacy(app, File(directory, path)) }
                }
            }
            observer.startWatching()
            fileObservers.add(observer)
        }
    }

    private fun stopObserving() {
        if (!observing) return
        observing = false
        contentObserver?.let { appContext?.contentResolver?.unregisterContentObserver(it) }
        contentObserver = null
        fileObservers.forEach { it.stopWatching() }
        fileObservers.clear()
        worker?.removeCallbacksAndMessages(null)
        handlerThread?.quit()
        handlerThread = null
        worker = null
        synchronized(captures) {
            captures.values.filter { it.result == Result.SENDING && !it.uploading }.forEach { it.result = Result.FAILED }
        }
    }

    /** API 29+：落库通知到达后，查最近窗口内 Screenshots 目录的新图片与已完成的视频。 */
    private fun scanRecent(app: Context) {
        val config = BridgeStore.read(app) ?: return
        val since = maxOf(startedAtSeconds, System.currentTimeMillis() / 1000 - RECENT_WINDOW_SECONDS)
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATE_MODIFIED,
            MediaStore.Images.Media.RELATIVE_PATH
        )
        val pathColumn = MediaStore.Images.Media.RELATIVE_PATH
        val paths = ScreenshotBackend.DIRECTORIES.joinToString(" OR ") { "$pathColumn = ? OR $pathColumn LIKE ?" }
        val selection = "${MediaStore.Images.Media.DATE_MODIFIED} >= ? AND ($paths)" +
            " AND ${MediaStore.MediaColumns.IS_PENDING} = 0" +
            " AND ${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (1, 3)"
        val arguments = (listOf(since.toString()) + ScreenshotBackend.DIRECTORIES.flatMap { listOf("$it/", "$it/%") }).toTypedArray()
        try {
            app.contentResolver.query(
                MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),
                projection, selection, arguments,
                "${MediaStore.Images.Media.DATE_MODIFIED} DESC"
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getLong(0)
                    val name = cursor.getString(1) ?: continue
                    val modified = cursor.getLong(2)
                    val directory = cursor.getString(3).orEmpty().trimEnd('/')
                    if (!ScreenshotBackend.isCaptureDirectory(directory)) continue
                    val uri = ContentUris.withAppendedId(MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), id)
                    sendNew(app, config, "media:$id:$modified", name) {
                        val stillSameCapture = app.contentResolver.query(uri, projection, null, null, null)?.use { current ->
                            current.moveToFirst() && current.getString(1) == name && current.getLong(2) == modified &&
                                current.getString(3).orEmpty().trimEnd('/') == directory
                        } == true
                        if (stillSameCapture) app.contentResolver.openInputStream(uri) else null
                    }
                }
            }
        } catch (_: Exception) {
            // 查询失败静默放弃：这是尽力而为的辅助通道，不向用户报错。
        }
    }

    /** API 23–28 分支：直接读支持目录里的新文件。 */
    @Suppress("DEPRECATION")
    private fun uploadLegacy(app: Context, file: File) {
        // 只推常见截图与录屏格式，目录里可能混有第三方应用写入的其他文件。
        if (!file.isFile || file.canonicalFile != file.absoluteFile || !ScreenshotBackend.isCapture(file.name)) return
        val config = BridgeStore.read(app) ?: return
        val modified = file.lastModified()
        sendNew(app, config, "file:${file.absolutePath}:$modified", file.name) {
            file.takeIf { it.lastModified() == modified && it.canonicalFile == it.absoluteFile }?.inputStream()
        }
    }

    private fun sendNew(app: Context, config: BridgeConfig, key: String, name: String, open: () -> InputStream?) {
        val capture = synchronized(captures) {
            if (!observing || captures.containsKey(key)) return
            if (captures.size >= MAX_REMEMBERED) captures.remove(captures.keys.first())
            Capture(name, config.pin, open).also { captures[key] = it }
        }
        upload(app, capture)
    }

    private fun upload(app: Context, capture: Capture) {
        synchronized(captures) {
            if (capture.result != Result.SENDING || capture.uploading) return
            capture.uploading = true
        }
        val config = BridgeStore.read(app)?.takeIf { it.pin == capture.pin }
        val bridge = if (observing && config != null) BackgroundConnections.automaticClient(config) else null
        var sent = false
        try {
            if (bridge != null) capture.open()?.use { input ->
                bridge.upload(capture.name, input)
                sent = true
            }
        } catch (_: Exception) {
            // Keep the failure available for an explicit retry after reconnect.
        } finally {
            bridge?.let(BackgroundConnections::releaseClient)
            synchronized(captures) {
                capture.uploading = false
                capture.result = if (sent) Result.SENT else Result.FAILED
            }
        }
    }

    fun status(context: Context, retry: Boolean): String {
        val pin = BridgeStore.read(context)?.pin
        val handler = worker
        val enabled = Settings.SCREENSHOT_SYNC.valueCompat
        val canRetry = enabled && observing && handler != null
        val results = synchronized(captures) {
            val entries = captures.values.filter { it.pin == pin }
            if (retry && canRetry) for (capture in entries.filter { it.result == Result.FAILED }) {
                capture.result = Result.SENDING
                if (handler?.post { upload(context, capture) } != true) capture.result = Result.FAILED
            }
            JSONArray(entries.takeLast(8).reversed().map { capture ->
                JSONObject().put("name", capture.name).put("time", capture.time)
                    .put("result", capture.result.name.lowercase(java.util.Locale.ROOT))
            })
        }
        return JSONObject().put("enabled", enabled).put("canRetry", canRetry).put("items", results).toString()
    }
}
