/*
 * Copyright (c) 2018 Hai Zhang <dreaming.in.code.zh@gmail.com>
 * All Rights Reserved.
 */

package me.zhanghai.android.files.navigation

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Environment
import android.os.storage.StorageVolume
import androidx.annotation.DrawableRes
import androidx.annotation.Size
import androidx.annotation.StringRes
import java8.nio.file.Path
import java8.nio.file.Paths
import me.zhanghai.android.files.R
import me.zhanghai.android.files.about.AboutActivity
import me.zhanghai.android.files.compat.getDescriptionCompat
import me.zhanghai.android.files.compat.isPrimaryCompat
import me.zhanghai.android.files.compat.pathCompat
import me.zhanghai.android.files.file.JavaFile
import me.zhanghai.android.files.file.asFileSize
import me.zhanghai.android.files.ftpserver.FtpServerActivity
import me.zhanghai.android.files.folderbridge.FolderBridgeActivity
import me.zhanghai.android.files.provider.root.RootAccessLiveData
import me.zhanghai.android.files.settings.Settings
import me.zhanghai.android.files.settings.SettingsActivity
import me.zhanghai.android.files.settings.StandardDirectoryListActivity
import me.zhanghai.android.files.settings.confirmPhoneServerStart
import me.zhanghai.android.files.storage.AddStorageDialogActivity
import me.zhanghai.android.files.storage.FileSystemRoot
import me.zhanghai.android.files.storage.Storage
import me.zhanghai.android.files.storage.StorageVolumeListLiveData
import me.zhanghai.android.files.util.createIntent
import me.zhanghai.android.files.util.isMounted
import me.zhanghai.android.files.util.putArgs
import me.zhanghai.android.files.util.supportsExternalStorageManager
import me.zhanghai.android.files.util.valueCompat
import me.zhanghai.android.files.webdavserver.WebDavServerActivity

val navigationItems: List<NavigationItem?>
    get() =
        mutableListOf<NavigationItem?>().apply {
            add(RecentFilesItem())
            addAll(storageItems)
            if (Environment::class.supportsExternalStorageManager()) {
                // Starting with R, we can get read/write access to non-primary storage volumes with
                // MANAGE_EXTERNAL_STORAGE. However before R, we only have read-only access to them
                // and need to use the Storage Access Framework instead, so hide them in this case
                // to avoid confusion.
                addAll(storageVolumeItems)
            }
            add(AddStorageItem())
            add(IntentMenuItem(
                R.drawable.shared_directory_icon_white_24dp, R.string.fw_lan_hub_title,
                me.zhanghai.android.files.lanshare.LanShareActivity::class.createIntent()
            ))
            // Standard directory categories are hidden from the drawer; the drawer
            // leads with the paired-Mac sharing entries instead. The directories
            // remain reachable from the file list and settings.
            add(IntentMenuItem(
                R.drawable.lock_icon_white_24dp, R.string.fw_vault_title,
                me.zhanghai.android.files.vault.VaultActivity::class.createIntent()
            ))
            addAll(macSharingItems)
            add(null)
            add(PairedShareMenuItem(true, R.drawable.audio_icon_white_24dp, R.string.fw_folder_bridge_title,
                FolderBridgeActivity::class.createIntent()))
            val allBookmarks = bookmarkDirectoryItems
            val captures = allBookmarks.filterIsInstance<BookmarkDirectoryItem>()
                .filter { it.isScreenCaptureDirectory }
            addAll(captures)
            val bookmarkDirectoryItems = allBookmarks.filterNot { it in captures }
            if (bookmarkDirectoryItems.isNotEmpty()) {
                add(null)
                addAll(bookmarkDirectoryItems)
            }
            add(null)
            addAll(menuItems)
        }

internal class RecentFilesItem : NavigationItem() {
    override val id: Long = R.string.fw_recent_files.toLong()
    override val iconRes: Int = R.drawable.recent_files_icon_white_24dp
    override fun getTitle(context: Context): String = context.getString(R.string.fw_recent_files)
    override fun isChecked(listener: Listener): Boolean = listener.isRecentFiles
    override fun onClick(listener: Listener) {
        listener.navigateToRecentFiles()
        listener.closeNavigationDrawer()
    }
    override fun onLongClick(listener: Listener): Boolean {
        listener.configureRecentFiles()
        listener.closeNavigationDrawer()
        return true
    }
}

