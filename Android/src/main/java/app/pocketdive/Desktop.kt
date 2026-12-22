// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.content.Context
import android.graphics.*
import android.view.*
import kotlin.math.max
import kotlin.math.min

// No session reference. All gestures affect only this canvas.
internal class Desktop(context: Context) : View(context) {
    private var image: Bitmap? = null
    private val destination = RectF()
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private var zoom = 1f
    private var dx = 0f
    private var dy = 0f
    private val fit get() = image?.let {
        min(width.toFloat() / it.width, height.toFloat() / it.height)
    } ?: 1f

    init {
        setBackgroundColor(Color.BLACK)
        contentDescription = "Desktop. Pinch to zoom, drag to pan, double tap to fill or reset."
    }

    fun show(bitmap: Bitmap) {
        val previous = image
        image = bitmap
        if (previous == null || previous.width != bitmap.width || previous.height != bitmap.height) reset()
        else invalidate()
    }

    fun reset() {
        zoom = 1f
        dx = 0f
        dy = 0f
        invalidate()
    }

    fun zoomBy(factor: Float) = scaleTo(zoom * factor, width / 2f, height / 2f)

    private fun scaleTo(target: Float, x: Float, y: Float) {
        val next = target.coerceIn(1f, 6f)
        val ratio = next / zoom
        dx = dx * ratio + (x - width / 2f) * (1 - ratio)
        dy = dy * ratio + (y - height / 2f) * (1 - ratio)
        zoom = next
        constrain()
    }

    private fun constrain() {
        val frame = image ?: return
        val boundX = max(0f, (frame.width * fit * zoom - width) / 2)
        val boundY = max(0f, (frame.height * fit * zoom - height) / 2)
        dx = dx.coerceIn(-boundX, boundX)
        dy = dy.coerceIn(-boundY, boundY)
        invalidate()
    }

    private val pinch = ScaleGestureDetector(context, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        override fun onScale(detector: ScaleGestureDetector): Boolean {
            scaleTo(zoom * detector.scaleFactor, detector.focusX, detector.focusY)
            return true
        }
    }).apply { isQuickScaleEnabled = false }

    private val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: MotionEvent) = true
        override fun onDoubleTap(e: MotionEvent): Boolean {
            val frame = image ?: return true
            val fill = max(width.toFloat() / frame.width, height.toFloat() / frame.height) / fit
            scaleTo(if (zoom > 1f) 1f else if (fill < 1.05f) 2f else fill, e.x, e.y)
            return true
        }

        override fun onScroll(e: MotionEvent?, current: MotionEvent, x: Float, y: Float): Boolean {
            if (!pinch.isInProgress) {
                dx -= x
                dy -= y
                constrain()
            }
            return true
        }
    })

    // A single tap deliberately has no action.
    @android.annotation.SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        pinch.onTouchEvent(event)
        gestures.onTouchEvent(event)
        return true
    }

    override fun onDraw(canvas: Canvas) {
        val frame = image ?: return
        val x = frame.width * fit * zoom / 2
        val y = frame.height * fit * zoom / 2
        val cx = width / 2f + dx.coerceIn(-max(0f, x - width / 2f), max(0f, x - width / 2f))
        val cy = height / 2f + dy.coerceIn(-max(0f, y - height / 2f), max(0f, y - height / 2f))
        destination.set(cx - x, cy - y, cx + x, cy + y)
        canvas.drawBitmap(frame, null, destination, paint)
    }
}
