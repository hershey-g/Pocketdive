// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import java.lang.ref.WeakReference
import java.util.UUID

// Main-thread bridge. The main viewer owns the connection and control grant.
internal class SideWindow(private val owner: Activity, private val onClosed: (userRequested: Boolean) -> Unit) {
    private val handler = Handler(Looper.getMainLooper())
    private var launchId: String? = null
    private var activity: SideWindowActivity? = null
    private val timeout = Runnable { unavailable() }

    val active: Boolean get() = launchId != null
    val hasFocus: Boolean get() = activity?.canReceiveInput == true
    val hasFrame: Boolean get() = activity?.hasFrame == true
    var onStateChanged: () -> Unit = {}
    var onControl: () -> Unit = {}
    var viewport = Desktop.Viewport()
    var onViewportChanged: () -> Unit = {}
    private var buttonLabel = "Control"
    private var controlAvailable = false
    private var controlActive = false
    private var pointer: ((DesktopPointer) -> Unit)? = null

    fun open(): Boolean {
        if (active) return true
        if (owner.isFinishing || owner.isDestroyed || current?.get() != null ||
            !owner.packageManager.hasSystemFeature(PackageManager.FEATURE_FREEFORM_WINDOW_MANAGEMENT)) return false

        val id = UUID.randomUUID().toString()
        val intent = Intent(owner, SideWindowActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK or
                Intent.FLAG_ACTIVITY_LAUNCH_ADJACENT or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
            putExtra(EXTRA_LAUNCH_ID, id)
        }
        current = WeakReference(this)
        launchId = id
        try {
            owner.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            clear()
            return false
        } catch (_: SecurityException) {
            clear()
            return false
        }
        handler.postDelayed(timeout, 4_000)
        return true
    }

    fun show(bitmap: Bitmap) {
        val window = activity ?: return
        val first = !window.hasFrame
        window.show(bitmap)
        if (first) onStateChanged()
    }

    fun clearFrame() {
        activity?.clearFrame()
    }

    fun updateControl(label: String, enabled: Boolean, active: Boolean, sender: ((DesktopPointer) -> Unit)?) {
        buttonLabel = label
        controlAvailable = enabled
        controlActive = active
        pointer = sender
        updateWindowControl()
    }

    internal fun updateWindowControl() {
        activity?.updateControl(buttonLabel, controlAvailable, controlActive, pointer)
    }

    fun close(userRequested: Boolean = false) {
        if (!active) return
        val window = activity
        clear()
        window?.closeWindow()
        onClosed(userRequested)
    }

    private fun clear() {
        if (current?.get() === this) current = null
        handler.removeCallbacks(timeout)
        activity = null
        launchId = null
    }

    private fun unavailable() {
        Toast.makeText(owner.applicationContext,
            "A separate window couldn’t open here. Use the display in the main window.",
            Toast.LENGTH_LONG).show()
        close()
    }

    private fun attach(window: SideWindowActivity): Boolean {
        if (activity != null || owner.isFinishing || owner.isDestroyed) return false
        if (window.taskId == owner.taskId || !window.isInMultiWindowMode) {
            unavailable()
            return false
        }
        activity = window
        handler.removeCallbacks(timeout)
        return true
    }

    internal fun detached(window: SideWindowActivity) {
        if (activity === window) close(userRequested = window.isFinishing)
    }

    companion object {
        private const val EXTRA_LAUNCH_ID = "app.pocketdive.SIDE_WINDOW_LAUNCH_ID"
        private var current: WeakReference<SideWindow>? = null

        internal fun attach(window: SideWindowActivity): SideWindow? {
            val controller = current?.get() ?: return null
            val id = window.intent.getStringExtra(EXTRA_LAUNCH_ID) ?: return null
            return controller.takeIf { id == it.launchId && it.attach(window) }
        }
    }
}

