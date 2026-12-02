package me.zhanghai.android.files.folderbridge

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import androidx.lifecycle.Observer
import java8.nio.file.Files
import java8.nio.file.Path
import java8.nio.file.Paths
import me.zhanghai.android.files.filejob.FileJobService
import me.zhanghai.android.files.lanshare.LanShareActivity
import me.zhanghai.android.files.lanshare.LanShareBackend
import me.zhanghai.android.files.lanshare.LanShareService
import me.zhanghai.android.files.provider.document.createDocumentTreeRootPath
import me.zhanghai.android.files.util.extraPathList
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Authenticated paired requests only. Reuses the phone's provider-aware file jobs. */
class PairedFileOperations(
    private val context: Context,
    private val recordings: FolderBridgeBackend,
    private val screenshots: ScreenshotBackend
) {
    private val main = Handler(Looper.getMainLooper())

    @Synchronized fun perform(body: String): String {
        val request = JSONObject(body)
        val action = request.getString("action")
        require(action in setOf("rename", "copy", "move", "share", "delete")) { "Unknown operation" }
        if (action == "share" || action == "delete") {
            val items = if (request.has("items")) {
                val array = request.getJSONArray("items")
                require(array.length() > 0)
                (0 until array.length()).map { array.getJSONObject(it) }
            } else listOf(request.getJSONObject("item"))
            val paths = items.map { item ->
                if (action == "delete") require(item.getString("scope") == "storage")
                resolve(item).also { check(Files.exists(it)) { "File no longer exists" } }
            }.distinct()
            if (action == "share") return startShare(paths)
            onMain { FileJobService.delete(paths, context) }
            return JSONObject().put("queued", true).toString()
        }
        val source = resolve(request.getJSONObject("item"))
        check(Files.exists(source)) { "File no longer exists" }
        when (action) {
            "rename" -> {
                val name = request.getString("name")
                require(name.isNotBlank() && name != "." && name != ".." && name.none { it == '/' || it == '\\' || it == '\u0000' }) { "Invalid file name" }
                val target = source.resolveSibling(name)
                check(!Files.exists(target)) { "Destination already exists" }
                Files.move(source, target)
                scan(source); scan(target)
            }
            "copy", "move" -> {
                val destination = request.getJSONObject("destination")
                require(destination.getString("scope") == "storage") { "Select a destination folder" }
                val target = resolve(destination, allowRoot = true)
                require(Files.isDirectory(target) && target != source && !target.startsWith(source)) { "Invalid destination folder" }
                check(!Files.exists(target.resolve(source.fileName.toString()))) { "Destination already exists" }
                onMain {
                    if (action == "copy") FileJobService.copy(listOf(source), target, context)
                    else FileJobService.move(listOf(source), target, context)
                }
                return JSONObject().put("queued", true).toString()
            }

        }
        return "{\"queued\":false}"
    }

    private fun resolve(item: JSONObject, allowRoot: Boolean = false): Path {
        val path = item.getString("path")
        require(FolderBridgePaths.isSafeRelativePath(path)) { "Invalid path" }
        return when (item.getString("scope")) {
            "storage" -> PairedShares.operationPath(path.split('/'), item.optBoolean("selected"), allowRoot)
            "screenshots" -> {
                check(PairedShares.files) { "Sharing stopped" }
                require(screenshots.listFiles().any { (it.trashPath ?: it.path) == path }) { "Screenshot no longer exists" }
                LanShareBackend(listOf(Paths.get(android.os.Environment.getExternalStorageDirectory().absolutePath)), flattenSingleRoot = true)
                    .resolveForPairedOperation(path.split('/'))
            }
            "recordings" -> {
                check(PairedShares.recordings) { "Sharing stopped" }
                require(recordings.listFiles().any { (it.trashPath ?: it.path) == path }) { "Recording no longer exists" }
                val root = when (recordings) {
                    is FolderBridgeFileBackend -> Paths.get(recordings.rootDirectory.absolutePath)
                    is FolderBridgeSafBackend -> recordings.treeUri.createDocumentTreeRootPath()
                    else -> error("Unsupported recordings source")
                }
                LanShareBackend(listOf(root), flattenSingleRoot = true).resolveForPairedOperation(path.split('/'))
            }
            else -> error("Unknown scope")
        }
    }

    private fun onMain(block: () -> Unit) {
        val done = CountDownLatch(1)
        var failure: Throwable? = null
        main.post { try { block() } catch (error: Throwable) { failure = error } finally { done.countDown() } }
        check(done.await(5, TimeUnit.SECONDS)) { "Phone is busy" }
        failure?.let { throw IllegalStateException(it.message, it) }
    }

    private fun startShare(paths: List<Path>): String {
        val done = CountDownLatch(1)
        var result: LanShareService.State? = null
        var started = false
        val observer = Observer<LanShareService.State> { state ->
            if (state.starting) started = true
            if (started && !state.starting) { result = state; done.countDown() }
        }
        try {
            onMain {
                LanShareService.state.observeForever(observer)
                ContextCompat.startForegroundService(context,
                    Intent(context, LanShareService::class.java).setAction(LanShareService.ACTION_START).apply {
                        extraPathList = paths
                    })
            }
            check(done.await(15, TimeUnit.SECONDS)) { "Phone share timed out" }
            val state = checkNotNull(result)
            state.error?.let { error(it) }
            val url = state.url ?: error("Phone share failed")
            // The service owns the share. Opening its existing UI must not start another share.
            main.post {
                try { context.startActivity(Intent(context, LanShareActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                catch (_: Exception) { /* Link is still usable if Android blocks a background activity. */ }
            }
            return JSONObject().put("url", url).put("queued", false).toString()
        } finally { main.post { LanShareService.state.removeObserver(observer) } }
    }

    private fun scan(path: Path) {
        if (path.toUri().scheme == "file") android.media.MediaScannerConnection.scanFile(context, arrayOf(path.toString()), null, null)
    }
}
