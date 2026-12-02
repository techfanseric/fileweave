package me.zhanghai.android.files.folderbridge

import java.io.File
import java.io.ByteArrayInputStream
import java.security.MessageDigest
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class TranscriptFilesTest {
    @get:Rule val folder = TemporaryFolder()
    private val text = "Speaker 1 · Hello"
    private val content = byteArrayOf(1, 2, 3)
    private val digest = MessageDigest.getInstance("SHA-256").digest(content).joinToString("") { "%02x".format(it) }

    private fun save(files: TranscriptFiles, path: String, location: String?, hash: String?): String {
        val key = TranscriptFiles.destinationKey(path, location, hash)
        files.file(key).apply {
            parentFile!!.mkdirs()
            writeText(JSONObject().put("path", path).put("text", text).toString())
        }
        return key
    }

    @Test fun matchesOnlyExactAudioAtExactLocationAndKeepsLegacyEntries() = runBlocking {
        val files = TranscriptFiles(folder.root)
        val path = "call/a.m4a"
        val location = "/storage/emulated/0/Sounds/$path"
        val sameName = "/storage/emulated/0/Downloads/$path"
        val legacy = save(files, path, null, null)
        val stamp = { 3L to 100L }
        assertNull(files.match(location, stamp) { error("Legacy record must not read audio") })
        val key = save(files, path, location, digest)
        assertNull(files.match(sameName, stamp) { error("Unrelated recording must not read audio") })
        assertNull(files.match(location, stamp) { byteArrayOf(3, 2, 1).inputStream() })
        assertEquals(key, files.match(location, stamp) { content.inputStream() })
        assertEquals(setOf(key, legacy), files.list().map { it.key }.toSet())
        assertEquals(text, files.read(key)?.text)
        assertNull(files.read("../unrelated"))
    }

    @Test fun changingSourceOrBrokenTranscriptDoesNotMatch() = runBlocking {
        val files = TranscriptFiles(File(folder.root, "transcripts"))
        val key = save(files, "a.m4a", "/Sounds/a.m4a", digest)
        var modification = 100L
        assertNull(files.match("/Sounds/a.m4a", { 3L to modification++ }) { content.inputStream() })
        files.file(key).writeText("{}")
        assertNull(files.match("/Sounds/a.m4a", { 3L to 100L }) { content.inputStream() })
    }

    @Test fun cancellingTrackLookupClosesItsInput() = runBlocking {
        val files = TranscriptFiles(folder.root)
        val location = "/Sounds/a.m4a"
        save(files, "a.m4a", location, digest)
        var closed = false
        val job = launch {
            files.match(location, { 3L to 100L }) {
                object : ByteArrayInputStream(content) {
                    override fun read(buffer: ByteArray, off: Int, len: Int): Int {
                        this@launch.cancel()
                        return super.read(buffer, off, len)
                    }
                    override fun close() { closed = true; super.close() }
                }
            }
        }
        job.join()
        assertTrue(job.isCancelled)
        assertTrue(closed)
    }
}
