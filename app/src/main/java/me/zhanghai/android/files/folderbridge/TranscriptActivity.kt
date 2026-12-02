package me.zhanghai.android.files.folderbridge

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import me.zhanghai.android.files.design.*
import android.os.Bundle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import me.zhanghai.android.files.R
import me.zhanghai.android.files.features.FeatureActivity

class TranscriptActivity : FeatureActivity() {
    private var selected by mutableStateOf<SavedTranscript?>(null)
    private var entries by mutableStateOf<List<SavedTranscript>?>(null)
    private val directKey get() = intent.getStringExtra(EXTRA_TRANSCRIPT)

    private fun goBack() {
        if (directKey != null || selected == null) finish() else selected = null
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
        composeScreen {
            BackHandler(selected != null) { goBack() }
            val current = selected
            FeaturePage(current?.path ?: getString(R.string.fw_transcripts), ::goBack, busy = entries == null && current == null) {
                if (current != null) item { SelectionContainer { Text(current.text, Modifier.padding(24.dp), style = MaterialTheme.typography.bodyLarge) } }
                else if (entries?.isEmpty() == true) item { EmptyContent(getString(R.string.fw_transcripts_empty), getString(R.string.fw_redesign_transcript_hint), R.drawable.text_file_icon_white_24dp) }
                else items(entries.orEmpty(), key = { it.key }) { entry ->
                    ContentRow(entry.path.substringAfterLast('/'), entry.path, R.drawable.text_file_icon_white_24dp, onClick = { selected = entry })
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        lifecycleScope.launch {
            val key = directKey
            if (key == null) {
                entries = withContext(Dispatchers.IO) { TranscriptStore.list(this@TranscriptActivity) }
            } else {
                selected = withContext(Dispatchers.IO) { TranscriptStore.read(this@TranscriptActivity, key) }
                if (selected == null) finish()
            }
        }
    }

    companion object { const val EXTRA_TRANSCRIPT = "transcriptKey" }
}