class SideWindowActivity : Activity() {
    private var controller: SideWindow? = null
    private var desktop: Desktop? = null
    private var placeholder: TextView? = null
    private var control: Button? = null
    private var resumed = false
    private var topResumed = false
    internal val hasFrame get() = desktop?.visibility == View.VISIBLE
    internal val canReceiveInput get() = resumed && topResumed && hasWindowFocus() &&
        window.decorView.windowVisibility == View.VISIBLE && !isFinishing

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE or WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        window.setBackgroundDrawableResource(android.R.color.black)
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false)
    }

    override fun onStart() {
        super.onStart()
        if (isFinishing) return
        controller = SideWindow.attach(this)
        if (controller == null) {
            closeWindow()
            return
        }
        render()
        controller?.updateWindowControl()
    }

    private fun render() {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.BLACK)
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                WindowInsetsCompat.Type.displayCutout())
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            insets
        }
        val canvas = Desktop(this).apply {
            visibility = View.INVISIBLE
            contentDescription = "Second display. Pinch or scroll to zoom."
        }
        controller?.let { window ->
            canvas.restoreViewport(window.viewport)
            canvas.onViewportChanged = { next ->
                window.viewport = next
                window.onViewportChanged()
            }
        }
        desktop = canvas
        val body = FrameLayout(this).apply { addView(canvas, MATCH_PARENT, MATCH_PARENT) }
        val waiting = TextView(this).apply {
            text = "Waiting for the display…"
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        }
        placeholder = waiting
        body.addView(waiting, MATCH_PARENT, MATCH_PARENT)
        root.addView(body, LinearLayout.LayoutParams(MATCH_PARENT, 0, 1f))
        val controls = LinearLayout(this).apply {
            gravity = Gravity.END
            addView(Button(context).apply {
                text = "Fit"
                setOnClickListener { canvas.reset() }
            })
            val controlButton = Button(context).apply {
                isAllCaps = false
                setOnClickListener { controller?.onControl?.invoke() }
            }
            control = controlButton
            addView(controlButton)
            addView(Button(context).apply {
                text = "Close window"
                setOnClickListener { controller?.close(userRequested = true) }
            })
        }
        root.addView(controls, MATCH_PARENT, WRAP_CONTENT)
        root.addView(TrackpadControls(this, canvas) { label, action ->
            Button(this).apply {
                text = label
                isAllCaps = false
                setOnClickListener { action() }
            }
        }, MATCH_PARENT, WRAP_CONTENT)
        setContentView(root)
    }

    internal fun show(bitmap: Bitmap) {
        desktop?.show(bitmap)
        desktop?.visibility = View.VISIBLE
        placeholder?.visibility = View.GONE
    }

    internal fun clearFrame() {
        desktop?.onPointer = null
        desktop?.visibility = View.INVISIBLE
        placeholder?.visibility = View.VISIBLE
    }

    internal fun updateControl(label: String, enabled: Boolean, active: Boolean, sender: ((DesktopPointer) -> Unit)?) {
        desktop?.onPointer = sender
        control?.apply {
            text = label
            isEnabled = enabled
            isSelected = active
        }
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        controller?.onStateChanged?.invoke()
    }

    override fun onPause() {
        resumed = false
        controller?.onStateChanged?.invoke()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        controller?.onStateChanged?.invoke()
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        topResumed = isTopResumedActivity
        controller?.onStateChanged?.invoke()
    }

    internal fun closeWindow() {
        controller = null
        desktop = null
        placeholder = null
        control = null
        setContentView(FrameLayout(this))
        if (isFinishing) return
        if (isTaskRoot) finishAndRemoveTask() else finish()
    }

    override fun onMultiWindowModeChanged(inMultiWindowMode: Boolean, newConfig: Configuration) {
        super.onMultiWindowModeChanged(inMultiWindowMode, newConfig)
        if (!inMultiWindowMode) controller?.close()
    }

    override fun onStop() {
        controller?.detached(this)
        super.onStop()
    }

    override fun onDestroy() {
        controller?.detached(this)
        super.onDestroy()
    }
}
