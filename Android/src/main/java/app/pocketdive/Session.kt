// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.os.Build
import okhttp3.*
import okio.ByteString.Companion.toByteString
import java.net.Proxy
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext

internal fun connect(
    peer: Peer, listener: WebSocketListener,
    address: String = peer.ip, timeoutSeconds: Long = 8
): WebSocket {
    require(address in peer.addresses)
    val trust = HostTrust(peer)
    val context = SSLContext.getInstance("TLSv1.3")
    context.init(null, arrayOf(trust), null)
    val client = OkHttpClient.Builder()
        .sslSocketFactory(context.socketFactory, trust)
        .hostnameVerifier { name, session ->
            name == address && trust.matches(session.peerCertificates.first().encoded)
        }
        .proxy(Proxy.NO_PROXY)
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .connectTimeout(timeoutSeconds, TimeUnit.SECONDS)
        .webSocketCloseTimeout(2, TimeUnit.SECONDS)
        .build()
    val request = Request.Builder().url("wss://$address:49721/session")
        .header("Authorization", "Bearer ${peer.bearer}").build()
    return client.newWebSocket(request, listener)
}

internal enum class Screen(val label: String, val request: String) {
    BOTH("Both", "pair"), MAIN("Main", "main"), SECOND("Second", "second")
}

internal data class FrameRequest(val screen: Screen, val detail: Boolean, val secondGeneration: Int = 0) {
    fun json(device: String): String {
        val platform = if (device == "axrpuck") "aura" else "android"
        val mode = screen.request + if (detail) "-detail" else ""
        return """{"op":"frame","text":"$mode","xr":"$platform","pairhop":1,"routes":1}"""
    }
}

private val viewerActions = setOf("request second", "request virtual", "release control")
private val deviceProofAction = Regex("proof [A-Za-z0-9_-]+ [A-Za-z0-9_-]+")

// Serialize mic, PCM and mute so a late read can't leak into a subsequent turn.
internal class Session(private val socket: WebSocket) {
    private var turn: Any? = null
    private var closed = false
    private var opened = false

    @Synchronized fun markOpen() { opened = true }

    @Synchronized fun frame(both: Boolean = false) = !closed && socket.send(
        if (both) """{"op":"frame","text":"pair"}""" else """{"op":"frame"}"""
    )

    @Synchronized fun frame(request: FrameRequest) = !closed && socket.send(request.json(Build.DEVICE))

    // View-only viewer: control requests and pointer commands never leave this boundary.
    @Synchronized fun pairhop(action: String) =
        !closed && (action in viewerActions || deviceProofAction.matches(action)) &&
            socket.send("""{"op":"pairhop","text":"$action"}""")

    @Synchronized fun start(token: Any): Boolean {
        if (closed || turn != null || !socket.send("""{"op":"mic"}""")) return false
        turn = token
        return true
    }

    @Synchronized fun audio(token: Any, samples: ShortArray, count: Int): Boolean {
        if (turn !== token || count !in 1..minOf(samples.size, 480)) return false
        if (socket.queueSize() >= 3840) return true // Drop stale audio under backpressure.
        val pcm = ByteArray(count * 2)
        repeat(count) {
            pcm[it * 2] = samples[it].toByte()
            pcm[it * 2 + 1] = (samples[it].toInt() shr 8).toByte()
        }
        return socket.send(pcm.toByteString())
    }

    @Synchronized fun mute() {
        if (turn == null) return
        turn = null
        if (!socket.send("""{"op":"mute"}""")) socket.cancel()
    }

    @Synchronized private fun abort() {
        closed = true
        turn = null
        socket.cancel()
    }

    @Synchronized fun close() {
        if (closed) return
        // close() before the upgrade only queues a frame and leaves the dial running.
        if (!opened) return abort()
        closed = true
        mute()
        // Flush mute before closing. OkHttp bounds the close handshake to two seconds.
        if (!socket.close(1000, null)) socket.cancel()
    }
}
