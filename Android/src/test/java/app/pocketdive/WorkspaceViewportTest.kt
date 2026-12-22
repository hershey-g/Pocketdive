// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.assertEquals
import org.junit.Test

class WorkspaceViewportTest {
    @Test fun zoomCanRequestDetailBeforeTheSelectedImageArrives() {
        val selected = Desktop.Viewport()
        assertEquals(1.4f, selected.zoomFromCenter(1.4f).zoom)
    }

    @Test fun zoomingOutToFitRemembersPreviousPendingZoom() {
        val selected = Desktop.Viewport(zoom = 1.2f, panX = 0.1f)
        val fitted = selected.zoomFromCenter(0.8f)
        assertEquals(1f, fitted.zoom)
        assertEquals(0f, fitted.panX)
        assertEquals(selected.zoom, fitted.previousZoom)
        assertEquals(selected.panX, fitted.previousPanX)
    }
}
