package me.zhanghai.android.files.util

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.annotation.StringRes
import androidx.core.view.isVisible
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import java.io.FileNotFoundException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import java8.nio.file.AccessDeniedException
import java8.nio.file.NoSuchFileException
import me.zhanghai.android.files.R
import me.zhanghai.android.files.databinding.FileViewerErrorActionsBinding

@StringRes
fun fileReadFailure(
    error: Throwable,
    @StringRes fallback: Int = R.string.fw_file_read_failure
): Int {
    val causes = generateSequence(error) { it.cause }.take(12).toList()
    return when {
        causes.any { it is AccessDeniedException || it is SecurityException } ->
            R.string.fw_file_read_permission
        causes.any { it is NoSuchFileException || it is FileNotFoundException } ->
            R.string.fw_file_read_missing
        causes.any { it is ConnectException || it is SocketTimeoutException ||
            it is NoRouteToHostException || it is UnknownHostException } ->
            R.string.fw_file_read_network
        causes.any { it is UnsupportedOperationException } -> R.string.fw_file_read_unsupported
        else -> fallback
    }
}

fun Context.showFileReadDetails(error: Throwable) {
    MaterialAlertDialogBuilder(this)
        .setTitle(R.string.fw_file_read_info)
        .setMessage(generateSequence(error) { it.cause }.take(5).joinToString("\n"))
        .setPositiveButton(android.R.string.ok, null)
        .show()
}

fun FileViewerErrorActionsBinding.show(
    error: Throwable,
    @StringRes reason: Int = fileReadFailure(error),
    retry: () -> Unit,
    openExternally: (() -> Unit)? = null
) {
    errorMessage.setText(reason)
    errorRetry.setOnClickListener { retry() }
    errorOpenExternally.isVisible = openExternally != null
    errorOpenExternally.setOnClickListener { openExternally?.invoke() }
    errorDetails.setOnClickListener { root.context.showFileReadDetails(error) }
    root.isVisible = true
}

fun Activity.openFileInAnotherApp(uri: Uri, mimeType: String) {
    val open = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mimeType)
        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    startActivitySafe(Intent.createChooser(open, getString(R.string.fw_file_open_other))
        .putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(componentName)))
}

fun Context.showServerConnectionFailure(error: Throwable, retry: () -> Unit) {
    val identityFailure = generateSequence(error) { it.cause }.take(12)
        .any { it is SSLPeerUnverifiedException || it is SSLHandshakeException }
    val reason = if (identityFailure) R.string.fw_server_connect_certificate else when (fileReadFailure(error)) {
        R.string.fw_file_read_permission -> R.string.fw_server_connect_permission
        R.string.fw_file_read_network -> R.string.fw_file_read_network
        else -> R.string.fw_server_connect_failure
    }
    MaterialAlertDialogBuilder(this)
        .setTitle(R.string.fw_operation_failed)
        .setMessage(reason)
        .setPositiveButton(R.string.retry) { _, _ -> retry() }
        .setNegativeButton(android.R.string.cancel, null)
        .setNeutralButton(R.string.fw_file_read_info) { _, _ -> showFileReadDetails(error) }
        .show()
}