private val storageItems: List<NavigationItem>
    @Size(min = 0)
    get() =
        Settings.STORAGES.valueCompat
            // The file system root is only usable with a working root shell; showing it on
            // non-rooted devices just leads to a dead end, so hide it there.
            .filter { it.isVisible && (it.path == null || it !is FileSystemRoot || RootAccessLiveData.valueCompat) }
            .map {
                if (it.path != null) PathStorageItem(it) else IntentStorageItem(it)
            }

private abstract class PathItem(val path: Path) : NavigationItem() {
    override fun isChecked(listener: Listener): Boolean = !listener.isRecentFiles && listener.currentPath == path

    override fun onClick(listener: Listener) {
        if (this is NavigationRoot) {
            listener.navigateToRoot(path)
        } else {
            listener.navigateTo(path)
        }
        listener.closeNavigationDrawer()
    }
}

private class PathStorageItem(
    private val storage: Storage
) : PathItem(storage.path!!), NavigationRoot {
    init {
        require(storage.isVisible)
    }

    override val id: Long
        get() = storage.id

    override val iconRes: Int
        @DrawableRes
        get() = storage.iconRes

    override fun getTitle(context: Context): String = storage.getName(context)

    override fun getSubtitle(context: Context): String? =
        storage.linuxPath?.let { getStorageSubtitle(it, context) }

    override fun onLongClick(listener: Listener): Boolean {
        listener.launchIntent(storage.createEditIntent())
        return true
    }

    override fun getName(context: Context): String = getTitle(context)
}

private class IntentStorageItem(
    private val storage: Storage
) : NavigationItem() {
    init {
        require(storage.isVisible)
    }

    override val id: Long
        get() = storage.id

    override val iconRes: Int
        @DrawableRes
        get() = storage.iconRes

    override fun getTitle(context: Context): String = storage.getName(context)

    override fun onClick(listener: Listener) {
        listener.launchIntent(storage.createIntent()!!)
        listener.closeNavigationDrawer()
    }

    override fun onLongClick(listener: Listener): Boolean {
        listener.launchIntent(storage.createEditIntent())
        return true
    }
}

private val storageVolumeItems: List<NavigationItem>
    @Size(min = 0)
    get() =
        StorageVolumeListLiveData.valueCompat.filter { !it.isPrimaryCompat && it.isMounted }
            .map { StorageVolumeItem(it) }

private class StorageVolumeItem(
    private val storageVolume: StorageVolume
) : PathItem(Paths.get(storageVolume.pathCompat)), NavigationRoot {
    override val id: Long
        get() = storageVolume.hashCode().toLong()

    override val iconRes: Int
        @DrawableRes
        get() = R.drawable.sd_card_icon_white_24dp

    override fun getTitle(context: Context): String = storageVolume.getDescriptionCompat(context)

    override fun getSubtitle(context: Context): String? =
        getStorageSubtitle(storageVolume.pathCompat, context)

    override fun getName(context: Context): String = getTitle(context)
}

private fun getStorageSubtitle(linuxPath: String, context: Context): String? {
    var totalSpace = JavaFile.getTotalSpace(linuxPath)
    val freeSpace: Long
    when {
        totalSpace != 0L -> freeSpace = JavaFile.getFreeSpace(linuxPath)
        linuxPath == FileSystemRoot.LINUX_PATH -> {
            // Root directory may not be an actual partition on legacy Android versions (can be
            // a ramdisk instead). On modern Android the system partition will be mounted as
            // root instead so let's try with the system partition again.
            // @see https://source.android.com/devices/bootloader/system-as-root
            val systemPath = Environment.getRootDirectory().path
            totalSpace = JavaFile.getTotalSpace(systemPath)
            freeSpace = JavaFile.getFreeSpace(systemPath)
        }
        else -> freeSpace = 0
    }
    if (totalSpace == 0L) {
        return null
    }
    val freeSpaceString = freeSpace.asFileSize().formatHumanReadable(context)
    val totalSpaceString = totalSpace.asFileSize().formatHumanReadable(context)
    return context.getString(
        R.string.navigation_storage_subtitle_format, freeSpaceString, totalSpaceString
    )
}

