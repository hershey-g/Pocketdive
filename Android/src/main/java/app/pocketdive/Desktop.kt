// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.content.Context
import android.graphics.*
import android.view.*
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

internal data class PointerPoint(val x: Float, val y: Float)
internal sealed interface DesktopPointer {
    data class Click(val point: PointerPoint) : DesktopPointer
    data class Drag(val from: PointerPoint, val to: PointerPoint) : DesktopPointer
    data class Scroll(val point: PointerPoint, val horizontal: Float, val vertical: Float) : DesktopPointer
}

// The canvas emits completed gestures. Session authorization is handled by the viewer.
internal class Desktop(context: Context) : View(context) {
    data class Viewport(
        val zoom: Float = 1f,
        val panX: Float = 0f,
        val panY: Float = 0f,
        val previousZoom: Float = 1f,
        val previousPanX: Float = 0f,
        val previousPanY: Float = 0f,
        val workspaceX: Float = 0f,
        val workspaceY: Float = 0f,
    ) {
        fun fitted() = if (zoom == 1f) this else
            copy(zoom = 1f, panX = 0f, panY = 0f, previousZoom = zoom,
                previousPanX = panX, previousPanY = panY)

        fun previous() = copy(zoom = previousZoom, panX = previousPanX, panY = previousPanY)

        fun isFitted(cinema: Boolean, frameWidth: Int, frameHeight: Int,
                     windowWidth: Int, windowHeight: Int): Boolean =
            zoom == 1f && (!cinema || frameWidth.toLong() * windowHeight == frameHeight.toLong() * windowWidth)
    }

    var onRevealControls: (() -> Unit)? = null
    var onSwitchScreen: ((direction: Int) -> Unit)? = null
    var onViewportChanged: ((Viewport) -> Unit)? = null

    var onPointer: ((DesktopPointer) -> Unit)? = null
        set(next) {
            if (field === next) return
            field = next
            remoteDown = null
            movingWorkspace = false
            swipeAllowed = false
            contentDescription = if (next == null) navigationHint else
                "Remote control active. Tap to click, drag to move, or scroll."
        }

    private data class RemoteDown(val x: Float, val y: Float, val bounds: RectF, val point: PointerPoint)
    private var remoteDown: RemoteDown? = null
    private var remoteDragged = false
    private var remoteSequence = false
    private val navigationHint = "Desktop. Tap to show controls. Scroll or pinch to zoom. " +
        "Double tap to fit or restore zoom. Swipe sideways to switch screens when fitted."

    var viewport = Viewport()
        private set
    private var image: Bitmap? = null
    private val destination = RectF()
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private var cinema = false
    private var downX = 0f
    private var downY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var movingWorkspace = false
    private var swipeAllowed = false

    init {
        setBackgroundColor(Color.BLACK)
        isClickable = true
        isFocusable = true
        contentDescription = navigationHint
    }

    private fun baseScale(frame: Bitmap): Float {
        val horizontal = width.toFloat() / frame.width
        val vertical = height.toFloat() / frame.height
        return if (cinema) max(horizontal, vertical) else min(horizontal, vertical)
    }

    private fun isFitted(): Boolean {
        val frame = image ?: return true
        return viewport.isFitted(cinema, frame.width, frame.height, width, height)
    }

    fun show(bitmap: Bitmap) {
        image = bitmap
        invalidate()
    }

    fun setCinema(enabled: Boolean) {
        if (cinema == enabled) return
        cinema = enabled
        invalidate()
    }

    fun restoreViewport(saved: Viewport) {
        viewport = saved
        invalidate()
    }

    fun reset() = update(viewport.fitted().copy(workspaceX = 0f, workspaceY = 0f))

    fun zoomBy(factor: Float) = scaleTo(viewport.zoom * factor, width / 2f, height / 2f)

    private fun update(next: Viewport) {
        if (next == viewport) return
        viewport = next
        invalidate()
        onViewportChanged?.invoke(next)
    }

