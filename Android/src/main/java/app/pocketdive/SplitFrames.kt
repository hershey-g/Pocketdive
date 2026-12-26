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

internal fun wantsFrameDetail(
    screen: Screen, zoom: Float, fittedWidth: Float, normalLatencyMs: Long?
): Boolean = screen != Screen.BOTH &&
    (zoom >= 1.3f || (fittedWidth >= 1440f && normalLatencyMs != null && normalLatencyMs < 180))
