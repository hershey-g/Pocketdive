// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException

class LiveConnectionPolicyTest {
    @Test fun establishedTlsIoErrorsCanReconnectWithoutRetryingCertificateFailures() {
        assertFalse(permanentTlsFailure(SSLException("Read error"), upgraded = true))
        assertTrue(permanentTlsFailure(SSLException("TLS protocol failure"), upgraded = false))
        assertTrue(permanentTlsFailure(SSLHandshakeException("Bad certificate"), upgraded = false))
        assertTrue(permanentTlsFailure(SSLPeerUnverifiedException("Unverified peer"), upgraded = true))
    }

    @Test fun theFinalDetailRetryOutlastsTheHostsTwentySecondReadDeadline() {
        val schedule = (0..2).map { requireNotNull(reconnectDelay(it, extendedWindow = true)) }
        assertTrue(schedule.sum() > 20_000L)
        assertNull(reconnectDelay(3, extendedWindow = true))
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
