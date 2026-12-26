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
}