private class AddStorageItem : NavigationItem() {
    override val id: Long = R.string.navigation_add_storage.toLong()

    @DrawableRes
    override val iconRes: Int = R.drawable.add_icon_white_24dp

    override fun getTitle(context: Context): String =
        context.getString(R.string.fw_connect_remote_storage)

    override fun onClick(listener: Listener) {
        listener.launchIntent(AddStorageDialogActivity::class.createIntent())
    }
}

private val standardDirectoryItems: List<NavigationItem>
    @Size(min = 0)
    get() =
        StandardDirectoriesLiveData.valueCompat
            .filter { it.isEnabled }
            .map { StandardDirectoryItem(it) }

private class StandardDirectoryItem(
    private val standardDirectory: StandardDirectory
) : PathItem(Paths.get(getExternalStorageDirectory(standardDirectory.relativePath))) {
    init {
        require(standardDirectory.isEnabled)
    }

    override val id: Long
        get() = standardDirectory.id

    override val iconRes: Int
        @DrawableRes
        get() = standardDirectory.iconRes

    override fun getTitle(context: Context): String = standardDirectory.getTitle(context)

    override fun onLongClick(listener: Listener): Boolean {
        listener.launchIntent(StandardDirectoryListActivity::class.createIntent())
        return true
    }
}

val standardDirectories: List<StandardDirectory>
    get() {
        val settingsMap = Settings.STANDARD_DIRECTORY_SETTINGS.valueCompat.associateBy { it.id }
        return defaultStandardDirectories.map {
            val settings = settingsMap[it.key]
            if (settings != null) it.withSettings(settings) else it
        }
    }

private const val relativePathSeparator = ":"

private val defaultStandardDirectories: List<StandardDirectory>
    // HACK: Show QQ, TIM and WeChat standard directories based on whether the directory exists.
    get() =
        DEFAULT_STANDARD_DIRECTORIES.mapNotNull {
            when (it.iconRes) {
                R.drawable.qq_icon_white_24dp, R.drawable.tim_icon_white_24dp,
                R.drawable.wechat_icon_white_24dp -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        // Direct access to Android/data is blocked since Android 11.
                        null
                    } else {
                        for (relativePath in it.relativePath.split(relativePathSeparator)) {
                            val path = getExternalStorageDirectory(relativePath)
                            if (JavaFile.isDirectory(path)) {
                                return@mapNotNull it.copy(relativePath = relativePath)
                            }
                        }
                        null
                    }
                }
                else -> it
            }
        }

