// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

internal data class VisibleDesktop(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    fun clamp(point: PointerPoint) = PointerPoint(point.x.coerceIn(left, right), point.y.coerceIn(top, bottom))

    val center get() = PointerPoint((left + right) / 2f, (top + bottom) / 2f)

    companion object {
        fun fromFrame(left: Float, top: Float, width: Float, height: Float, viewWidth: Int,
                      viewHeight: Int, topInset: Int = 0, bottomInset: Int = 0): VisibleDesktop? {
            if (width <= 0 || height <= 0 || viewWidth <= 0 || viewHeight <= 0 ||
                topInset < 0 || bottomInset < 0 || topInset >= viewHeight - bottomInset) return null
            val minX = (-left / width).coerceIn(0f, 1f)
            val minY = ((topInset - top) / height).coerceIn(0f, 1f)
            val maxX = ((viewWidth - left) / width).coerceIn(0f, 1f)
            // Keep the lower edge on the last exposed pixel when controls cover the frame.
            val exposedBottom = viewHeight - bottomInset - (if (bottomInset > 0) 1 else 0)
            val maxY = ((exposedBottom - top) / height).coerceIn(0f, 1f)
            if (minX >= maxX || minY >= maxY) return null
            return VisibleDesktop(minX, minY, maxX, maxY)
        }
    }
}

internal class Trackpad {
    private var cursor: PointerPoint? = null
    private var dragOrigin: PointerPoint? = null
    val dragging get() = dragOrigin != null

    fun target(visible: VisibleDesktop) = cursor?.let(visible::clamp) ?: visible.center

    fun move(visible: VisibleDesktop, dx: Float, dy: Float) {
        if (!dx.isFinite() || !dy.isFinite()) return
        val start = target(visible)
        cursor = visible.clamp(PointerPoint(start.x + dx, start.y + dy))
    }

    fun toggleDrag(visible: VisibleDesktop) {
        dragOrigin = if (dragging) null else target(visible)
    }

    // Hold the start point locally. An interrupted gesture never leaves the Mac button down.
    fun clickOrDrop(visible: VisibleDesktop): DesktopPointer? {
        val end = target(visible)
        val start = dragOrigin ?: return DesktopPointer.Click(end)
        dragOrigin = null
        return if (start == end || visible.clamp(start) != start) null else DesktopPointer.Drag(start, end)
    }

    fun scroll(visible: VisibleDesktop, lines: Float): DesktopPointer.Scroll? =
        if (dragging || !lines.isFinite() || lines == 0f) null
        else DesktopPointer.Scroll(target(visible), 0f, lines)

    fun cancelDrag() {
        dragOrigin = null
    }

    fun reset() {
        cursor = null
        cancelDrag()
    }
}
