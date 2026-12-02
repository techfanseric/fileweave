package me.zhanghai.android.files.diagnostics

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Bundle
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import androidx.viewpager2.widget.ViewPager2
import java.io.File
import java8.nio.file.Paths
import me.zhanghai.android.files.R
import me.zhanghai.android.files.viewer.image.ImageViewerActivity

/** Generated cache photos only: real touch dispatch through both image renderers and ViewPager2. */
class ImageViewerInstrumentation : Instrumentation() {
    override fun onCreate(arguments: Bundle?) { super.onCreate(arguments); start() }
    override fun onStart() {
        val directory = File(checkNotNull(targetContext.externalCacheDir), "photo-gesture-qa").apply { mkdirs() }
        var activity: Activity? = null
        var success = false
        val result = Bundle()
        try {
            for ((name, height) in listOf("01.png" to 300, "02.png" to 2400, "03.png" to 300)) {
                val bitmap = Bitmap.createBitmap(300, height, Bitmap.Config.ARGB_8888)
                bitmap.eraseColor(Color.rgb(40, 100, 160))
                File(directory, name).outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
                bitmap.recycle()
            }
            File(directory, "not-a-photo.txt").writeText("Not a photo")
            val path = Paths.get(File(directory, "01.png").absolutePath)
            activity = startActivitySync(Intent(targetContext, ImageViewerActivity::class.java).apply {
                ImageViewerActivity.putExtras(this, listOf(path), 0, loadSiblings = true)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            })
            val screen = checkNotNull(activity)
            var viewPager: ViewPager2? = null
            await {
                // View binding's camel-case XML IDs are retained in R.
                viewPager = screen.findViewById(R.id.viewPager)
                viewPager?.adapter?.itemCount == 3 && screen.hasWindowFocus()
            }
            val pages = checkNotNull(viewPager)
            val input = screen.findViewById<View>(R.id.gestures)
            val bar = screen.findViewById<View>(R.id.appBarLayout)
            await { bar.visibility != View.VISIBLE }
            Thread.sleep(500)
            // Tap outside the square photo, in the full-screen PhotoView letterbox.
            touch(input, .5f, .85f)
            await { bar.visibility == View.VISIBLE }
            touch(input, .5f, .85f)
            await { bar.visibility != View.VISIBLE }
            swipe(input, .85f, .15f)
            await { pages.currentItem == 1 && pages.scrollState == ViewPager2.SCROLL_STATE_IDLE }
            await {
                val recycler = pages.getChildAt(0) as androidx.recyclerview.widget.RecyclerView
                recycler.findViewHolderForAdapterPosition(1)?.itemView
                    ?.findViewById<View>(R.id.largeImage)?.visibility == View.VISIBLE
            }
            Thread.sleep(500)
            checkOnMain { bar.visibility != View.VISIBLE }
            swipe(input, .85f, .15f)
            await { pages.currentItem == 2 && pages.scrollState == ViewPager2.SCROLL_STATE_IDLE }
            swipe(input, .15f, .85f)
            await { pages.currentItem == 1 && pages.scrollState == ViewPager2.SCROLL_STATE_IDLE }
            touch(input, .5f, .5f)
            await { bar.visibility == View.VISIBLE }
            touch(input, .5f, .5f)
            await { bar.visibility != View.VISIBLE }
            // Check the intermediate drag frame, not just the final navigation result.
            previewDrag(input, .3f, .46f) {
                check(pages.translationY > 0)
                check(screen.findViewById<View>(R.id.appBarLayout).alpha < 1f)
                check((screen.findViewById<View>(R.id.gestures).parent as View).background.alpha < 255)
            }
            await { pages.translationY == 0f && pages.alpha == 1f }
            previewDrag(input, .7f, .54f) {
                val drawer = screen.findViewById<View>(R.id.propertySheet)
                check(drawer.visibility == View.VISIBLE && drawer.translationY > 0f && drawer.translationY < drawer.height)
            }
            await { screen.findViewById<View>(R.id.propertySheet).visibility == View.GONE }
            verticalSwipe(input, .8f, .2f)
            val drawer = screen.findViewById<View>(R.id.propertySheet)
            await { drawer.visibility == View.VISIBLE && drawer.translationY < 1f }
            runOnMainSync { screen.findViewById<View>(R.id.propertyScrim).performClick() }
            await { drawer.visibility == View.GONE }
            verticalSwipe(input, .2f, .8f)
            await { screen.isFinishing || screen.isDestroyed }
            result.putString("stream", "PASS: sibling discovery excludes text; initial immersive; blank-area tap toggles; swipe forward/back through normal and large photos; swipe does not reveal UI; up opens properties sheet; down closes viewer.\n")
            success = true
        } catch (failure: Throwable) {
            result.putString("stream", "FAILED: ${failure.stackTraceToString()}\n")
        } finally {
            runOnMainSync {
                activity?.finish()
            }
            directory.deleteRecursively()
        }
        finish(if (success) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }
    private fun checkOnMain(check: () -> Boolean) { runOnMainSync { check(check()) } }
    private fun await(check: () -> Boolean) {
        val end = SystemClock.elapsedRealtime() + 12_000
        while (SystemClock.elapsedRealtime() < end) {
            var ok = false
            runOnMainSync { ok = check() }
            if (ok) return
            SystemClock.sleep(100)
        }
        error("Photo viewer condition timed out")
    }
    private fun touch(view: View, x: Float, y: Float) {
        val now = SystemClock.uptimeMillis()
        runOnMainSync { send(view, now, now, MotionEvent.ACTION_DOWN, x, y) }
        SystemClock.sleep(60)
        runOnMainSync { send(view, now, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, x, y) }
        SystemClock.sleep(450)
    }
    private fun previewDrag(view: View, from: Float, to: Float, verify: () -> Unit) {
        val now = SystemClock.uptimeMillis()
        runOnMainSync { send(view, now, now, MotionEvent.ACTION_DOWN, .5f, from) }
        SystemClock.sleep(100)
        runOnMainSync { send(view, now, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE, .5f, to) }
        SystemClock.sleep(100)
        var failure: Throwable? = null
        runOnMainSync {
            try { verify() } catch (error: Throwable) { failure = error }
            send(view, now, SystemClock.uptimeMillis(), MotionEvent.ACTION_CANCEL, .5f, to)
        }
        failure?.let { throw it }
        SystemClock.sleep(300)
    }
    private fun swipe(view: View, from: Float, to: Float) = gesture(view, from, .5f, to, .5f)
    private fun verticalSwipe(view: View, from: Float, to: Float) = gesture(view, .5f, from, .5f, to)
    private fun gesture(view: View, x0: Float, y0: Float, x1: Float, y1: Float) {
        val now = SystemClock.uptimeMillis()
        runOnMainSync { send(view, now, now, MotionEvent.ACTION_DOWN, x0, y0) }
        for (step in 1..16) {
            SystemClock.sleep(25)
            runOnMainSync { send(view, now, SystemClock.uptimeMillis(), MotionEvent.ACTION_MOVE,
                x0 + (x1 - x0) * step / 16, y0 + (y1 - y0) * step / 16) }
        }
        runOnMainSync { send(view, now, SystemClock.uptimeMillis(), MotionEvent.ACTION_UP, x1, y1) }
        SystemClock.sleep(500)
    }
    private fun send(view: View, down: Long, time: Long, action: Int, x: Float, y: Float) {
        MotionEvent.obtain(down, time, action, view.width * x, view.height * y, 0).also {
            view.dispatchTouchEvent(it); it.recycle()
        }
    }
}
