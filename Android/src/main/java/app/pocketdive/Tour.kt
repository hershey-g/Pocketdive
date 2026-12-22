// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.graphics.drawable.StateListDrawable
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

internal class Tour(context: Context, private val onFinish: (pair: Boolean) -> Unit) : LinearLayout(context) {
    private enum class Step(val title: String, val instruction: String) {
        INTRO("A desktop in your space", "Open your computer in a movable window. Practice here with a sample desktop."),
        MOVE("Move around the desktop", "Scroll or pinch to zoom, then drag to pan. Double tap to fit and double tap again to return to your previous zoom. Hold and drag to move the workspace inside this window."),
        MONITORS("Switch displays", "When fitted, swipe sideways or choose Main, Second or Both. On a Mac, turn on Share a second display before starting Sharing."),
        PAIR("Pair on a private network", "On your Mac, open Settings → Advanced → Use Pairhop XR or the iPhone app. Turn on Sharing and choose Pair a device. Scan its QR code, or paste the complete private R1 invitation, then verify the computer before saving."),
        VOICE("Check the microphone when you’re ready", "Once connected, choose Unmute and allow microphone access to try it. Check that Skydive is listening on your Mac, then choose Mute when you’re done."),
        READY("Ready to pair", "Keep your reusable invitation private. You can try the sample again from Home."),
    }

    private val ink = Color.rgb(12, 19, 28)
    private val card = Color.rgb(24, 37, 48)
    private val accent = Color.rgb(127, 232, 199)
    private val secondary = Color.rgb(189, 207, 219)
    private val content = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(20), dp(8), dp(20), dp(18))
    }
    private val pages = ScrollView(context).apply { addView(content) }
    private val header = LinearLayout(context).apply {
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(20), dp(10), dp(20), 0)
        addView(text("Pairhop XR", 18, accent, bold = true), LinearLayout.LayoutParams(0, -2, 1f))
        addView(button("Skip tour") { onFinish(false) })
    }
    private val title = text("", 28, Color.WHITE, bold = true)
    private val instruction = text("", 16, secondary)
    private val sample = Desktop(context)
    private val both by lazy { sampleDesktop(true) }
    private val main by lazy { sampleDesktop(false) }
    private val second by lazy { sampleSecondDesktop() }
    private var monitor = 0
    private val monitors = LinearLayout(context).apply {
        listOf("Both", "Main", "Second").forEachIndexed { index, name ->
            addView(button(name) { showMonitor(index) }, LinearLayout.LayoutParams(0, -2, 1f).apply {
                marginEnd = if (index < 2) dp(6) else 0
            })
        }
    }
    private val zoom = LinearLayout(context).apply {
        addView(button("Fit") { sample.reset() }, LinearLayout.LayoutParams(0, -2, 1f))
        addView(button("Zoom −") { sample.zoomBy(0.8f) }, LinearLayout.LayoutParams(0, -2, 1f))
        addView(button("Zoom +") { sample.zoomBy(1.25f) }, LinearLayout.LayoutParams(0, -2, 1f))
    }
    private val next = button("Next", primary = true) {
        if (step == Step.READY) onFinish(true)
        else open(Step.entries[step.ordinal + 1])
    }
    private val back = button("Back") { open(Step.entries[step.ordinal - 1]) }
    private val actions = LinearLayout(context).apply {
        addView(back, LinearLayout.LayoutParams(-2, -2).apply { marginEnd = dp(8) })
        addView(next, LinearLayout.LayoutParams(0, -2, 1f))
    }
    private var step = Step.INTRO

    init {
        orientation = VERTICAL
        setBackgroundColor(ink)
        addView(header)
        addView(pages, LayoutParams(-1, 0, 1f))
        content.addView(title)
        content.addView(instruction, spaced(-2, 8))
        content.addView(sample, spaced(dp(180), 14))
        content.addView(zoom, spaced(-2, 6))
        content.addView(monitors, spaced(-2, 6))
        content.addView(actions, spaced(-2, 14))
        sample.onSwitchScreen = { direction ->
            if (step == Step.MONITORS) showMonitor((monitor + direction + 3) % 3)
        }
        open(Step.INTRO)
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density + .5f).toInt()

    private fun spaced(height: Int, top: Int) =
        LinearLayout.LayoutParams(-1, height).apply { topMargin = dp(top) }

    private fun text(value: String, size: Int, color: Int, bold: Boolean = false) =
        TextView(context).apply {
            text = value
            textSize = size.toFloat()
            setTextColor(color)
            if (bold) setTypeface(Typeface.DEFAULT, Typeface.BOLD)
            isAccessibilityHeading = bold
        }

    private fun shape(color: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(12).toFloat()
    }

    private fun buttonBackground(color: Int) = StateListDrawable().apply {
        addState(intArrayOf(android.R.attr.state_focused), shape(color).apply {
            setStroke(dp(2), if (color == accent) Color.WHITE else accent)
        })
        addState(intArrayOf(), shape(color))
    }

    private fun button(value: String, primary: Boolean = false, action: () -> Unit) =
        Button(context).apply {
            text = value
            isAllCaps = false
            textSize = 14f
            minHeight = dp(48)
            minimumHeight = dp(48)
            setTextColor(if (primary) ink else Color.WHITE)
            background = buttonBackground(if (primary) accent else card)
            foreground = RippleDrawable(
                ColorStateList.valueOf(0x38ffffff), null, shape(Color.WHITE))
            setOnClickListener { action() }
        }

    private fun showMonitor(index: Int) {
        monitor = index
        sample.show(when (index) {
            0 -> both
            1 -> main
            else -> second
        })
        for (i in 0 until monitors.childCount) {
            val button = monitors.getChildAt(i) as Button
            button.isSelected = i == index
            button.setTextColor(if (i == index) ink else Color.WHITE)
            button.background = buttonBackground(if (i == index) accent else card)
        }
    }

    private fun open(nextStep: Step) {
        step = nextStep
        title.text = step.title
        instruction.text = step.instruction
        sample.visibility = if (step.ordinal <= Step.MONITORS.ordinal) View.VISIBLE else View.GONE
        zoom.visibility = if (step == Step.MOVE) View.VISIBLE else View.GONE
        monitors.visibility = if (step == Step.MONITORS) View.VISIBLE else View.GONE
        back.visibility = if (step == Step.INTRO) View.GONE else View.VISIBLE
        next.text = if (step == Step.READY) "Pair a computer" else "Next"
        if (step.ordinal <= Step.MONITORS.ordinal) {
            sample.reset()
            showMonitor(0)
        }
        pages.scrollTo(0, 0)
    }
}
