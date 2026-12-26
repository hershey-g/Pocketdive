// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test

class PairhopProtocolTest {
    @Test fun eventsRequireAnExactReply() {
        assertEquals(PairhopEvent.READY, PairhopEvent.parse("PH1:ready"))
        assertEquals(PairhopEvent.CONTROL_ON, PairhopEvent.parse("PH1:control:on"))
        assertEquals(PairhopEvent.CONTROL_OFF, PairhopEvent.parse("PH1:control:off"))
        assertNull(PairhopEvent.parse("PH1:control:on:stale"))
        assertNull(PairhopEvent.parse("PH1:control"))
    }

    @Test fun skydiveStatusAcceptsOnlyDocumentedStates() {
        for ((status, event) in mapOf(
            "idle" to PairhopEvent.SKYDIVE_IDLE,
            "starting" to PairhopEvent.SKYDIVE_STARTING,
            "listening" to PairhopEvent.SKYDIVE_LISTENING,
            "unconfirmed" to PairhopEvent.SKYDIVE_UNCONFIRMED
        )) {
            assertEquals(event, PairhopEvent.parse("PH1:skydive:$status"))
            assertTrue(event.isSkydiveStatus)
        }
        assertNull(PairhopEvent.parse("PH1:skydive:listening:old"))
        assertNull(PairhopEvent.parse("PH1:skydive:"))
        assertNull(PairhopEvent.parse("PH1:skydive:unknown"))
        assertFalse(PairhopEvent.READY.isSkydiveStatus)
    }

    @Test fun pointerMappingUsesTheDrawnFrameAndRejectsOutsideTouches() {
        assertEquals(PointerPoint(.25f, .5f), pointerPoint(-25f, 50f, 200f, 100f, 25f, 100f))
        assertNull(pointerPoint(20f, 15f, 200f, 100f, 19f, 65f))
        assertNull(pointerPoint(20f, 15f, 200f, 100f, 220f, 65f))
        assertNull(pointerPoint(20f, 15f, 200f, 100f, 120f, 115f))
    }

    @Test fun splitWindowsShareASoloGrant() {
        assertTrue(controlCovers(Screen.MAIN, Screen.SECOND, split = true))
        assertTrue(controlCovers(Screen.SECOND, Screen.MAIN, split = true))
        assertTrue(controlCovers(Screen.SECOND, Screen.SECOND, split = false))
        assertFalse(controlCovers(Screen.MAIN, Screen.SECOND, split = false))
        assertFalse(controlCovers(null, Screen.MAIN, split = true))
        assertFalse(controlCovers(Screen.MAIN, Screen.BOTH, split = true))
        assertFalse(controlCovers(Screen.BOTH, Screen.MAIN, split = true))
    }

    @Test fun onlyFocusedDisplaysCanSendPointerCommands() {
        val a = PointerPoint(.25f, .5f)
        val b = PointerPoint(.75f, .9f)
        assertNull(DesktopPointer.Click(a).command(Screen.BOTH))
        assertEquals("tap 0 2500 5000", DesktopPointer.Click(a).command(Screen.MAIN))
        assertEquals("drag 1 2500 5000 7500 9000", DesktopPointer.Drag(a, b).command(Screen.SECOND))
        assertEquals("scroll 1 2500 5000 -10", DesktopPointer.Scroll(a, 0f, -42f).command(Screen.SECOND))
        assertNull(DesktopPointer.Scroll(a, 1f, 0f).command(Screen.SECOND))
    }
}