// @see android.os.Environment#STANDARD_DIRECTORIES
private val DEFAULT_STANDARD_DIRECTORIES = listOf(
    StandardDirectory(
        R.drawable.alarm_icon_white_24dp, R.string.navigation_standard_directory_alarms,
        Environment.DIRECTORY_ALARMS, false
    ),
    StandardDirectory(
        R.drawable.camera_icon_white_24dp, R.string.navigation_standard_directory_dcim,
        Environment.DIRECTORY_DCIM, true
    ),
    StandardDirectory(
        R.drawable.document_icon_white_24dp, R.string.navigation_standard_directory_documents,
        Environment.DIRECTORY_DOCUMENTS, false),
    StandardDirectory(
        R.drawable.download_icon_white_24dp, R.string.navigation_standard_directory_downloads,
        Environment.DIRECTORY_DOWNLOADS, true
    ),
    StandardDirectory(
        R.drawable.video_icon_white_24dp, R.string.navigation_standard_directory_movies,
        Environment.DIRECTORY_MOVIES, true
    ),
    StandardDirectory(
        R.drawable.audio_icon_white_24dp, R.string.navigation_standard_directory_music,
        Environment.DIRECTORY_MUSIC, true
    ),
    StandardDirectory(
        R.drawable.notification_icon_white_24dp,
        R.string.navigation_standard_directory_notifications, Environment.DIRECTORY_NOTIFICATIONS,
        false
    ),
    StandardDirectory(
        R.drawable.image_icon_white_24dp, R.string.navigation_standard_directory_pictures,
        Environment.DIRECTORY_PICTURES, true
    ),
    StandardDirectory(
        R.drawable.podcast_icon_white_24dp, R.string.navigation_standard_directory_podcasts,
        Environment.DIRECTORY_PODCASTS, false
    ),
    StandardDirectory(
        R.drawable.ringtone_icon_white_24dp, R.string.navigation_standard_directory_ringtones,
        Environment.DIRECTORY_RINGTONES, false
    ),
    StandardDirectory(
        R.drawable.qq_icon_white_24dp, R.string.navigation_standard_directory_qq,
        listOf("Android/data/com.tencent.mobileqq/Tencent/QQfile_recv", "Tencent/QQfile_recv")
            .joinToString(relativePathSeparator), true
    ),
    StandardDirectory(
        R.drawable.tim_icon_white_24dp, R.string.navigation_standard_directory_tim,
        listOf("Android/data/com.tencent.tim/Tencent/TIMfile_recv", "Tencent/TIMfile_recv")
            .joinToString(relativePathSeparator), true
    ),
    StandardDirectory(
        R.drawable.wechat_icon_white_24dp, R.string.navigation_standard_directory_wechat,
        listOf("Android/data/com.tencent.mm/MicroMsg/Download", "Tencent/MicroMsg/Download")
            .joinToString(relativePathSeparator), true
    )
)

internal fun getExternalStorageDirectory(relativePath: String): String =
    @Suppress("DEPRECATION")
    Environment.getExternalStoragePublicDirectory(relativePath).path

private val bookmarkDirectoryItems: List<NavigationItem>
    @Size(min = 0)
    get() = Settings.BOOKMARK_DIRECTORIES.valueCompat.map { BookmarkDirectoryItem(it) }

private class BookmarkDirectoryItem(
    private val bookmarkDirectory: BookmarkDirectory
) : PathItem(bookmarkDirectory.path) {
    // We cannot simply use super.getId() because different bookmark directories may have
    // the same path.
    override val id: Long
        get() = bookmarkDirectory.id

    @DrawableRes
    override val iconRes: Int = R.drawable.directory_icon_white_24dp

    val isScreenCaptureDirectory: Boolean
        get() = bookmarkDirectory.path.fileName?.toString() == "Screenshots"

    // Bookmark labels are user content, even when they happen to equal a translated default.
    override fun getTitle(context: Context): String = bookmarkDirectory.name

    override fun onLongClick(listener: Listener): Boolean {
        listener.launchIntent(
            EditBookmarkDirectoryDialogActivity::class.createIntent()
                .putArgs(EditBookmarkDirectoryDialogFragment.Args(bookmarkDirectory))
        )
        return true
    }
}

private val macSharingItems: List<NavigationItem>
    @Size(3)
    get() = listOf(
        IntentMenuItem(
            R.drawable.clipboard_icon_white_24dp, R.string.fw_navigation_mac_clipboard,
            me.zhanghai.android.files.bridge.ClipboardActivity::class.createIntent()
        ),
        PairedShareMenuItem(false,
            R.drawable.computer_icon_white_24dp, R.string.fw_navigation_mac_shared,
            me.zhanghai.android.files.bridge.BridgeActivity::class.createIntent()
        ),
        ScreenshotSyncMenuItem()
    )

