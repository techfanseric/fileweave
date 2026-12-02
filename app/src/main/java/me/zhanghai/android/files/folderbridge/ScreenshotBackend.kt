package me.zhanghai.android.files.folderbridge

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import java.io.FileInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.util.Locale

/** Restricted phone screenshot scope. Reuses verified copy/trash/restore operations. */
enum class PhoneMediaCollection(val directories: List<String>, val accepts: (String) -> Boolean) {
    SCREENSHOTS(listOf("Pictures/Screenshots", "DCIM/Screenshots", "Screenshots"), ScreenshotBackend::isImage),
    CAMERA_PHOTOS(listOf("DCIM/Camera"), ScreenshotBackend::isImage),
    CAMERA_VIDEOS(listOf("DCIM/Camera"), ScreenshotBackend::isVideo)
}

class ScreenshotBackend(private val primary: File,
                        private val collection: PhoneMediaCollection = PhoneMediaCollection.SCREENSHOTS,
                        private val changed: (File) -> Unit = {}) : FolderBridgeBackend {
    constructor(primary: File, changed: (File) -> Unit) : this(
        primary,
        PhoneMediaCollection.SCREENSHOTS,
        changed
    )
    override val rootName = if (collection == PhoneMediaCollection.SCREENSHOTS) "Screenshots" else "Camera"
    private fun scopes(): List<Pair<String, FolderBridgeFileBackend>> = collection.directories.mapNotNull { relative ->
        val root = File(primary, relative)
        // Never follow a renamed/symlinked screenshot root into another directory.
        if (root.isDirectory && root.canonicalFile == File(primary.canonicalFile, relative).absoluteFile) relative to FolderBridgeFileBackend(root, collection.accepts) else null
    }
    override fun listFiles(): List<FolderBridgeItem> = scopes().flatMap { (scope, backend) ->
        backend.listFiles().filter { !it.path.split('/').any { part -> part.startsWith('.') } }.map {
            FolderBridgeItem(id = "$scope/${it.id}", path = "$scope/${it.path}", size = it.size, mtime = it.mtime,
                trashPath = it.trashPath?.let { path -> "$scope/$path" }, movedAt = it.movedAt)
        }
    }.sortedByDescending { it.mtime }

    private fun resolve(path: String, trash: Boolean = false): Pair<FolderBridgeFileBackend, String> {
        require(FolderBridgePaths.isSafeRelativePath(path)) { "Invalid screenshot path" }
        val scope = scopes().firstOrNull { path.startsWith(it.first + "/") } ?: throw FileNotFoundException()
        val relative = path.removePrefix(scope.first + "/")
        require(collection.accepts(relative) && relative.split('/').withIndex().none { (index, part) ->
            part.startsWith('.') && !(trash && index == 0 && part == FolderBridgePaths.TRASH_DIR)
        }) { "Not a screenshot" }
        if (!trash) require(!relative.startsWith(FolderBridgePaths.TRASH_DIR + "/"))
        return scope.second to relative
    }
    override fun openFile(path: String): FolderBridgeOpenFile {
        val (backend, relative) = resolve(path, trash = true)
        return backend.openFile(relative)
    }
    fun thumbnail(path: String): ByteArray? {
        if (collection != PhoneMediaCollection.CAMERA_VIDEOS) {
            return imageThumbnail(MAX_THUMBNAIL_SIDE) { openFile(path).input }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O_MR1) return null
        val retriever = MediaMetadataRetriever()
        val bitmap = try {
            (openFile(path).input as FileInputStream).use {
                retriever.setDataSource(it.fd)
                retriever.getScaledFrameAtTime(-1L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    MAX_THUMBNAIL_SIDE, MAX_THUMBNAIL_SIDE)
            }
        } finally { retriever.release() } ?: return null
        return try {
            val bytes = ByteArrayOutputStream()
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 80, bytes)) bytes.toByteArray() else null
        } finally { bitmap.recycle() }
    }
    override fun trash(id: String, path: String): String {
        require(id == path) { "Screenshot identity changed" }
        val (backend, relative) = resolve(path)
        val scope = path.removeSuffix(relative)
        val result = backend.trash(relative, relative)
        try { changed(File(primary, path)) } catch (_: Exception) { }
        return scope + result
    }
    override fun restore(id: String, path: String, to: String) {
        val (backend, relative) = resolve(id, trash = true)
        val (_, target) = resolve(to)
        // The original relative scope must match; never restore across screenshot roots.
        val scope = id.removeSuffix(relative)
        require(path == to && to.startsWith(scope) && to.removePrefix(scope) == target) { "Invalid restore destination" }
        require(id.startsWith(scope + FolderBridgePaths.TRASH_DIR + "/"))
        backend.restore(relative, path.removePrefix(scope), target)
        try { changed(File(primary, to)) } catch (_: Exception) { }
    }
    companion object {
        const val MAX_THUMBNAIL_BYTES = 512 * 1024
        private const val MAX_THUMBNAIL_SIDE = 512
        val DIRECTORIES get() = PhoneMediaCollection.SCREENSHOTS.directories
        fun isImage(name: String) = name.substringAfterLast('.', "").lowercase(Locale.ROOT) in setOf("png", "jpg", "jpeg", "webp", "heic", "heif", "avif", "bmp", "gif")
        fun isCapture(name: String) = isImage(name) || isVideo(name)
        fun isVideo(name: String) = name.substringAfterLast('.', "").lowercase(Locale.ROOT) in setOf("mp4", "mkv", "webm", "3gp", "mov")
        fun isCaptureDirectory(relative: String) = relative.split('/').none { it.startsWith('.') } &&
            DIRECTORIES.any { relative == it || relative.startsWith("$it/") }
    }
}
