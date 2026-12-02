package me.zhanghai.android.files.viewer.image

import android.content.Context
import android.util.AttributeSet
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.widget.FrameLayout
import kotlin.math.abs

/** Observes before child interception so image zoom and horizontal paging keep their own events. */
class ImageGestureLayout(context: Context, attrs: AttributeSet?) : FrameLayout(context, attrs) {
    var canSwipe: () -> Boolean = { false }
    var onDrag: (Float) -> Unit = {}
    var onRelease: (Float, Boolean) -> Unit = { _, _ -> }
    private var startX = 0f
    private var startY = 0f
    private var eligible = false
    private var vertical = false
    private var tracker: VelocityTracker? = null
    private val slop = ViewConfiguration.get(context).scaledTouchSlop * 2

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                startX = event.x; startY = event.y
                eligible = canSwipe(); vertical = false
                tracker?.recycle()
                tracker = VelocityTracker.obtain()
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                eligible = false
                if (vertical) onRelease(0f, false)
                vertical = false
            }
        }
        tracker?.addMovement(event)
        if (event.actionMasked == MotionEvent.ACTION_MOVE && eligible && !vertical) {
            val dx = abs(event.x - startX)
            val dy = abs(event.y - startY)
            if (dx > slop && dx >= dy) eligible = false
            else if (dy > slop && dy > dx * 1.4f) {
                MotionEvent.obtain(event).also {
                    it.action = MotionEvent.ACTION_CANCEL
                    super.dispatchTouchEvent(it)
                    it.recycle()
                }
                vertical = true
            }
        }
        if (vertical) {
            val distance = event.y - startY
            when (event.actionMasked) {
                MotionEvent.ACTION_MOVE -> onDrag(distance)
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    tracker?.computeCurrentVelocity(1000)
                    val velocity = tracker?.yVelocity ?: 0f
                    val threshold = maxOf(64 * resources.displayMetrics.density, height * .12f)
                    val commit = event.actionMasked == MotionEvent.ACTION_UP &&
                        (abs(distance) >= threshold || (abs(distance) > slop * 2 &&
                            distance * velocity > 0 && abs(velocity) > 1000 * resources.displayMetrics.density))
                    onRelease(distance, commit)
                    vertical = false
                }
            }
            if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
                tracker?.recycle(); tracker = null
            }
            return true
        }
        val handled = super.dispatchTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) {
            tracker?.recycle(); tracker = null
        }
        return handled
    }

    override fun onDetachedFromWindow() {
        tracker?.recycle(); tracker = null
        super.onDetachedFromWindow()
    }
}
