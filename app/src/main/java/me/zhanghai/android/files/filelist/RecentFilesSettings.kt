package me.zhanghai.android.files.filelist

import android.content.Context
import androidx.preference.PreferenceManager
import java8.nio.file.Path
import java8.nio.file.Paths
import java.io.File
import me.zhanghai.android.files.app.application

object RecentFilesSettings {
    enum class Startup { RECENT, LAST, FOLDER }

    private val preferences
        get() = application.getSharedPreferences("recent_files", Context.MODE_PRIVATE)

    fun read(): RecentFileRules {
        val mode = runCatching {
            RecentFileRules.Mode.valueOf(preferences.getString("mode", "ALL")!!)
        }.getOrDefault(RecentFileRules.Mode.ALL)
        return RecentFileRules(mode, preferences.getStringSet("roots", emptySet())!!
            .map { runCatching { File(it).canonicalPath }.getOrDefault(it) }.distinct().sorted())
    }

    fun write(rules: RecentFileRules) {
        preferences.edit().putString("mode", rules.mode.name)
            .putStringSet("roots", rules.roots.toSet()).apply()
    }

    fun startup(): Startup {
        val settings = PreferenceManager.getDefaultSharedPreferences(application)
        return Startup.entries.firstOrNull { it.name == settings.getString("file_startup", null) }
            ?: Startup.RECENT
    }

    fun rememberFolder(path: Path) {
        preferences.edit().putString("last_folder", path.toString()).apply()
    }

    fun lastFolder(): Path? =
        preferences.getString("last_folder", null)?.let { runCatching { Paths.get(it) }.getOrNull() }
}