private val menuItems: List<NavigationItem>
    @Size(4)
    get() = listOf(
        ServerMenuItem(false,
            R.drawable.shared_directory_icon_white_24dp, R.string.fw_share_this_phone_ftp,
            FtpServerActivity::class.createIntent()
        ),
        // WebDAV 与 FTP 同属「文件共享」能力，紧挨 FTP 服务器放；图标用 computer 系
        // （挂载端通常是电脑），与顶部的 Mac 共享条目共用视觉语言。
        ServerMenuItem(true,
            R.drawable.computer_icon_white_24dp, R.string.fw_share_this_phone_webdav,
            WebDavServerActivity::class.createIntent()
        ),
        IntentMenuItem(
            R.drawable.settings_icon_white_24dp, R.string.navigation_settings,
            SettingsActivity::class.createIntent()
        ),
        IntentMenuItem(
            R.drawable.about_icon_white_24dp, R.string.navigation_about,
            AboutActivity::class.createIntent()
        )
    )

private abstract class MenuItem(
    @DrawableRes override val iconRes: Int,
    @StringRes val titleRes: Int
) : NavigationItem() {
    override fun getTitle(context: Context): String = context.getString(titleRes)
}

private class IntentMenuItem(
    @DrawableRes iconRes: Int,
    @StringRes titleRes: Int,
    private val intent: Intent
) : MenuItem(iconRes, titleRes) {
    override val id: Long
        get() = intent.component.hashCode().toLong()

    override fun onClick(listener: Listener) {
        listener.launchIntent(intent)
        listener.closeNavigationDrawer()
    }
}

private class ServerMenuItem(
    private val webDav: Boolean,
    @DrawableRes iconRes: Int,
    @StringRes titleRes: Int,
    private val intent: Intent
) : MenuItem(iconRes, titleRes) {
    private val state: String
        get() = if (webDav) me.zhanghai.android.files.webdavserver.WebDavServerService.stateLiveData.value.toString()
            else me.zhanghai.android.files.ftpserver.FtpServerService.stateLiveData.value.toString()
    override val id: Long get() = intent.component.hashCode().toLong()
    override val switchChecked: Boolean get() = state == "RUNNING" || state == "STARTING"
    override val switchEnabled: Boolean get() = state == "RUNNING" || state == "STOPPED"
    override fun toggle(context: Context) {
        val toggleService = {
            if (webDav) me.zhanghai.android.files.webdavserver.WebDavServerService.toggle(context)
            else me.zhanghai.android.files.ftpserver.FtpServerService.toggle(context)
        }
        if (state == "STOPPED") confirmPhoneServerStart(context, webDav, { context.startActivity(intent) }, toggleService)
        else toggleService()
    }
    override fun onClick(listener: Listener) {}
    override fun configure(listener: Listener) { listener.launchIntent(intent) }
    override fun onLongClick(listener: Listener): Boolean { configure(listener); return true }
}

private class PairedShareMenuItem(
    private val recordings: Boolean,
    @DrawableRes iconRes: Int,
    @StringRes titleRes: Int,
    private val intent: Intent
) : MenuItem(iconRes, titleRes) {
    override val toggleOnRowClick = false
    override val id: Long get() = intent.component.hashCode().toLong()
    override val switchChecked: Boolean get() = if (recordings)
        me.zhanghai.android.files.folderbridge.PairedShares.recordings else me.zhanghai.android.files.folderbridge.PairedShares.files
    override fun toggle(context: Context) {
        if (recordings) me.zhanghai.android.files.folderbridge.PairedShares.recordings = !switchChecked
        else me.zhanghai.android.files.folderbridge.PairedShares.files = !switchChecked
    }
    override fun onClick(listener: Listener) { configure(listener); listener.closeNavigationDrawer() }
    override fun configure(listener: Listener) { listener.launchIntent(intent) }
    override fun onLongClick(listener: Listener): Boolean { configure(listener); return true }
}

// 截屏/录屏自动同步：开关就放在侧边栏，不进设置页；点整行即切换。
private class ScreenshotSyncMenuItem : MenuItem(
    R.drawable.camera_icon_white_24dp, R.string.fw_bridge_screenshot_sync_title
) {
    override val id: Long = R.string.fw_bridge_screenshot_sync_title.toLong()
    override val switchChecked: Boolean
        get() = Settings.SCREENSHOT_SYNC.valueCompat
    override fun toggle(context: Context) {
        Settings.SCREENSHOT_SYNC.putValue(!switchChecked)
    }
    override fun onClick(listener: Listener) {}
}
