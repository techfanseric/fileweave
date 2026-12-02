package me.zhanghai.android.files.folderbridge

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.util.AtomicFile
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong
import java8.nio.file.Path
import java8.nio.file.attribute.BasicFileAttributes
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import me.zhanghai.android.files.compat.DocumentsContractCompat
import me.zhanghai.android.files.compat.directoryCompat
import me.zhanghai.android.files.compat.storageVolumesCompat
import me.zhanghai.android.files.compat.uuidCompat
import me.zhanghai.android.files.provider.common.newInputStream
import me.zhanghai.android.files.provider.common.readAttributes
import me.zhanghai.android.files.provider.document.documentTreeUri
import me.zhanghai.android.files.provider.document.isDocumentPath
import me.zhanghai.android.files.provider.linux.isLinuxPath
import org.json.JSONObject

internal data class SavedTranscript(val key: String, val path: String, val text: String)

internal class TranscriptFiles(private val directory: File) {
    companion object {
        val digestPattern = Regex("[0-9a-f]{64}")
        private fun ByteArray.asHex() = joinToString("") { "%02x".format(it) }
        private fun hash(value: String) = MessageDigest.getInstance("SHA-256")
            .digest(value.toByteArray(Charsets.UTF_8)).asHex()

        fun destinationKey(path: String, location: String?, digest: String?): String =
            if (location != null && digest != null && digestPattern.matches(digest)) {
                "${hash(location)}/$digest"
            } else hash(path)
    }

    fun file(key: String): File {
        require(key.split('/').let { it.size in 1..2 && it.all(digestPattern::matches) })
        return File(directory, "$key.json")
    }

    fun read(key: String): SavedTranscript? = try {
        val obj = JSONObject(file(key).readText())
        val text = obj.getString("text")
        if (text.isBlank()) null else SavedTranscript(key, obj.getString("path"), text)
    } catch (_: Exception) { null }

    fun list(): List<SavedTranscript> = directory.walkTopDown().maxDepth(2)
        .filter { it.isFile && it.extension == "json" }.sortedByDescending(File::lastModified)
        .mapNotNull { read(it.relativeTo(directory).invariantSeparatorsPath.removeSuffix(".json")) }.toList()

    /** Only hash a track if this exact location has received a versioned transcript. */
    suspend fun match(location: String, metadata: () -> Pair<Long, Long>, open: () -> InputStream): String? {
        val locationKey = hash(location)
        if (!File(directory, locationKey).isDirectory) return null
        val initial = metadata()
        val digest = MessageDigest.getInstance("SHA-256")
        val context = currentCoroutineContext()
        open().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                context.ensureActive()
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        if (metadata() != initial) return null
        val key = "$locationKey/${digest.digest().asHex()}"
        return key.takeIf { read(it) != null }
    }
}

internal object TranscriptStore {
    private val generation = AtomicLong()
    val revision: Long get() = generation.get()
    private fun files(context: Context) = TranscriptFiles(File(context.filesDir, "transcripts"))

    @Synchronized fun save(context: Context, backend: FolderBridgeBackend, path: String, text: String, digest: String?) {
        val location = if (digest == null) null else when (backend) {
            is FolderBridgeFileBackend -> resolve(backend.rootDirectory, path)?.path
            is FolderBridgeSafBackend -> treeLocation(context, backend.treeUri, path)
            else -> null
        }
        val key = TranscriptFiles.destinationKey(path, location, digest)
        val target = files(context).file(key)
        target.parentFile?.mkdirs()
        val file = AtomicFile(target)
        val stream = file.startWrite()
        try {
            stream.write(JSONObject().put("path", path).put("text", text).toString().toByteArray(Charsets.UTF_8))
            file.finishWrite(stream)
            generation.incrementAndGet()
        } catch (error: Exception) { file.failWrite(stream); throw error }
    }

    fun list(context: Context) = files(context).list()
    fun read(context: Context, key: String) = files(context).read(key)

    suspend fun match(context: Context, audio: Path): String? {
        return try {
            val store = files(context)
            when {
                audio.isLinuxPath -> {
                    // Transcript lookup only needs the bytes this app can already read.
                    val file = audio.toFile().canonicalFile
                    store.match(file.path, { file.length() to file.lastModified() }, file::inputStream)
                }
                audio.isDocumentPath -> {
                    val location = treeLocation(context, audio.documentTreeUri, audio.toString().removePrefix("/"))
                        ?: return null
                    store.match(location, {
                        val attributes = audio.readAttributes(BasicFileAttributes::class.java)
                        attributes.size() to attributes.lastModifiedTime().toMillis()
                    }, { audio.newInputStream() })
                }
                else -> null
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { null }
    }

    private fun treeLocation(context: Context, tree: Uri, path: String): String? {
        if (!FolderBridgePaths.isSafeRelativePath(path)) return null
        if (tree.authority != DocumentsContractCompat.EXTERNAL_STORAGE_PROVIDER_AUTHORITY) return "$tree\u0000$path"
        val id = DocumentsContract.getTreeDocumentId(tree)
        if (':' !in id) return null
        val volume = id.substringBefore(':')
        val base = if (volume == "primary") Environment.getExternalStorageDirectory() else {
            val manager = context.getSystemService(Context.STORAGE_SERVICE) as StorageManager
            manager.storageVolumesCompat.firstOrNull { it.uuidCompat.equals(volume, ignoreCase = true) }?.directoryCompat
        } ?: return null
        val treePath = id.substringAfter(':')
        val root = if (treePath.isEmpty()) base else resolve(base, treePath) ?: return null
        return resolve(root, path)?.path
    }

    private fun resolve(root: File, path: String): File? {
        if (!FolderBridgePaths.isSafeRelativePath(path)) return null
        val directory = root.canonicalFile
        return File(directory, path).canonicalFile.takeIf { it.path.startsWith(directory.path.trimEnd('/') + "/") }
    }
}
