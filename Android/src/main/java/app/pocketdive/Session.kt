// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import okhttp3.*
import okio.ByteString.Companion.toByteString
import java.net.Proxy
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext

internal fun connect(peer: Peer, listener: WebSocketListener): WebSocket {
    val trust = HostTrust(peer)
    val context = SSLContext.getInstance("TLSv1.3")
    context.init(null, arrayOf(trust), null)
    val client = OkHttpClient.Builder()
        .sslSocketFactory(context.socketFactory, trust)
        .hostnameVerifier { name, session ->
            name == peer.ip && trust.matches(session.peerCertificates.first().encoded)
        }
        .proxy(Proxy.NO_PROXY)
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .connectTimeout(8, TimeUnit.SECONDS)
        .build()
    val request = Request.Builder().url("wss://${peer.ip}:49721/session")
        .header("Authorization", "Bearer ${peer.bearer}").build()
    return client.newWebSocket(request, listener)
}

// Serialize mic, PCM and mute so a late read can't leak into a subsequent turn.
internal class Session(private val socket: WebSocket) {
    private var turn: Any? = null

    fun frame() = socket.send("""{"op":"frame"}""")

    @Synchronized fun start(token: Any): Boolean {
        if (turn != null || !socket.send("""{"op":"mic"}""")) return false
        turn = token
        return true
    }

    @Synchronized fun audio(token: Any, samples: ShortArray, count: Int): Boolean {
        if (turn !== token || count !in 1..480) return false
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

    fun close() {
        mute()
        socket.cancel() // The host also stops audio on transport loss.
    }
}
