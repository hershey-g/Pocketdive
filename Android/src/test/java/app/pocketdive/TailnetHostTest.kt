// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

// Real sockets against the synthetic host bound to this computer's Wi-Fi and
// Tailscale addresses. The host in this repo does not advertise XR1:via, so this
// runs only when POCKETDIVE_DEMO (host binary) and POCKETDIVE_DEMO_LAN (the Wi-Fi
// IPv4) are set, POCKETDIVE_DEMO_ROUTES=1 confirms that binary advertises routes,
// and Tailscale is up.
class TailnetHostTest {
    private class Probe : WebSocketListener() {
        val events = LinkedBlockingQueue<Any>()
        override fun onOpen(webSocket: WebSocket, response: Response) { events.add("open") }
        override fun onMessage(webSocket: WebSocket, text: String) { events.add(text) }
        override fun onMessage(webSocket: WebSocket, bytes: ByteString) { events.add(bytes) }
        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            events.add(response?.code ?: t)
        }
        fun next() = events.poll(15, TimeUnit.SECONDS) ?: error("Timed out")
    }

    private val frame = """{"op":"frame","xr":"android","pairhop":1,"routes":1}"""

    @Test fun learnsTailnetAddressAndFallsBackToIt() {
        val path = System.getenv("POCKETDIVE_DEMO")
        val lan = System.getenv("POCKETDIVE_DEMO_LAN")
        assumeTrue(System.getenv("POCKETDIVE_DEMO_ROUTES") == "1")
        assumeTrue(!path.isNullOrBlank() && !lan.isNullOrBlank())
        val host = ProcessBuilder(path, "-demo", "-ip", lan).start()
        try {
            val invitation = host.inputStream.bufferedReader().readLine() ?: error("Demo failed to start")
            val invited = Peer.parse(invitation)
            assertEquals(lan, invited.ip)

            // 1. On Wi-Fi: connect to the invite address and learn the routes.
            var probe = Probe()
            var socket = connect(invited, probe)
            assertEquals("open", probe.next())
            socket.send(frame)
            var routes: List<String>? = null
            var frames = 0
            while (frames == 0 || routes == null) {
                when (val e = probe.next()) {
                    is ByteString -> frames++
                    is String -> Peer.parseRoutes(e)?.let { routes = it }
                    else -> fail("unexpected $e")
                }
            }
            socket.close(1000, null)
            val learned = invited.withRoutes(routes!!)
            val tailnet = learned.routes.single()
            assertTrue(tailnet, tailnet.startsWith("100."))
            Thread.sleep(300)

            // 2. Away: the Wi-Fi address is unreachable. Walk the order like LiveConnection.
            val away = Peer.restore(learned.saved.replaceFirst(lan, "10.255.255.1"))
            assertEquals(listOf("10.255.255.1", tailnet), away.addresses)
            var index = 0
            val tried = mutableListOf<String>()
            while (true) {
                tried += away.addresses[index]
                probe = Probe()
                socket = connect(away, probe, away.addresses[index], 2)
                val result = probe.next()
                if (result == "open") break
                socket.cancel()
                index = nextAddress(index, away.addresses.size, upgraded = false, httpReply = result is Int)
                    ?: fail("no address left after $result") as Nothing
            }
            assertEquals(listOf("10.255.255.1", tailnet), tried)
            socket.send(frame)
            while (probe.next() !is ByteString) Unit
            socket.close(1000, null)

            // 3. The Tailscale address is remembered and tried first next time.
            assertEquals(tailnet, away.withPreferred(tailnet).addresses.first())
        } finally {
            host.destroy()
            host.waitFor()
        }
    }
}
