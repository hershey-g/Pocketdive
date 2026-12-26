// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException

class LiveConnectionPolicyTest {
    @Test fun delayOnlyTheUnconfirmedStartupWarning() {
        assertEquals(20_000L, SKYDIVE_STARTUP_MS)
        val warning = PairhopEvent.SKYDIVE_UNCONFIRMED
        assertEquals("Starting Skydive… not listening yet", skydiveLabel(warning, sending = true, starting = true))
        assertEquals("Check Skydive on Mac", skydiveLabel(warning, sending = true, starting = false))
        assertEquals("Check Skydive on Mac", skydiveLabel(warning, sending = false, starting = true))
        assertEquals("Skydive listening", skydiveLabel(PairhopEvent.SKYDIVE_LISTENING, true, true))
        assertEquals("", skydiveLabel(null, true, true))
    }

    @Test fun establishedTlsIoErrorsCanReconnectWithoutRetryingCertificateFailures() {
        assertFalse(permanentTlsFailure(SSLException("Read error"), upgraded = true))
        assertTrue(permanentTlsFailure(SSLException("TLS protocol failure"), upgraded = false))
        assertTrue(permanentTlsFailure(SSLHandshakeException("Bad certificate"), upgraded = false))
        assertTrue(permanentTlsFailure(SSLPeerUnverifiedException("Unverified peer"), upgraded = true))
    }

    @Test fun aConflictIsRetriedOnlyWhenTheHostMayHoldOurOwnSession() {
        assertTrue(retriesConflict(409, shownFrame = false, hostMayHoldSession = true))
        assertTrue(retriesConflict(409, shownFrame = true, hostMayHoldSession = false))
        assertFalse(retriesConflict(409, shownFrame = false, hostMayHoldSession = false))
        for (status in listOf(401, 403)) {
            assertFalse(retriesConflict(status, shownFrame = true, hostMayHoldSession = true))
        }
    }

    @Test fun onlyAFailureThatCouldHaveLostTheUpgradeMarksTheSessionHeld() {
        assertTrue(mayHaveLostSession(SocketTimeoutException(), upgraded = false, httpReply = false))
        assertTrue(mayHaveLostSession(IOException("reset"), upgraded = false, httpReply = false))
        assertFalse(mayHaveLostSession(IOException(), upgraded = false, httpReply = true))
        assertFalse(mayHaveLostSession(ConnectException(), upgraded = false, httpReply = false))
        assertFalse(mayHaveLostSession(NoRouteToHostException(), upgraded = false, httpReply = false))
        assertFalse(mayHaveLostSession(SSLHandshakeException("Bad certificate"), upgraded = false, httpReply = false))
    }

    @Test fun theFinalDetailRetryOutlastsTheHostsTwentySecondReadDeadline() {
        val schedule = (0..2).map { requireNotNull(reconnectDelay(it, extendedWindow = true)) }
        assertTrue(schedule.sum() > 20_000L)
        assertNull(reconnectDelay(3, extendedWindow = true))
    }

    @Test fun aColdSkydiveLaunchGetsALongerFrameDeadline() {
        assertEquals(10_000L, frameTimeout(detail = false, voiceStarting = false))
        assertEquals(23_000L, frameTimeout(detail = false, voiceStarting = true))
        assertEquals(23_000L, frameTimeout(detail = true, voiceStarting = false))
    }

    @Test fun theMicMutesWheneverTheMainWindowLosesFocus() {
        assertTrue(mustMuteForFocus(micLive = true, mainFocused = false))
        assertFalse(mustMuteForFocus(micLive = true, mainFocused = true))
        assertFalse(mustMuteForFocus(micLive = false, mainFocused = false))
    }

    @Test fun skydiveStatusNeverClaimsToListenBeforeTheMacDoes() {
        assertEquals("Skydive not listening", skydiveLabel(PairhopEvent.SKYDIVE_IDLE, sending = true))
        assertEquals("Starting Skydive… not listening yet", skydiveLabel(PairhopEvent.SKYDIVE_STARTING, sending = true))
        assertEquals("Starting Skydive…", skydiveLabel(PairhopEvent.SKYDIVE_STARTING, sending = false))
        assertEquals("Skydive listening", skydiveLabel(PairhopEvent.SKYDIVE_LISTENING, sending = true))
        assertEquals("Check Skydive on Mac", skydiveLabel(PairhopEvent.SKYDIVE_UNCONFIRMED, sending = true))
        assertEquals("", skydiveLabel(null, sending = true))
    }

    @Test fun aFailedSecondScreenshotShowsMainAndDoesNotReenableSecondAutomatically() {
        val displays = DisplayAvailability()
        displays.receive(Screen.MAIN, 2)
        assertTrue(displays.secondUsable)
        assertEquals(Screen.MAIN, displays.receive(Screen.SECOND, 1))
        assertFalse(displays.secondUsable)
        assertEquals(Screen.MAIN, displays.receive(Screen.MAIN, 2))
        assertFalse(displays.secondUsable)
        displays.retrySecond()
        assertTrue(displays.secondUsable)
        assertEquals(Screen.SECOND, displays.receive(Screen.SECOND, 2))
    }
}
