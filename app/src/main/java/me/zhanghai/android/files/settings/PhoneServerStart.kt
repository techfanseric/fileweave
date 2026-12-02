package me.zhanghai.android.files.settings

import android.content.Context
import androidx.preference.PreferenceManager
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import me.zhanghai.android.files.R
import me.zhanghai.android.files.util.valueCompat

fun confirmPhoneServerStart(context: Context, webDav: Boolean, configure: (() -> Unit)? = null, start: () -> Unit) {
    val preferences = PreferenceManager.getDefaultSharedPreferences(context)
    val confirmedKey = if (webDav) "webdav_server_start_confirmed" else "ftp_server_start_confirmed"
    val anonymous = (if (webDav) Settings.WEBDAV_SERVER_ANONYMOUS_LOGIN else Settings.FTP_SERVER_ANONYMOUS_LOGIN).valueCompat
    val password = (if (webDav) Settings.WEBDAV_SERVER_PASSWORD else Settings.FTP_SERVER_PASSWORD).valueCompat
    val title = if (webDav) R.string.fw_share_this_phone_webdav else R.string.fw_share_this_phone_ftp
    if (!anonymous && password.isEmpty()) {
        MaterialAlertDialogBuilder(context).setTitle(title).setMessage(R.string.fw_phone_server_password_required)
            .setPositiveButton(if (configure == null) android.R.string.ok else R.string.fw_phone_server_settings) { _, _ -> configure?.invoke() }
            .show()
        return
    }
    if (preferences.getBoolean(confirmedKey, false)) {
        start()
        return
    }
    val directory = (if (webDav) Settings.WEBDAV_SERVER_HOME_DIRECTORY else Settings.FTP_SERVER_HOME_DIRECTORY).valueCompat
    val writable = (if (webDav) Settings.WEBDAV_SERVER_WRITABLE else Settings.FTP_SERVER_WRITABLE).valueCompat
    val user = (if (webDav) Settings.WEBDAV_SERVER_USERNAME else Settings.FTP_SERVER_USERNAME).valueCompat
    val access = if (anonymous) context.getString(R.string.fw_phone_server_anonymous)
        else context.getString(R.string.fw_phone_server_login, user)
    val permission = context.getString(if (writable) R.string.fw_phone_server_read_write else R.string.fw_phone_server_read_only)
    MaterialAlertDialogBuilder(context).setTitle(title)
        .setMessage(context.getString(R.string.fw_phone_server_start_details, directory.toString(), permission, access))
        .setNegativeButton(android.R.string.cancel, null)
        .setPositiveButton(R.string.fw_phone_server_start) { _, _ ->
            preferences.edit().putBoolean(confirmedKey, true).apply()
            start()
        }.show()
}
