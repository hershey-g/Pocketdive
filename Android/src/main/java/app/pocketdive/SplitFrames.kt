// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

// The connection keeps one request in flight for both windows.
internal class SplitFrames {
    private var next = Screen.MAIN

    fun reset() { next = Screen.MAIN }

    fun request(secondGeneration: Int): FrameRequest {
        val screen = next
        next = if (screen == Screen.MAIN) Screen.SECOND else Screen.MAIN
        return FrameRequest(screen, detail = false, secondGeneration = secondGeneration)
    }

    // An older host or a display removal can return Main for a Second request.
    fun isSecond(request: FrameRequest, count: Int?) = request.screen == Screen.SECOND && count == 2
}

// A reply only counts as a picture once the main window draws it, whichever display it shows.
// Display switches keep it; a lost session or a replaced display on screen resets it.
internal class MainPicture {
    var shown = false
        private set

    fun accept(actual: Screen, target: Screen, sideActive: Boolean, requested: Screen): Boolean {
        val draw = actual == target && !(sideActive && requested == Screen.SECOND)
        if (draw) shown = true
        return draw
    }

    fun reset() { shown = false }
}

internal fun wantsFrameDetail(
    screen: Screen, zoom: Float, fittedWidth: Float, normalLatencyMs: Long?
): Boolean = screen != Screen.BOTH &&
    (zoom >= 1.3f || (fittedWidth >= 1440f && normalLatencyMs != null && normalLatencyMs < 180))
