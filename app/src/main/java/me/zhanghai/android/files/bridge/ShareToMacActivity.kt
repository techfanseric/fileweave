package me.zhanghai.android.files.bridge

import android.app.Application
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.livedata.observeAsState
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.MutableLiveData
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import me.zhanghai.android.files.R
import me.zhanghai.android.files.features.FeatureActivity
import me.zhanghai.android.files.util.extraPathList
import me.zhanghai.android.files.provider.common.newInputStream
import java8.nio.file.Path

/** Selecting the system share target is the send action; no second confirmation. */
open class ShareToMacActivity : FeatureActivity() {
    private lateinit var transfer: MacShareTransfer
    protected open val fromClipboard = false
    protected open val fromInternalFile = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
        transfer = ViewModelProvider(this)[MacShareTransfer::class.java]
        val internalUpload = fromInternalFile && intent.getBooleanExtra(SendFileActivity.EXTRA_UPLOAD, false)
        val viewing = fromInternalFile && !internalUpload
        if (fromClipboard) {
            val density = resources.displayMetrics.density
            val row = android.widget.LinearLayout(this).apply {
                orientation = android.widget.LinearLayout.HORIZONTAL
                gravity = android.view.Gravity.CENTER_VERTICAL
                setPadding((20 * density).toInt(), (12 * density).toInt(), (12 * density).toInt(), (12 * density).toInt())
                setBackgroundColor(com.google.android.material.color.MaterialColors.getColor(this, com.google.android.material.R.attr.colorSurface))
                addView(android.widget.ProgressBar(this@ShareToMacActivity), android.widget.LinearLayout.LayoutParams((24 * density).toInt(), (24 * density).toInt()))
                addView(android.widget.TextView(this@ShareToMacActivity).apply {
                    setText(R.string.fw_share_sending); textSize = 15f
                    setPadding((16 * density).toInt(), 0, 0, 0)
                }, android.widget.LinearLayout.LayoutParams(0, -2, 1f))
                addView(android.widget.Button(this@ShareToMacActivity).apply {
                    setText(android.R.string.cancel); setOnClickListener { finish() }
                })
            }
            setContentView(row)
            window.setGravity(android.view.Gravity.BOTTOM)
            window.setDimAmount(0f)
            window.setLayout(android.view.ViewGroup.LayoutParams.MATCH_PARENT, android.view.ViewGroup.LayoutParams.WRAP_CONTENT)
        } else {
            composeScreen {
                val state by transfer.progress.observeAsState(MacShareTransfer.Progress())
                val title = stringResource(if (viewing) R.string.fw_bridge_send_action else R.string.fw_share_to_mac)
                me.zhanghai.android.files.design.FeaturePage(title, { finish() }, busy = state.busy) {
                    item { me.zhanghai.android.files.design.StatusLine(stringResource(state.status)) }
                    state.device?.let { device -> item { me.zhanghai.android.files.design.SectionTitle(device) } }
                    if (state.total > 0) item { me.zhanghai.android.files.design.StatusLine(stringResource(
                        R.string.fw_share_batch_progress, state.completed, state.total)) }
                    if (!state.busy) {
                        if (state.uncertain) {
                            item { me.zhanghai.android.files.design.PrimaryAction(stringResource(R.string.fw_share_verified_absent)) { transfer.retry() } }
                            item { me.zhanghai.android.files.design.ContentRow(stringResource(R.string.fw_share_verified_received), onClick = { transfer.skipReceived() }) }
                        } else item {
                            me.zhanghai.android.files.design.PrimaryAction(stringResource(R.string.fw_share_retry_remaining)) { transfer.retry() }
                        }
                    }
                    item { me.zhanghai.android.files.design.ContentRow(stringResource(android.R.string.cancel), onClick = { finish() }) }
                }
            }
        }
        transfer.result.observe(this) { result ->
            Toast.makeText(this, result, Toast.LENGTH_LONG).show()
            finish()
        }
        if (fromInternalFile) {
            val paths = intent.extraPathList
            if (internalUpload) transfer.send(emptyList(), null, files = paths)
            else transfer.send(emptyList(), null, paths = paths)
        } else if (!fromClipboard) {
            try {
                require(intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE
                    || intent.action == Intent.ACTION_PROCESS_TEXT)
                @Suppress("DEPRECATION")
                val uris = when (intent.action) {
                    Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
                    Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
                    else -> emptyList()
                }.ifEmpty {
                    if (intent.action == Intent.ACTION_PROCESS_TEXT) emptyList() else
                        intent.clipData?.let { clip -> (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri } }.orEmpty()
                }.distinct()
                // Never accept arbitrary local paths or turn this exported activity into a
                // proxy for FileWeave's private providers.
                require(uris.all { it.scheme == "content" && it.authority?.startsWith(packageName) == false
                    && it.authority?.startsWith("me.zhanghai.android.files") == false })
                val key = if (intent.action == Intent.ACTION_PROCESS_TEXT) Intent.EXTRA_PROCESS_TEXT else Intent.EXTRA_TEXT
                transfer.send(uris, if (uris.isEmpty()) intent.getCharSequenceExtra(key)?.toString() else null)
            } catch (_: Exception) {
                Toast.makeText(this, R.string.fw_bridge_failure, Toast.LENGTH_LONG).show()
                finish()
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && fromClipboard && !transfer.started) {
            // Read only after gaining input focus, never from a background service.
            val clip = getSystemService(ClipboardManager::class.java).primaryClip
            transfer.send(emptyList(), clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString())
        }
    }
}

