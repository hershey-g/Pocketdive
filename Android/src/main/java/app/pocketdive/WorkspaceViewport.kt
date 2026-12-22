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
