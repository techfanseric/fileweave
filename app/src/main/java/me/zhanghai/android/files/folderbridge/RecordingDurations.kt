package me.zhanghai.android.files.folderbridge

import android.content.Context
import android.media.MediaMetadataRetriever
import android.provider.DocumentsContract
import java.io.File

/** Metadata only; never downloads/transcribes audio. Cache is scoped to this shared backend. */
class RecordingDurations(private val context: Context, private val backend: FolderBridgeBackend) {
    private data class Key(val id: String, val path: String, val size: Long, val modified: Long)
    private val cache = object : LinkedHashMap<Key, Long?>(128, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Key, Long?>?) = size > 1024
    }

    @Synchronized fun durationMillis(item: FolderBridgeItem): Long? {
        if (!PairedShares.recordings) return null
        val path = item.trashPath ?: item.path
        val key = Key(item.id, path, item.size, item.mtime)
        if (cache.containsKey(key)) return cache[key]
        val retriever = MediaMetadataRetriever()
        val duration = try {
            require(FolderBridgePaths.isSafeRelativePath(path))
            when (backend) {
                is FolderBridgeFileBackend -> {
                    val root = backend.rootDirectory.canonicalFile
                    val file = File(root, path).canonicalFile
                    require(file.path.startsWith(root.path + File.separator))
                    retriever.setDataSource(file.path)
                }
                is FolderBridgeSafBackend -> retriever.setDataSource(context,
                    DocumentsContract.buildDocumentUriUsingTree(backend.treeUri, item.id))
                else -> return null
            }
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it >= 0 }
        } catch (_: Exception) { null }
        finally { retriever.release() }
        cache[key] = duration
        return duration
    }
}
