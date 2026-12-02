package me.zhanghai.android.files.folderbridge

import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import me.zhanghai.android.files.filelist.RecentFilesSettings
import java.io.File

/** Read-only, bounded projection of the same MediaStore index used by Recent Files on Android. */
object RecentFilesBridge {
    @Suppress("DEPRECATION")
    fun list(context: Context, limit: Int = 50): List<FolderBridgeKernel.RecentStorageFile> {
        val root = Environment.getExternalStorageDirectory().canonicalFile
        val rootPrefix = root.path.trimEnd('/') + "/"
        val rules = RecentFilesSettings.read()
        val conditions = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) conditions += "${MediaStore.MediaColumns.IS_PENDING} = 0"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) conditions += "${MediaStore.MediaColumns.IS_TRASHED} = 0"
        val result = ArrayList<FolderBridgeKernel.RecentStorageFile>(limit)
        context.contentResolver.query(
            MediaStore.Files.getContentUri("external"),
            arrayOf(MediaStore.MediaColumns.DATA, MediaStore.MediaColumns.DATE_ADDED),
            conditions.takeIf { it.isNotEmpty() }?.joinToString(" AND "), null,
            "${MediaStore.MediaColumns.DATE_ADDED} DESC, ${MediaStore.MediaColumns._ID} DESC"
        )?.use { cursor ->
            while (cursor.moveToNext() && result.size < limit) {
                val absolute = cursor.getString(0)?.takeIf { it.startsWith(rootPrefix) } ?: continue
                if (!rules.includes(absolute)) continue
                val file = File(absolute)
                if (!file.isFile || !file.canRead() || file.name.startsWith('.')) continue
                // Indexed sizes can be missing or stale while an app finishes writing a file.
                val size = file.length()
                if (size == 0L) continue
                val relative = absolute.removePrefix(rootPrefix).replace(File.separatorChar, '/')
                if (relative.split('/').any { it.isEmpty() || it == "." || it == ".." }) continue
                result += FolderBridgeKernel.RecentStorageFile(
                    file.name, "Phone storage/$relative", size,
                    if (cursor.isNull(1)) 0 else cursor.getLong(1)
                )
            }
        }
        return result
    }
}