/** Internal-only entry point: external apps cannot ask us to read the clipboard. */
class SendClipboardActivity : ShareToMacActivity() {
    override val fromClipboard = true
}

class SendFileActivity : ShareToMacActivity() {
    override val fromInternalFile = true

    companion object { const val EXTRA_UPLOAD = "fileweave.uploadToMac" }
}

class MacShareTransfer(application: Application) : AndroidViewModel(application) {
    data class Progress(val busy: Boolean = true, val completed: Int = 0, val total: Int = 0,
                        val status: Int = R.string.fw_share_connecting, val uncertain: Boolean = false,
                        val device: String? = null)

    private sealed interface Input {
        data class Document(val uri: Uri) : Input
        data class LocalFile(val path: Path) : Input
    }

    val result = MutableLiveData<String>()
    val progress = MutableLiveData(Progress())
    var started = false
        private set
    private var client: BridgeClient? = null
    private var uploads: List<Input> = emptyList()
    private var text: String? = null
    private var paths: List<Path> = emptyList()
    private var completed = 0
    private var working = false
    private var selectionVersion: Long? = null
    private var selectionFinished = false

    fun send(uris: List<Uri>, text: String?, paths: List<Path> = emptyList(), files: List<Path> = emptyList()) {
        if (started) return
        started = true
        uploads = uris.map { Input.Document(it) } + files.map { Input.LocalFile(it) }
        this.text = text
        this.paths = paths
        retry()
    }

    fun skipReceived() {
        if (working || progress.value?.uncertain != true || completed >= uploads.size) return
        completed++
        if (completed == uploads.size) completeFiles() else retry()
    }

    fun retry() {
        if (working) return
        working = true
        val context = getApplication<Application>()
        progress.value = Progress(completed = completed, total = uploads.size,
            device = BridgeConnectionService.stateLiveData.value?.macName?.removeSuffix(".local"))
        viewModelScope.launch {
            try {
                if (uploads.isEmpty() && text.isNullOrEmpty() && paths.isEmpty()) {
                    result.value = context.getString(R.string.fw_bridge_empty_clipboard)
                    return@launch
                }
                val bridge = connect(context) ?: run { failure(R.string.fw_share_reconnect); return@launch }
                when {
                    paths.isNotEmpty() -> showSelection(bridge, context)
                    uploads.isNotEmpty() -> {
                        while (completed < uploads.size) {
                            ensureActive()
                            update(R.string.fw_share_sending)
                            withContext(Dispatchers.IO) { uploadItem(bridge, uploads[completed], context) }
                            completed++
                        }
                        completeFiles()
                    }
                    else -> {
                        val message = checkNotNull(text)
                        withContext(Dispatchers.IO) {
                            bridge.sendClipboard(message)
                            runCatching { BridgeHistoryStore.add(context, BridgeHistoryStore.Entry.clipboard(outgoing = true, text = message)) }
                        }
                        result.value = context.getString(R.string.fw_bridge_clipboard_sent)
                    }
                }
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                when (error) {
                    is UnknownUpload -> failure(R.string.fw_share_result_unknown, uncertain = true)
                    is SourceUnavailable -> failure(R.string.fw_share_source_unavailable)
                    else -> failure(R.string.fw_bridge_failure)
                }
            } finally {
                client?.close(); client = null
                working = false
            }
        }
    }

