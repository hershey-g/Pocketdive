// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class TrackpadTest {
    private val visible = VisibleDesktop(0f, 0f, 1f, 1f)

    @Test fun cursorClampsToTheVisibleCropAndTracksNormalizedCoordinates() {
        val trackpad = Trackpad()
        val crop = VisibleDesktop.fromFrame(-100f, -50f, 400f, 200f, 200, 100)!!
        assertEquals(PointerPoint(.5f, .5f), trackpad.target(crop))
        trackpad.move(crop, 100f, -100f)
        assertEquals(PointerPoint(.75f, .25f), trackpad.target(crop))
        assertEquals(PointerPoint(.75f, .25f), trackpad.target(visible))
        trackpad.move(visible, Float.NaN, 10f)
        assertEquals(PointerPoint(.75f, .25f), trackpad.target(visible))
        assertNull(VisibleDesktop.fromFrame(300f, 0f, 400f, 200f, 200, 100))
        assertNull(VisibleDesktop.fromFrame(0f, 0f, 0f, 200f, 200, 100))
    }

    @Test fun expandedControlsCropTheZoomedFrameAndCancelHiddenDragOrigins() {
        val bottomOnly = VisibleDesktop.fromFrame(-100f, -50f, 400f, 200f, 200, 100, 0, 20)!!
        val expanded = VisibleDesktop.fromFrame(-100f, -50f, 400f, 200f, 200, 100, 40, 20)!!
        val trackpad = Trackpad()
        trackpad.move(bottomOnly, 0f, -1f)
        trackpad.toggleDrag(bottomOnly)
        trackpad.move(expanded, 0f, 1f)
        assertNull(trackpad.clickOrDrop(expanded))
        val click = trackpad.clickOrDrop(expanded)
        val lastExposedY = (100f - 20f - 1f + 50f) / 200f
        assertEquals(DesktopPointer.Click(PointerPoint(.5f, lastExposedY)), click)
        trackpad.move(expanded, 0f, -1f)
        assertEquals(PointerPoint(.5f, .45f), trackpad.target(expanded))
        assertNull(VisibleDesktop.fromFrame(-100f, -50f, 400f, 200f, 200, 100, 80, 20))
    }

    @Test fun dragSendsOnlyOnDropAndReusesExistingDisplayMapping() {
        val trackpad = Trackpad()
        trackpad.toggleDrag(visible)
        trackpad.move(visible, .25f, -.25f)
        assertNull(trackpad.scroll(visible, 3f))
        assertEquals("drag 1 5000 5000 7500 2500", trackpad.clickOrDrop(visible)?.command(Screen.SECOND))
        assertFalse(trackpad.dragging)
        assertEquals("tap 0 7500 2500", trackpad.clickOrDrop(visible)?.command(Screen.MAIN))
        assertEquals("scroll 1 7500 2500 -3", trackpad.scroll(visible, -3f)?.command(Screen.SECOND))
    }

    @Test fun resetAndCancelDiscardAnIncompleteDrag() {
        val trackpad = Trackpad()
        trackpad.toggleDrag(visible)
        assertNull(trackpad.clickOrDrop(visible))
        trackpad.toggleDrag(visible)
        trackpad.move(visible, .25f, -.25f)
        trackpad.toggleDrag(visible)
        assertEquals(DesktopPointer.Click(PointerPoint(.75f, .25f)), trackpad.clickOrDrop(visible))
        trackpad.toggleDrag(visible)
        trackpad.move(visible, .125f, 0f)
        trackpad.reset()
        assertFalse(trackpad.dragging)
        assertEquals(DesktopPointer.Click(PointerPoint(.5f, .5f)), trackpad.clickOrDrop(visible))
    }
}
