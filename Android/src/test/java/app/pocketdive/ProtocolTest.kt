// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import okhttp3.*
import okio.ByteString
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLHandshakeException

class ProtocolTest {
    private fun encode(data: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(data)
    private val token = encode(ByteArray(32))
    private val name = encode("Office".toByteArray())
    private val code = listOf("R1", "10.0.0.1", "darwin", name, token, token).joinToString(":")

    @Test fun parseBothHosts() {
        assertEquals("Office", Peer.parse(" $code\n").name)
        assertEquals("windows", Peer.parse(code.replace("darwin", "windows")).platform)
        for (ip in listOf("172.31.0.2", "100.64.0.2", "192.168.1.9", "127.0.0.1"))
            assertEquals(ip, Peer.parse(code.replace("10.0.0.1", ip)).ip)
    }

    @Test fun cameraRowsWithPaddingAndRotation() {
        val size = 384
        val stride = size + 32
        val image = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, size, size)
        val pixels = ByteArray(stride * size)
        assertNull(readQr(pixels, stride, size, size))
        for (y in 0 until size) for (x in 0 until size) {
            pixels[y * stride + x] = if (image[y, size - 1 - x]) 0 else -1
        }
        assertEquals("Office", Peer.parse(requireNotNull(readQr(pixels, stride, size, size))).name)
    }

