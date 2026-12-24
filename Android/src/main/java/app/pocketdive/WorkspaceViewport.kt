// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

// The next display's bitmap may still be in flight. Use normalized coordinates to zoom about
// the canvas center before its actual image bounds are known.
internal fun Desktop.Viewport.zoomFromCenter(factor: Float): Desktop.Viewport {
    val next = (zoom * factor).coerceIn(1f, 6f)
    if (next == zoom) return this
    if (next == 1f) return fitted()
    val ratio = next / zoom
    return copy(zoom = next,
        panX = panX * ratio - workspaceX * (1 - ratio),
        panY = panY * ratio - workspaceY * (1 - ratio))
}

// The host can still list a second screen after a screenshot of it fails. Keep displaying Main
// until a deliberate Second selection or a fresh connection instead of alternating requests.
internal class DisplayAvailability {
    var count: Int? = null
        private set
    private var secondCaptureFailed = false

    val secondUsable get() = count == 2 && !secondCaptureFailed

    fun receive(screen: Screen, count: Int?): Screen {
        this.count = count
        if (screen == Screen.SECOND && count != 2) {
            secondCaptureFailed = true
            return Screen.MAIN
        }
        return screen
    }

    fun retrySecond() {
        secondCaptureFailed = false
    }

    fun reset() {
        count = null
        retrySecond()
    }
}
