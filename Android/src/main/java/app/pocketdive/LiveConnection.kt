// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.ProtocolException
import java.util.concurrent.Future
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException

// One in-flight frame per connection. All connection state is owned by the UI thread.
internal class LiveConnection(
    private val peer: Peer,
    private val inForeground: () -> Boolean,
    private val chooseFrame: (detailAllowed: Boolean) -> FrameRequest,
    private val onSession: (Session?) -> Unit,
    private val onFrame: (FrameRequest, Bitmap, Int?, Long) -> Unit,
    private val onStatus: (String) -> Unit,
    private val onAudioError: () -> Unit,
    private val onPairhop: (PairhopEvent) -> Unit,
    private val onEnd: (String) -> Unit,
    private val onPeerUpdate: (Peer) -> Unit = {},
    private val onSocketOpen: () -> Unit = {}
) {
    private val main = Handler(Looper.getMainLooper())
    private var active: Session? = null
    private var closed = false
    private var generation = 0
    private var shownFrame = false
    private var allowDetail = true
    private var extendedRetryWindow = false
    private var retries = 0
    // The current socket: whether it opened and showed a frame, what it last asked for.
    private var socketOpened = false
    private var socketShowedFrame = false
    private var awaitingDetail = false
    private var voiceStarting = false
    // A socket was dropped before any frame, so the host may not have let it go.
    // That includes a lost upgrade reply: the host accepted, this end never heard.
    private var hostMayHoldSession = false
    private var deadline: Runnable? = null
    private var deviceProof: Future<*>? = null
    // Addresses to try in order (last working, invite, Tailscale) and the one in use.
    private var current = peer
    private var order = peer.addresses
    private var addressIndex = 0
    var reconnecting = false
        private set

    fun start() {
        if (closed) return
        val attempt = ++generation
        socketOpened = false
        socketShowedFrame = false
        val listener = object : WebSocketListener() {
            private var metadata: Int? = null
            private var upgraded = false
            private var pairhopReady = false
            private var proofAttempted = false
            private var request: FrameRequest? = null
            private var sent = 0L

            private fun update(block: () -> Unit) {
                main.post { if (!closed && attempt == generation) block() }
            }

            private fun sendFrame() {
                val desired = chooseFrame(allowDetail)
                request = desired
                sent = SystemClock.elapsedRealtime()
                if (active?.frame(desired) == true) {
                    watchFrame(desired.detail)
                } else {
                    handleLoss("Connection lost.", desired.detail)
                }
            }

            override fun onOpen(webSocket: WebSocket, response: Response) = update {
                upgraded = true
                socketOpened = true
                active?.markOpen()
                val next = current.withPreferred(order[addressIndex])
                if (next !== current) {
                    current = next
                    onPeerUpdate(next)
                }
                order = current.addresses
                addressIndex = 0
                onSocketOpen()
                sendFrame()
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                val received = SystemClock.elapsedRealtime()
                val bitmap = decodeFrame(bytes)
                update {
                    val completed = request
                    if (bitmap == null || completed == null) {
                        end("Invalid desktop image.")
                        return@update
                    }
                    shownFrame = true
                    socketShowedFrame = true
                    hostMayHoldSession = false
                    reconnecting = false
                    retries = 0
                    extendedRetryWindow = false
                    request = null
                    onFrame(completed, bitmap, metadata, received - sent)
                    metadata = null
                    sendFrame()
                }
            }

            private fun proveDevice(text: String) {
                if (!upgraded || !pairhopReady || proofAttempted) return
                val challenge = deviceProofChallenge(text) ?: return
                val target = active ?: return
                proofAttempted = true
                deviceProof = DeviceProof.submit(peer.pin, challenge) { proof ->
                    // Keystore may finish after this socket disconnects or a retry opens a new one.
                    update { if (active === target) target.pairhop(proof) }
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) = update {
                val pairhopEvent = PairhopEvent.parse(text)
                when {
                    pairhopEvent != null -> {
                        if (pairhopEvent == PairhopEvent.READY) pairhopReady = true
                        if (!pairhopEvent.isSkydiveStatus || pairhopReady) {
                            if (pairhopEvent.isSkydiveStatus) noteVoiceStarting(pairhopEvent == PairhopEvent.SKYDIVE_STARTING)
                            onPairhop(pairhopEvent)
                        }
                    }
                    text.startsWith("PH1:") -> proveDevice(text)
                    text.startsWith("XR1:via:") -> Peer.parseRoutes(text)?.let { learned ->
                        val next = current.withRoutes(learned)
                        if (next.routes != current.routes) {
                            current = next
                            order = next.addresses
                            onPeerUpdate(next)
                        }
                    }
                    text == "XR1:2" -> metadata = 2
                    text == "XR1:1" -> metadata = 1
                    text.startsWith("Audio") -> onAudioError()
                    else -> end("Display unavailable. Check screen recording access on the computer.")
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = update {
                if (code == 1001 || code == 1012 || code == 1013) handleLoss("Connection interrupted.", request?.detail == true)
                else end("The computer ended the session.")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = update {
                if (mayHaveLostSession(t, upgraded, response != null)) hostMayHoldSession = true
                val next = nextAddress(addressIndex, order.size, upgraded, response != null)
                if (next != null) {
                    releaseSession()
                    addressIndex = next
                    onStatus("Trying another address…")
                    start()
                    return@update
                }
                val answered = addressIndex
                addressIndex = 0
                when {
                    response?.code == 401 || response?.code == 403 -> end("Invitation rejected. Pair this computer again.")
                    permanentTlsFailure(t, upgraded) -> end("Secure connection failed. Pair again if the certificate changed.")
                    response?.code == 409 -> {
                        // This address replied, so retry it rather than the one that stalled.
                        if (retriesConflict(response.code, shownFrame, hostMayHoldSession)) {
                            // Outlast the host's read deadline on the session it may still hold.
                            if (hostMayHoldSession) extendedRetryWindow = true
                            handleLoss("The computer still has an active session.", resumeAt = answered)
                        } else end("The computer already has a session. End it or wait a moment and retry.")
                    }
                    response == null && t is IOException && t !is ProtocolException ->
                        handleLoss("Connection lost.", request?.detail == true)
                    else -> end("Connection failed. Check sharing and your network.")
                }
            }
        }
        try {
            val address = order[addressIndex.coerceIn(0, order.lastIndex)]
            active = Session(connect(current, listener, address, if (order.size > 1) 4L else 8L))
            onSession(active)
            watchFrame(detail = false)
        } catch (_: Exception) {
            end("Couldn’t start a secure connection.")
        }
    }

    private fun watchFrame(detail: Boolean) {
        awaitingDetail = detail
        deadline?.let { main.removeCallbacks(it) }
        deadline = Runnable { stalled(detail) }
            .also { main.postDelayed(it, frameTimeout(detail, voiceStarting)) }
    }

    // A cold Skydive launch can slow the computer. Give the pending frame longer
    // instead of dropping the session, which would mute the mic.
    private fun noteVoiceStarting(starting: Boolean) {
        if (starting == voiceStarting) return
        voiceStarting = starting
        if (deadline != null) watchFrame(awaitingDetail)
    }

    private fun stalled(detail: Boolean) {
        val next = addressAfterStall(addressIndex, order.size, socketShowedFrame)
        if (!socketShowedFrame) hostMayHoldSession = true
        // Nothing answered yet (TCP accepted, then silence): move on now, like a failure.
        if (next != 0 && !socketOpened && inForeground()) {
            releaseSession()
            addressIndex = next
            onStatus("Trying another address…")
            start()
            return
        }
        // Opened but no frame: the host may still hold that session, so back off
        // and allow enough retries to outlast its read deadline.
        if (socketOpened && !socketShowedFrame) extendedRetryWindow = true
        handleLoss("No display received.", detail, next)
    }

    private fun handleLoss(message: String, interruptedDetail: Boolean = false, resumeAt: Int = 0) {
        addressIndex = resumeAt
        if (interruptedDetail) {
            allowDetail = false
            extendedRetryWindow = true
        }
        val retryDelay = reconnectDelay(retries, extendedRetryWindow)
        releaseSession()
        if (retryDelay == null || !inForeground()) {
            end("$message Check sharing and your network.")
            return
        }
        reconnecting = true
        onStatus("Reconnecting • ${++retries}/3")
        main.postDelayed({
            if (inForeground()) start()
            else end("Connection ended when the app left the foreground.")
        }, retryDelay)
    }

    private fun releaseSession() {
        ++generation
        voiceStarting = false
        deviceProof?.cancel(true)
        deviceProof = null
        main.removeCallbacksAndMessages(null)
        deadline = null
        // The UI stops capture before closing the socket and clears any pending mic permission.
        onSession(null)
        active?.close()
        active = null
    }

    fun close() {
        if (closed) return
        closed = true
        releaseSession()
    }

    private fun end(message: String) {
        close()
        onEnd(message)
    }

    private fun decodeFrame(bytes: ByteString): Bitmap? {
        if (bytes.size !in 1..8_388_608) return null
        val data = bytes.toByteArray()
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
        if (bounds.outMimeType != "image/jpeg" || bounds.outWidth <= 0 || bounds.outHeight <= 0 ||
            bounds.outWidth.toLong() * bounds.outHeight > 12_000_000) return null
        return BitmapFactory.decodeByteArray(data, 0, data.size)
    }
}

// After a failure before the session opened with no HTTP reply (unreachable,
// timed out, or some other device answering at a Wi-Fi address away from home),
// try the next address. An HTTP reply means the right host answered: stop there.
internal fun nextAddress(index: Int, count: Int, upgraded: Boolean, httpReply: Boolean): Int? =
    if (!upgraded && !httpReply && index + 1 < count) index + 1 else null

// Where to go after no frame arrived in time. A socket that never showed a frame
// yields to the next address; otherwise start again from the preferred one.
internal fun addressAfterStall(index: Int, count: Int, showedFrame: Boolean): Int =
    if (!showedFrame && index + 1 < count) index + 1 else 0

internal fun retriesConflict(status: Int, shownFrame: Boolean, hostMayHoldSession: Boolean): Boolean =
    status == 409 && (shownFrame || hostMayHoldSession)

// The request may have reached the host and upgraded there. A refused or
// unroutable connection, or a failed TLS handshake, never sent it.
internal fun mayHaveLostSession(error: Throwable, upgraded: Boolean, httpReply: Boolean): Boolean =
    !httpReply && error is IOException && error !is ConnectException &&
        error !is NoRouteToHostException && !permanentTlsFailure(error, upgraded)

internal fun frameTimeout(detail: Boolean, voiceStarting: Boolean): Long =
    if (detail || voiceStarting) 23_000L else 10_000L

internal fun reconnectDelay(attempt: Int, extendedWindow: Boolean): Long? {
    // A host can hold a lost detail session until its 20-second read deadline.
    val delays = if (extendedWindow) listOf(1_000L, 5_000L, 16_000L) else listOf(1_000L, 2_500L, 5_000L)
    return delays.getOrNull(attempt)
}

internal fun permanentTlsFailure(error: Throwable, upgraded: Boolean): Boolean =
    error is SSLHandshakeException || error is SSLPeerUnverifiedException || (!upgraded && error is SSLException)
