// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.graphics.*
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import java.io.File

// Render only empty onboarding and the offline sample in an isolated test app.
internal class Listing(private val activity: Activity) {
    private fun save(bitmap: Bitmap, name: String) {
        File(activity.filesDir, "$name.png").outputStream().use {
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    }

    fun screen(name: String) {
        check(Vault(activity).load().isEmpty())
        val view = activity.findViewById<android.view.ViewGroup>(android.R.id.content)
        val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        view.draw(Canvas(bitmap))
        save(bitmap, name)
    }

    fun gestures() {
        val root = activity.findViewById<ViewGroup>(android.R.id.content)
        val desktop = root.findViewWithTag<View>("offline-sample")
        check(desktop is Desktop)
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
        screen("zoom")
        dispatch(600, MotionEvent.ACTION_DOWN, x)
        dispatch(680, MotionEvent.ACTION_MOVE, x + desktop.width * 0.21f)
        dispatch(700, MotionEvent.ACTION_UP, x + desktop.width * 0.21f)
        check(!zoomed.sameAs(render())) { "Drag did not pan the sample" }
    }

    fun branding() {
        val icon = Bitmap.createBitmap(512, 512, Bitmap.Config.ARGB_8888)
        val mark = requireNotNull(activity.getDrawable(R.drawable.mark))
        mark.setBounds(0, 0, 512, 512)
        mark.draw(Canvas(icon))
        save(icon, "icon")
        val banner = Bitmap.createBitmap(1024, 500, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(banner)
        canvas.drawColor(Color.rgb(16, 25, 32))
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        canvas.drawBitmap(icon, null, Rect(64, 95, 174, 205), paint)
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.color = Color.WHITE
        paint.textSize = 64f
        canvas.drawText("Pocketdive", 76f, 274f, paint)
        paint.typeface = Typeface.DEFAULT
        paint.color = Color.rgb(105, 231, 200)
        paint.textSize = 29f
        canvas.drawText("Your desktop, up close.", 79f, 334f, paint)
        canvas.drawBitmap(sampleDesktop(both = false), null, Rect(464, 100, 944, 400), paint)
        save(banner, "feature")
    }
}