    private fun scaleTo(target: Float, x: Float, y: Float) {
        if (image == null || width == 0 || height == 0) return
        val current = viewport
        val next = target.coerceIn(1f, 6f)
        if (next == current.zoom) return
        if (next == 1f) {
            update(current.fitted())
            return
        }
        val ratio = next / current.zoom
        val anchorX = x / width - .5f - current.workspaceX
        val anchorY = y / height - .5f - current.workspaceY
        update(clamp(current.copy(zoom = next, panX = current.panX * ratio + anchorX * (1 - ratio),
            panY = current.panY * ratio + anchorY * (1 - ratio))))
    }

    private fun clamp(state: Viewport): Viewport {
        val frame = image ?: return state
        if (width == 0 || height == 0) return state
        val scale = baseScale(frame) * state.zoom
        val limitX = max(0f, (frame.width * scale / width - 1f) / 2)
        val limitY = max(0f, (frame.height * scale / height - 1f) / 2)
        val x = state.panX.coerceIn(-limitX, limitX)
        val y = state.panY.coerceIn(-limitY, limitY)
        return if (x == state.panX && y == state.panY) state else state.copy(panX = x, panY = y)
    }

    private val pinch = ScaleGestureDetector(context, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        override fun onScale(detector: ScaleGestureDetector): Boolean {
            scaleTo(viewport.zoom * detector.scaleFactor, detector.focusX, detector.focusY)
            return true
        }
    }).apply { isQuickScaleEnabled = false }

    private val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: MotionEvent) = true

        override fun onSingleTapConfirmed(e: MotionEvent) = performClick()

        override fun onDoubleTap(e: MotionEvent): Boolean {
            swipeAllowed = false
            val frame = image ?: return true
            if (viewport.zoom > 1f) update(viewport.fitted())
            else if (viewport.previousZoom > 1f) update(clamp(viewport.previous()))
            else {
                val fit = baseScale(frame)
                if (fit > 0f) {
                    val fill = max(width.toFloat() / frame.width, height.toFloat() / frame.height) / fit
                    scaleTo(if (fill < 1.05f) 2f else fill, e.x, e.y)
                }
            }
            return true
        }

        override fun onLongPress(e: MotionEvent) {
            swipeAllowed = false
            movingWorkspace = true
        }

        override fun onScroll(e: MotionEvent?, current: MotionEvent, x: Float, y: Float): Boolean {
            if (!pinch.isInProgress && !movingWorkspace && current.pointerCount == 1 &&
                !isFitted() && width > 0 && height > 0) {
                val state = clamp(viewport)
                update(clamp(state.copy(panX = state.panX - x / width, panY = state.panY - y / height)))
            }
            return true
        }
    })

    override fun performClick(): Boolean {
        super.performClick()
        onRevealControls?.invoke()
        return true
    }

    private fun remoteTouch(event: MotionEvent): Boolean {
        val sender = onPointer
        // Touch-style XR clicks can arrive without a mouse button state.
        val primaryPointer = event.buttonState == 0 || event.buttonState == MotionEvent.BUTTON_PRIMARY
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                remoteSequence = true
                remoteDragged = false
                remoteDown = if (sender != null && primaryPointer && frameRect(destination)) {
                    pointerPoint(destination.left, destination.top, destination.width(), destination.height(),
                        event.x, event.y)?.let { RemoteDown(event.x, event.y, RectF(destination), it) }
                } else null
                parent?.requestDisallowInterceptTouchEvent(true)
            }
            MotionEvent.ACTION_POINTER_DOWN -> remoteDown = null
            MotionEvent.ACTION_MOVE -> {
                if (!primaryPointer) remoteDown = null
                val down = remoteDown
                if (down != null && (abs(event.x - down.x) > slop || abs(event.y - down.y) > slop)) {
                    remoteDragged = true
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val down = remoteDown
                remoteDown = null
                remoteSequence = false
                parent?.requestDisallowInterceptTouchEvent(false)
                if (event.actionMasked == MotionEvent.ACTION_UP && primaryPointer && sender != null && down != null &&
                    frameRect(destination) && destination == down.bounds) {
                    val end = pointerPoint(destination.left, destination.top, destination.width(), destination.height(),
                        event.x, event.y)
                    if (end != null) {
                        val dragged = remoteDragged || abs(event.x - down.x) > slop || abs(event.y - down.y) > slop
                        if (!dragged) sender(DesktopPointer.Click(end))
                        else if (end != down.point) sender(DesktopPointer.Drag(down.point, end))
                    }
                }
            }
        }
        return true
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (onPointer != null || remoteSequence && event.actionMasked != MotionEvent.ACTION_DOWN) {
            return remoteTouch(event)
        }
        remoteSequence = false
        val action = event.actionMasked
        if (action == MotionEvent.ACTION_DOWN) {
            downX = event.x
            downY = event.y
            lastX = downX
            lastY = downY
            swipeAllowed = isFitted()
            movingWorkspace = false
            parent?.requestDisallowInterceptTouchEvent(true)
        } else if (action == MotionEvent.ACTION_POINTER_DOWN) {
            swipeAllowed = false
            movingWorkspace = false
        }
        pinch.onTouchEvent(event)
        gestures.onTouchEvent(event)
        if (action == MotionEvent.ACTION_MOVE && movingWorkspace && width > 0 && height > 0) {
            update(viewport.copy(
                workspaceX = (viewport.workspaceX + (event.x - lastX) / width).coerceIn(-.25f, .25f),
                workspaceY = (viewport.workspaceY + (event.y - lastY) / height).coerceIn(-.25f, .25f),
            ))
        }
        lastX = event.x
        lastY = event.y
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            val x = event.x - downX
            val y = event.y - downY
            if (action == MotionEvent.ACTION_UP && swipeAllowed && isFitted() && abs(x) > slop * 4 &&
                abs(x) > abs(y) * 1.5f) onSwitchScreen?.invoke(if (x < 0) 1 else -1)
            swipeAllowed = false
            movingWorkspace = false
            parent?.requestDisallowInterceptTouchEvent(false)
        }
        return true
    }

    override fun onGenericMotionEvent(event: MotionEvent): Boolean {
        if (remoteSequence && event.actionMasked == MotionEvent.ACTION_BUTTON_PRESS &&
            event.actionButton != MotionEvent.BUTTON_PRIMARY) {
            remoteDown = null
        }
        if (event.actionMasked == MotionEvent.ACTION_SCROLL) {
            val scroll = event.getAxisValue(MotionEvent.AXIS_VSCROLL)
            val sender = onPointer
            if (sender != null) {
                val horizontal = event.getAxisValue(MotionEvent.AXIS_HSCROLL)
                if ((scroll != 0f || horizontal != 0f) && frameRect(destination)) {
                    pointerPoint(destination.left, destination.top, destination.width(), destination.height(),
                        event.x, event.y)?.let { sender(DesktopPointer.Scroll(it, horizontal, scroll)) }
                }
                return true
            }
            if (scroll != 0f) {
                scaleTo(viewport.zoom * 1.18f.pow(scroll), event.x, event.y)
                return true
            }
        }
        return super.onGenericMotionEvent(event)
    }

    private fun frameRect(rect: RectF): Boolean {
        val frame = image ?: return false
        if (width <= 0 || height <= 0) return false
        val state = clamp(viewport)
        val scale = baseScale(frame) * state.zoom
        val x = frame.width * scale / 2
        val y = frame.height * scale / 2
        val cx = width * (.5f + state.panX + state.workspaceX)
        val cy = height * (.5f + state.panY + state.workspaceY)
        rect.set(cx - x, cy - y, cx + x, cy + y)
        return true
    }

    override fun onDraw(canvas: Canvas) {
        val frame = image ?: return
        if (frameRect(destination)) canvas.drawBitmap(frame, null, destination, paint)
    }
}

internal fun pointerPoint(left: Float, top: Float, width: Float, height: Float, x: Float, y: Float): PointerPoint? {
    if (width <= 0 || height <= 0) return null
    val u = (x - left) / width
    val v = (y - top) / height
    return if (u >= 0f && u < 1f && v >= 0f && v < 1f) PointerPoint(u, v) else null
}
