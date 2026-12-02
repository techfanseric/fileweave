package me.zhanghai.android.files.folderbridge

import android.content.Context
import androidx.lifecycle.MutableLiveData
import me.zhanghai.android.files.app.application
import me.zhanghai.android.files.bridge.BridgeStore
import me.zhanghai.android.files.lanshare.LanShareBackend
import me.zhanghai.android.files.lanshare.LanShareKernel
import java8.nio.file.Path
import java8.nio.file.Paths

/** Independent user choices. Explicit selections never change the global defaults. */
object PairedShares {
    private val preferences get() = application.getSharedPreferences("paired_shares", Context.MODE_PRIVATE)
    val changes = MutableLiveData(0L)
    var files: Boolean
        get() = preferences.getBoolean("files", true)
        set(value) { preferences.edit().putBoolean("files", value).apply(); changed() }
    var recordings: Boolean
        get() = preferences.getBoolean("recordings", true)
        set(value) { preferences.edit().putBoolean("recordings", value).apply(); changed() }
    @Volatile private var selection: LanShareBackend? = null
    val hasSelection: Boolean get() = selection != null
    @Volatile var selectionVersion = 0L
        private set
    @Synchronized
    fun select(paths: List<Path>): Long {
        selection = LanShareBackend(paths)
        selectionVersion = maxOf(selectionVersion + 1, System.currentTimeMillis())
        changes.postValue(selectionVersion)
        return selectionVersion
    }
    @Synchronized
    fun clearSelection(expectedVersion: Long? = null) {
        if (selection == null || (expectedVersion != null && expectedVersion != selectionVersion)) return
        selection = null
        selectionVersion = maxOf(selectionVersion + 1, System.currentTimeMillis())
        changes.postValue(selectionVersion)
        if (!files && !recordings) FolderBridgeService.stop(application)
    }
    private fun changed() {
        changes.value = System.currentTimeMillis()
        if (!files && !recordings && selection == null) FolderBridgeService.stop(application)
        else ensureStarted(application)
    }
    fun ensureStarted(context: Context) {
        if ((files || recordings || selection != null) && BridgeStore.read(context) != null &&
            FolderBridgeService.statusLiveData.value?.state == FolderBridgeService.State.STOPPED) {
            FolderBridgeService.start(context)
        }
    }
    fun backend(selected: Boolean): LanShareKernel.Backend? {
        val delegate = if (selected) selection else if (files) {
            LanShareBackend(listOf(Paths.get(android.os.Environment.getExternalStorageDirectory().absolutePath)), "Phone storage")
        } else null
        delegate ?: return null
        return object : LanShareKernel.Backend {
            private fun check() { check(if (selected) selection === delegate else files) { "Sharing stopped" } }
            override fun stat(path: List<String>): LanShareKernel.Entry? { check(); return delegate.stat(path) }
            override fun list(path: List<String>): List<LanShareKernel.Entry> { check(); return delegate.list(path) }
            override fun open(path: List<String>, offset: Long): java.io.InputStream {
                check()
                return object : java.io.FilterInputStream(delegate.open(path, offset)) {
                    override fun read(): Int { check(); return super.read() }
                    override fun read(b: ByteArray, off: Int, len: Int): Int { check(); return `in`.read(b, off, len) }
                }
            }
        }
    }

    /** The Finder mount has no useful reason to expose the virtual share label as a folder. */
    fun mountBackend(): LanShareKernel.Backend? {
        if (!files) return null
        val delegate = LanShareBackend(
            listOf(Paths.get(android.os.Environment.getExternalStorageDirectory().absolutePath)),
            "Phone storage",
            flattenSingleRoot = true
        )
        return object : LanShareKernel.Backend {
            private fun check() { check(files) { "Sharing stopped" } }
            override fun stat(path: List<String>): LanShareKernel.Entry? { check(); return delegate.stat(path) }
            override fun list(path: List<String>): List<LanShareKernel.Entry> { check(); return delegate.list(path) }
            override fun open(path: List<String>, offset: Long): java.io.InputStream {
                check()
                return object : java.io.FilterInputStream(delegate.open(path, offset)) {
                    override fun read(): Int { check(); return super.read() }
                    override fun read(b: ByteArray, off: Int, len: Int): Int { check(); return `in`.read(b, off, len) }
                }
            }
        }
    }

    /** Returns a bounded JPEG preview for a recent image without materializing the original. */
    fun storageThumbnail(path: String): ByteArray? {
        if (!FolderBridgePaths.isSafeRelativePath(path) || !ScreenshotBackend.isImage(path)) return null
        val backend = backend(selected = false) ?: return null
        return imageThumbnail(512) {
            backend.open(path.split('/'), 0)
        }
    }

    fun operationPath(path: List<String>, selected: Boolean, allowRoot: Boolean = false): Path {
        val delegate = if (selected) selection else if (files) {
            LanShareBackend(listOf(Paths.get(android.os.Environment.getExternalStorageDirectory().absolutePath)), "Phone storage")
        } else null
        checkNotNull(delegate) { "Sharing stopped" }
        require(path.isNotEmpty()) { "Cannot modify a shared root" }
        val resolved = delegate.resolveForPairedOperation(path)
        require(allowRoot || path.size > 1 || !java8.nio.file.Files.isDirectory(resolved)) { "Cannot modify a shared root" }
        return resolved
    }
}
