// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.graphics.*
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import java.io.File

// Render only empty pairing screens and the synthetic loopback desktop.
internal class Listing(private val activity: Activity) {
    private fun save(bitmap: Bitmap, name: String) {
        File(activity.filesDir, "$name.png").outputStream().use {
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    }

    fun screen(name: String) {
        check(Vault(activity).load().all { it.ip == "127.0.0.1" && it.name == "Re-paired Test Mac" })
        val view = activity.findViewById<android.view.ViewGroup>(android.R.id.content)
        val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        view.draw(Canvas(bitmap))
        save(bitmap, name)
    }

    fun gestures() {
        val desktop = Desktop(activity).apply {
            layout(0, 0, 800, 500)
            show(testDesktop())
        }
        fun render(): Bitmap {
            val frame = Bitmap.createBitmap(desktop.width, desktop.height, Bitmap.Config.ARGB_8888)
            desktop.draw(Canvas(frame))
            return frame
        }
        val start = SystemClock.uptimeMillis()
        fun dispatch(offset: Long, action: Int, x: Float) {
            val event = MotionEvent.obtain(start, start + offset, action, x, desktop.height / 2f, 0)
            desktop.dispatchTouchEvent(event)
            event.recycle()
        }
        val x = desktop.width * 0.28f
        val original = render()
        dispatch(0, MotionEvent.ACTION_DOWN, x)
        dispatch(30, MotionEvent.ACTION_UP, x)
        check(original.sameAs(render())) { "Single tap changed the view" }
        dispatch(140, MotionEvent.ACTION_DOWN, x)
        dispatch(170, MotionEvent.ACTION_UP, x)
        val zoomed = render()
        check(!original.sameAs(zoomed)) { "Double tap did not zoom" }
        dispatch(600, MotionEvent.ACTION_DOWN, x)
        dispatch(680, MotionEvent.ACTION_MOVE, x + desktop.width * 0.21f)
        dispatch(700, MotionEvent.ACTION_UP, x + desktop.width * 0.21f)
        check(!zoomed.sameAs(render())) { "Drag did not pan the sample" }
        desktop.reset()
        val props = MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_MOUSE }
        val coords = MotionEvent.PointerCoords().apply {
            this.x = desktop.width / 2f
            y = desktop.height / 2f
            setAxisValue(MotionEvent.AXIS_VSCROLL, 2f)
        }
        val scroll = MotionEvent.obtain(start, start + 800, MotionEvent.ACTION_SCROLL,
            1, arrayOf(props), arrayOf(coords), 0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_MOUSE, 0)
        try {
            check(desktop.dispatchGenericMotionEvent(scroll))
            check(desktop.viewport.zoom > 1f) { "Puck scroll did not zoom" }
        } finally {
            scroll.recycle()
        }
        desktop.reset()
        val callback = desktop.onSwitchScreen
        var direction = 0
        try {
            desktop.onSwitchScreen = { direction = it }
            dispatch(1100, MotionEvent.ACTION_DOWN, desktop.width * .8f)
            dispatch(1180, MotionEvent.ACTION_MOVE, desktop.width * .55f)
            dispatch(1210, MotionEvent.ACTION_UP, desktop.width * .2f)
            check(direction == 1) { "Fitted swipe did not advance the display" }
        } finally {
            desktop.onSwitchScreen = callback
        }
        checkRemoteClicks(desktop)
    }

    private fun checkRemoteClicks(desktop: Desktop) {
        val events = mutableListOf<DesktopPointer>()
        desktop.onPointer = { events.add(it) }
        val props = MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_MOUSE }
        val coords = MotionEvent.PointerCoords().apply {
            x = desktop.width / 2f
            y = desktop.height / 2f
        }
        fun click(button: Int) {
            val start = SystemClock.uptimeMillis()
            fun dispatch(action: Int, buttonState: Int) {
                val event = MotionEvent.obtain(start, SystemClock.uptimeMillis(), action,
                    1, arrayOf(props), arrayOf(coords), 0, buttonState,
                    1f, 1f, 0, 0, InputDevice.SOURCE_MOUSE, 0)
                try {
                    check(desktop.dispatchTouchEvent(event))
                } finally {
                    event.recycle()
                }
            }
            dispatch(MotionEvent.ACTION_DOWN, button)
            dispatch(MotionEvent.ACTION_UP, 0)
        }
        try {
            click(MotionEvent.BUTTON_SECONDARY)
            click(MotionEvent.BUTTON_TERTIARY)
            click(MotionEvent.BUTTON_BACK)
            click(MotionEvent.BUTTON_PRIMARY or MotionEvent.BUTTON_TERTIARY)
            check(events.isEmpty()) { "Non-primary buttons triggered Mac clicks" }
            click(MotionEvent.BUTTON_PRIMARY)
            click(0)
            val expected = DesktopPointer.Click(PointerPoint(.5f, .5f))
            check(events == listOf(expected, expected)) { "Primary or touch-style click did not reach the Mac sender" }
        } finally {
            desktop.onPointer = null
        }
    }

    private fun testDesktop(): Bitmap =
        Bitmap.createBitmap(800, 500, Bitmap.Config.ARGB_8888).apply {
            val canvas = Canvas(this)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG)
            canvas.drawColor(Color.rgb(36, 64, 85))
            paint.color = Color.rgb(93, 216, 180)
            canvas.drawRoundRect(42f, 72f, 410f, 390f, 20f, 20f, paint)
            paint.color = Color.rgb(229, 172, 73)
            canvas.drawCircle(605f, 285f, 113f, paint)
        }

    fun branding() {
        val icon = Bitmap.createBitmap(512, 512, Bitmap.Config.ARGB_8888)
        val mark = requireNotNull(activity.getDrawable(R.drawable.mark))
        mark.setBounds(0, 0, 512, 512)
        mark.draw(Canvas(icon))
        save(icon, "icon")
        val banner = Bitmap.createBitmap(1024, 500, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(banner)
        canvas.drawColor(Color.rgb(14, 23, 48))
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        canvas.drawBitmap(icon, null, Rect(64, 95, 174, 205), paint)
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.color = Color.WHITE
        paint.textSize = 64f
        canvas.drawText(activity.getString(R.string.brand_wordmark), 76f, 274f, paint)
        paint.typeface = Typeface.DEFAULT
        paint.color = Color.rgb(18, 194, 176)
        paint.textSize = 29f
        canvas.drawText(activity.getString(R.string.brand_tagline), 79f, 334f, paint)
        canvas.drawBitmap(testDesktop(), null, Rect(464, 100, 944, 400), paint)
        save(banner, "feature")
    }
}
