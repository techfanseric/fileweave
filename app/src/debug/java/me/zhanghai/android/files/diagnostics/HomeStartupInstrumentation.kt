package me.zhanghai.android.files.diagnostics

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.os.Bundle
import android.os.SystemClock
import android.view.View
import androidx.media3.common.Player
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java8.nio.file.Paths
import me.zhanghai.android.files.R
import me.zhanghai.android.files.filelist.FileListActivity
import me.zhanghai.android.files.viewer.audio.AudioPlayback

/** Real launcher layout and a generated silent WAV. No user file or preference changes. */
@androidx.media3.common.util.UnstableApi
class HomeStartupInstrumentation : Instrumentation() {
    override fun onCreate(arguments: Bundle?) { super.onCreate(arguments); start() }
    override fun onStart() {
        val fixture = File(targetContext.cacheDir, "fileweave-home-startup-qa.wav")
        var activity: Activity? = null
        var success = false
        val result = Bundle()
        try {
            activity = startActivitySync(Intent(targetContext, FileListActivity::class.java)
                .setAction(Intent.ACTION_MAIN).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            await { activity.findViewById<View>(R.id.audio_host) != null && activity.hasWindowFocus() }
            val dataSize = 16_000 * 2 * 4
            val wav = ByteBuffer.allocate(44 + dataSize).order(ByteOrder.LITTLE_ENDIAN)
            wav.put("RIFF".toByteArray()).putInt(36 + dataSize).put("WAVEfmt ".toByteArray()).putInt(16)
                .putShort(1).putShort(1).putInt(16_000).putInt(32_000).putShort(2).putShort(16)
                .put("data".toByteArray()).putInt(dataSize)
            fixture.writeBytes(wav.array())
            val path = Paths.get(fixture.absolutePath)
            runOnMainSync { AudioPlayback.play(targetContext, listOf(path), path) }
            await { AudioPlayback.player?.playbackState == Player.STATE_READY && activity.findViewById<View>(R.id.audio_host).height > 0 }
            runOnMainSync {
                val position = activity.findViewById<View>(R.id.audio_position)
                val progress = activity.findViewById<View>(R.id.audio_progress)
                val duration = activity.findViewById<View>(R.id.audio_duration)
                check(position.parent === progress.parent && duration.parent === progress.parent)
                check(progress.width > 0 && position.right < progress.left && progress.right < duration.left)
                check(kotlin.math.abs((position.top + position.bottom) - (progress.top + progress.bottom)) <= 2)
                check(kotlin.math.abs((duration.top + duration.bottom) - (progress.top + progress.bottom)) <= 2)
            }
            runOnMainSync { AudioPlayback.close() }
            await { activity.findViewById<View>(R.id.audio_host).visibility == View.GONE }
            val c = activity.resources.configuration
            result.putString("stream", "Launcher + silent playback dock + single-row time/progress alignment + close: PASS (smallestWidth=${c.smallestScreenWidthDp}, orientation=${c.orientation})\n")
            success = true
        } catch (failure: Throwable) { result.putString("stream", "FAILED: ${failure.stackTraceToString()}\n") }
        finally {
            runOnMainSync { AudioPlayback.close(); activity?.finish() }
            fixture.delete()
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }
    private fun await(check: () -> Boolean) {
        val end = SystemClock.elapsedRealtime() + 12_000
        while (SystemClock.elapsedRealtime() < end) {
            var ok = false
            runOnMainSync { ok = check() }
            if (ok) return
            SystemClock.sleep(100)
        }
        error("Home/player did not become ready")
    }
}
