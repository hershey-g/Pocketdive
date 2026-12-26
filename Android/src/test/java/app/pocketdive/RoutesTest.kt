// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test
import java.util.Base64

class RoutesTest {
    private fun encode(data: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(data)
    private val token = encode(ByteArray(32))
    private val code = listOf("R1", "192.168.1.20", "darwin", encode("Office".toByteArray()), token, token)
        .joinToString(":")
    private val tailnet = "100.115.184.13"

    @Test fun inviteAloneTriesOnlyTheInviteAddress() {
        val peer = Peer.parse(code)
        assertEquals(listOf("192.168.1.20"), peer.addresses)
        assertEquals(code, peer.saved)
    }

    @Test fun wifiFirstThenTailscale() {
        val peer = Peer.parse(code).withRoutes(listOf("192.168.1.20", tailnet))
        assertEquals(listOf("192.168.1.20", tailnet), peer.addresses)
    }

    @Test fun lastWorkingAddressGoesFirst() {
        val peer = Peer.parse(code).withRoutes(listOf(tailnet)).withPreferred(tailnet)
        assertEquals(listOf(tailnet, "192.168.1.20"), peer.addresses)
        assertSame(peer, peer.withPreferred(tailnet))
        // An address the host never listed is ignored.
        assertSame(peer, peer.withPreferred("10.9.9.9"))
    }

    @Test fun fallbackWalksTheOrderAndStopsOnHttpReply() {
        val order = Peer.parse(code).withRoutes(listOf(tailnet)).addresses
        var index = 0
        val tried = mutableListOf(order[index])
        while (true) {
            index = nextAddress(index, order.size, upgraded = false, httpReply = false) ?: break
            tried += order[index]
        }
        assertEquals(listOf("192.168.1.20", tailnet), tried)
        assertNull(nextAddress(0, 2, upgraded = false, httpReply = true))
        assertNull(nextAddress(0, 2, upgraded = true, httpReply = false))
        assertNull(nextAddress(0, 1, upgraded = false, httpReply = false))
    }

    @Test fun aStalledAddressYieldsToTheNextOneInsteadOfRestartingForever() {
        assertEquals(1, addressAfterStall(0, 2, showedFrame = false))
        assertEquals(2, addressAfterStall(1, 3, showedFrame = false))
        // The last address wraps to the first, where the bounded retry count applies.
        assertEquals(0, addressAfterStall(1, 2, showedFrame = false))
        assertEquals(0, addressAfterStall(0, 1, showedFrame = false))
        // A path that worked is retried first.
        assertEquals(0, addressAfterStall(0, 2, showedFrame = true))
    }

    @Test fun aBusyHostIsRetriedOnlyWhenTheSessionCouldBeOurs() {
        assertTrue(retriesConflict(shownFrame = false, hostMayHoldSession = true))
        assertTrue(retriesConflict(shownFrame = true, hostMayHoldSession = false))
        assertFalse(retriesConflict(shownFrame = false, hostMayHoldSession = false))
    }

    @Test fun routesNoticeDecode() {
        assertEquals(listOf("192.168.1.20", tailnet), Peer.parseRoutes("XR1:via:192.168.1.20,$tailnet"))
        for (bad in listOf("XR1:1", "XR1:via:", "XR1:via:8.8.8.8", "XR1:via:100.128.0.1",
            "XR1:via:192.168.1.20,example.org", "XR1:via:" + "10.0.0.1,".repeat(40) + "10.0.0.1"))
            assertNull(bad, Peer.parseRoutes(bad))
    }

    @Test fun savedLineRoundTripsAndLegacyLinesStillLoad() {
        val peer = Peer.parse(code).withRoutes(listOf("192.168.1.20", tailnet)).withPreferred(tailnet)
        val back = Peer.restore(peer.saved)
        assertEquals(peer.addresses, back.addresses)
        assertEquals(listOf(tailnet), back.routes)
        assertEquals(tailnet, back.preferred)
        assertEquals(code, back.invitation)
        assertEquals(code, Peer.restore(code).invitation)
        assertEquals(listOf("192.168.1.20"), Peer.restore(code).addresses)
        for (bad in listOf("$code\tvia=8.8.8.8\tlast=", "$code\tvia=$tailnet", "$code\tlast=\tvia="))
            assertThrows(Exception::class.java) { Peer.restore(bad) }
    }

    @Test fun scannedInputCannotCarryRoutes() {
        assertThrows(Exception::class.java) { Peer.parse("$code\tvia=$tailnet\tlast=") }
    }
}