    @Test fun invertedCameraQrWithUnpaddedLastRow() {
        val width = 384
        val height = 296
        val stride = width * 2 + 32
        val image = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, width, height)
        val lastRow = (height - 1) * stride
        val pixels = ByteArray(lastRow + (width - 1) * 2 + 1)
        for (y in 0 until height) for (x in 0 until width) {
            pixels[y * stride + x * 2] = if (image[x, y]) -1 else 0
        }
        assertEquals(code, readQr(pixels, stride, width, height, pixelStride = 2))
        assertNull(readQr(pixels.copyOf(pixels.size - 1), stride, width, height, pixelStride = 2))
        assertNull(readQr(pixels, width - 1, width, height))
    }

    @Test fun rejectInvalidCodes() {
        val bad = listOf("https://example.org", code + ":", code.dropLast(1), code + "=",
            code.replace("R1", "R2"), code.replace("darwin", "linux"), code.replace(name, ""),
            code.replace(name, "_w"), code.replace(name, "Cg"), code.replace(token, "AAAA"),
            code.dropLast(1) + "B") + listOf("example.org", "8.8.8.8", "10.0.0.256", "10.00.0.1",
            "172.32.0.1", "100.128.0.1", "127.0.0.2", "10.0.0.1/path").map { code.replace("10.0.0.1", it) }
        for (input in bad) assertThrows(Exception::class.java) { Peer.parse(input) }
    }

    @Test fun fullLeafDigest() {
        val leaf = byteArrayOf(1, 2, 3)
        val digest = encode(MessageDigest.getInstance("SHA-256").digest(leaf))
        val trust = HostTrust(Peer.parse(code.replaceFirst(token, digest)))
        assertTrue(trust.matches(leaf))
        assertFalse(trust.matches(leaf + 4.toByte()))
    }

    @Test fun voiceOrderAndStaleReads() {
        val sent = mutableListOf<String>()
        val socket = object : WebSocket {
            override fun request() = error("unused")
            override fun queueSize() = 0L
            override fun send(text: String) = sent.add(text)
            override fun send(bytes: ByteString) = sent.add(bytes.hex())
            override fun close(code: Int, reason: String?) = sent.add("close $code")
            override fun cancel() = error("Unexpected hard cancel")
        }
        val session = Session(socket)
        session.markOpen()
        val first = Any()
        val pcm = shortArrayOf(0x1234, -2)
        session.frame()
        session.frame(both = true)
        assertFalse(session.audio(first, pcm, 2))
        session.start(first)
        assertTrue(session.audio(first, pcm, 2))
        session.mute()
        session.start(Any())
        assertFalse(session.audio(first, pcm, 2))
        session.close()
        session.close()
        assertFalse(session.start(Any()))
        assertFalse(session.frame())
        assertEquals(listOf("""{"op":"frame"}""", """{"op":"frame","text":"pair"}""", """{"op":"mic"}""", "3412feff",
            """{"op":"mute"}""", """{"op":"mic"}""", """{"op":"mute"}""", "close 1000"), sent)
    }

    @Test fun closingBeforeTheUpgradeCancelsInsteadOfQueuingAClose() {
        val calls = mutableListOf<String>()
        val session = Session(object : WebSocket {
            override fun request() = error("unused")
            override fun queueSize() = 0L
            override fun send(text: String) = calls.add(text)
            override fun send(bytes: ByteString) = error("unused")
            override fun close(code: Int, reason: String?) = calls.add("close $code")
            override fun cancel() { calls.add("cancel") }
        })
        session.close()
        session.close()
        assertFalse(session.frame())
        assertEquals(listOf("cancel"), calls)
    }

    @Test fun viewerNeverRequestsControlOrSendsPointerInput() {
        val sent = mutableListOf<String>()
        val session = Session(object : WebSocket {
            override fun request() = error("unused")
            override fun queueSize() = 0L
            override fun send(text: String) = sent.add(text)
            override fun send(bytes: ByteString) = error("unused")
            override fun close(code: Int, reason: String?) = true
            override fun cancel() = error("unused")
        })
        session.markOpen()
        for (action in listOf("request control", "tap 0 5000 5000", "drag 1 0 0 1 1", "scroll 0 1 1 3",
            "key a", "", "REQUEST CONTROL", "request control ", "proof a b\ntap 0 1 1",
            "proof a b\",\"text\":\"request control", "proof a")) {
            assertFalse(action, session.pairhop(action))
        }
        assertTrue(sent.isEmpty())
        val allowed = listOf("request second", "request virtual", "release control", "proof Ab_-1 Cd_-2")
        for (action in allowed) assertTrue(action, session.pairhop(action))
        assertEquals(allowed.map { """{"op":"pairhop","text":"$it"}""" }, sent)
        session.close()
        assertFalse(session.pairhop("request second"))
    }

    @Test fun workspaceFrameRequestsIdentifyDeviceAndDetail() {
        for ((screen, label) in listOf(Screen.BOTH to "pair", Screen.MAIN to "main", Screen.SECOND to "second")) {
            assertEquals("""{"op":"frame","text":"$label","xr":"android","pairhop":1,"routes":1}""",
                FrameRequest(screen, detail = false).json("phone"))
            assertEquals("""{"op":"frame","text":"$label-detail","xr":"aura","pairhop":1,"routes":1}""",
                FrameRequest(screen, detail = true).json("axrpuck"))
        }
    }

    private class Probe : WebSocketListener() {
        val events = LinkedBlockingQueue<Any>()
        override fun onOpen(webSocket: WebSocket, response: Response) { events.add("open") }
        override fun onMessage(webSocket: WebSocket, bytes: ByteString) { events.add(bytes) }
        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            events.add(response?.code ?: t)
        }
        fun next() = events.poll(10, TimeUnit.SECONDS) ?: error("Timed out")
    }

    @Test fun syntheticHost() {
        val path = System.getenv("POCKETDIVE_DEMO")
        assumeTrue(!path.isNullOrBlank())
        val host = ProcessBuilder(path, "-demo").start()
        try {
            val invitation = host.inputStream.bufferedReader().readLine() ?: error("Demo failed to start")
            val peer = Peer.parse(invitation)
            fun attempt(raw: String): Any {
                val probe = Probe()
                val socket = connect(Peer.parse(raw), probe)
                return try { probe.next() } finally { socket.cancel() }
            }
            assertTrue(attempt(invitation.replace(peer.pin, token)) is SSLHandshakeException)
            assertEquals(401, attempt(invitation.replace(peer.bearer, token)))
            val probe = Probe()
            val session = Session(connect(peer, probe))
            try {
                assertEquals("open", probe.next())
                session.markOpen()
                assertEquals(409, attempt(invitation))
                repeat(3) {
                    session.frame()
                    val frame = probe.next() as ByteString
                    assertEquals("ffd8", frame.substring(0, 2).hex())
                }
                val turn = Any()
                session.start(turn)
                assertTrue(session.audio(turn, ShortArray(480), 480))
                session.mute()
                session.frame()
                assertTrue(probe.next() is ByteString)
            } finally { session.close() }
        } finally {
            host.destroy()
            host.waitFor()
        }
    }
}
