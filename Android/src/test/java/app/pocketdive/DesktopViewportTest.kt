// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.assertEquals
import org.junit.Test

class DesktopViewportTest {
    @Test
    fun fitRemembersZoomAndPanForTheNextDoubleTap() {
        val zoomed = Desktop.Viewport(zoom = 3f, panX = .4f, panY = -.2f, workspaceX = .1f)
        val fitted = zoomed.fitted()

        assertEquals(1f, fitted.zoom, 0f)
        assertEquals(0f, fitted.panX, 0f)
        assertEquals(0f, fitted.panY, 0f)
        val restored = fitted.previous()
        assertEquals(zoomed.zoom, restored.zoom, 0f)
        assertEquals(zoomed.panX, restored.panX, 0f)
        assertEquals(zoomed.panY, restored.panY, 0f)
        assertEquals(zoomed.workspaceX, restored.workspaceX, 0f)
    }

    @Test
    fun fittingAnAlreadyFittedViewPreservesItsZoomHistory() {
        val fitted = Desktop.Viewport(zoom = 2f).fitted()

        assertEquals(fitted, fitted.fitted())
        assertEquals(2f, fitted.previous().zoom, 0f)
    }
}