    private suspend fun connect(context: Application): BridgeClient? {
        repeat(4) { attempt ->
            if (attempt > 0) delay(1500)
            val config = BridgeStore.read(context) ?: return null
            val bridge = BridgeClient(config).also { client = it }
            try {
                val name = withContext(Dispatchers.IO) { bridge.sharedMacName() }
                progress.value = progress.value?.copy(device = name.removeSuffix(".local"))
                return bridge
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                bridge.close()
            }
        }
        return null
    }

    private suspend fun showSelection(bridge: BridgeClient, context: Application) {
        update(R.string.fw_share_opening)
        val shares = me.zhanghai.android.files.folderbridge.PairedShares
        selectionVersion = shares.select(paths)
        shares.ensureStarted(context)
        val id = withContext(Dispatchers.IO) { bridge.highlightSelection() }
        if (id != null) repeat(12) {
            delay(600)
            val shown = try { withContext(Dispatchers.IO) { bridge.highlightShown(id) } }
            catch (error: Exception) {
                if (error is CancellationException) throw error
                false
            }
            if (shown) {
                selectionFinished = true
                result.value = context.resources.getQuantityString(R.plurals.fw_share_shown_count, paths.size, paths.size)
                return
            }
        }
        selectionFinished = true
        result.value = context.getString(R.string.fw_share_notified)
    }

    private fun update(label: Int) {
        progress.value = progress.value?.copy(completed = completed, status = label)
    }

    private fun failure(label: Int, uncertain: Boolean = false) {
        if (uploads.isEmpty() && paths.isEmpty()) { result.value = getApplication<Application>().getString(label); return }
        progress.value = progress.value?.copy(busy = false, completed = completed, status = label, uncertain = uncertain)
    }

    private fun completeFiles() {
        val context = getApplication<Application>()
        result.value = context.resources.getQuantityString(R.plurals.fw_share_saved_count, uploads.size, uploads.size)
    }

    private class SourceUnavailable : java.io.IOException()
    private class UnknownUpload : java.io.IOException()

    private fun uploadItem(bridge: BridgeClient, item: Input, context: Application) {
        val (name, stream) = try {
            when (item) {
                is Input.Document -> {
                    val uri = item.uri
                    val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "received-file"
                    name to (context.contentResolver.openInputStream(uri) ?: throw SourceUnavailable())
                }
                is Input.LocalFile -> item.path.fileName.toString() to item.path.newInputStream()
            }
        } catch (_: Exception) { throw SourceUnavailable() }
        try {
            try { upload(bridge, name, stream) }
            catch (error: BridgeHttpException) {
                if (error.status == 401 || error.status == 403 || error.status == 404) throw error
                throw UnknownUpload()
            } catch (error: java.io.IOException) { throw UnknownUpload() }
        } finally { runCatching { stream.close() } }
    }

    private fun upload(bridge: BridgeClient, name: String, input: java.io.InputStream) {
        var size = 0L
        val counting = object : java.io.FilterInputStream(input) {
            override fun read(): Int = input.read().also { if (it >= 0) size++ }
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int =
                input.read(bytes, offset, length).also { if (it > 0) size += it }
        }
        bridge.upload(name, counting)
        runCatching { BridgeHistoryStore.add(getApplication(), BridgeHistoryStore.Entry.file(outgoing = true, name = name, size = size)) }
    }

    override fun onCleared() {
        client?.close()
        if (!selectionFinished) selectionVersion?.let { me.zhanghai.android.files.folderbridge.PairedShares.clearSelection(it) }
    }
}
