// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test

class SessionStatusTest {
    @Test fun thePhaseStaysPendingUntilAFrameShows() {
        assertEquals(SessionPhase.CONNECTING, sessionPhase(showing = false, reconnecting = false, opened = false))
        assertEquals(SessionPhase.LOADING, sessionPhase(showing = false, reconnecting = false, opened = true))
        assertEquals(SessionPhase.RETRYING, sessionPhase(showing = false, reconnecting = true, opened = false))
        assertEquals(SessionPhase.RETRYING, sessionPhase(showing = false, reconnecting = true, opened = true))
        assertEquals(SessionPhase.CONNECTED, sessionPhase(showing = true, reconnecting = false, opened = true))
    }

    @Test fun muteIsOfferedOnlyWhileSendingAndUnmuteNever() {
        for (phase in SessionPhase.entries) {
            assertEquals(listOf(SessionAction.DISCONNECT), SessionStatus(phase, false, "").actions)
            assertEquals(listOf(SessionAction.MUTE, SessionAction.DISCONNECT), SessionStatus(phase, true, "").actions)
        }
        assertEquals(listOf("Mute", "Disconnect"), SessionAction.entries.map { it.label })
    }

    @Test fun theTextNamesOnlyMicAndSkydiveState() {
        assertEquals("Pairhop · Connecting…", SessionStatus(SessionPhase.CONNECTING, false, "").title)
        assertEquals("Mic muted", SessionStatus(SessionPhase.CONNECTED, false, "").text)
        assertEquals("Sending mic audio · Skydive listening",
            SessionStatus(SessionPhase.CONNECTED, true, "Skydive listening").text)
        // A Skydive status means nothing without a live picture.
        assertEquals("Mic muted", SessionStatus(SessionPhase.RETRYING, false, "Skydive listening").text)
    }

    @Test fun aMutedMicNeverReadsAsListening() {
        fun text(state: PairhopEvent, sending: Boolean) = SessionStatus(SessionPhase.CONNECTED, sending,
            notificationSkydive(state, sending, starting = false)).text
        assertEquals("Mic muted", text(PairhopEvent.SKYDIVE_LISTENING, false))
        assertEquals("Mic muted · Check Skydive on Mac", text(PairhopEvent.SKYDIVE_UNCONFIRMED, false))
        assertEquals("Sending mic audio · Skydive listening", text(PairhopEvent.SKYDIVE_LISTENING, true))
    }

    @Test fun theSkydiveWarningWaitsOutTheStartupDelay() {
        fun text(starting: Boolean) = SessionStatus(SessionPhase.CONNECTED, true,
            skydiveLabel(PairhopEvent.SKYDIVE_UNCONFIRMED, sending = true, starting = starting)).text
        assertEquals("Sending mic audio · Starting Skydive… not listening yet", text(true))
        assertEquals("Sending mic audio · Check Skydive on Mac", text(false))
    }
}
