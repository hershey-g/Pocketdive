// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.content.Context
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import kotlin.math.roundToInt

internal class TrackpadControls(
    context: Context,
    private val desktop: Desktop,
    button: (String, () -> Unit) -> Button,
) : LinearLayout(context) {
    private val mode = button("Trackpad") { desktop.trackpadMode = !desktop.trackpadMode }
    private val click = button("Click", desktop::trackpadClick)
    private val drag = button("Drag", desktop::trackpadDrag)
    private val up = button("↑") { desktop.trackpadScroll(3f) }.apply { contentDescription = "Scroll up" }
    private val down = button("↓") { desktop.trackpadScroll(-3f) }.apply { contentDescription = "Scroll down" }

    init {
        tag = "trackpad-controls"
        orientation = HORIZONTAL
        gravity = Gravity.CENTER
        isBaselineAligned = false
        val height = (48 * resources.displayMetrics.density).roundToInt()
        val gap = (4 * resources.displayMetrics.density).roundToInt()
        listOf(mode, click, drag, up, down).forEachIndexed { index, control ->
            control.minimumWidth = 0
            control.minWidth = 0
            control.maxLines = 1
            control.setPaddingRelative(gap, 0, gap, 0)
            control.setAutoSizeTextTypeUniformWithConfiguration(10, 14, 1, android.util.TypedValue.COMPLEX_UNIT_SP)
            addView(control, LayoutParams(0, height, if (index < 3) 1f else .65f).apply {
                if (index > 0) marginStart = gap
            })
        }
        desktop.onTrackpadChanged = ::refresh
        refresh()
    }

    private fun refresh() {
        visibility = if (desktop.onPointer != null) View.VISIBLE else View.GONE
        val active = desktop.trackpadMode
        mode.text = if (active) "Touch" else "Trackpad"
        mode.contentDescription = if (active) "Use direct touch" else "Use precision trackpad"
        mode.isSelected = active
        click.text = if (desktop.trackpadDragging) "Drop" else "Click"
        drag.text = if (desktop.trackpadDragging) "Cancel" else "Drag"
        up.isEnabled = !desktop.trackpadDragging
        down.isEnabled = !desktop.trackpadDragging
        listOf(click, drag, up, down).forEach { it.visibility = if (active) View.VISIBLE else View.GONE }
    }
}
