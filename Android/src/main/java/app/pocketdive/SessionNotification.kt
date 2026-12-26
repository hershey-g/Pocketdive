// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.Manifest.permission.POST_NOTIFICATIONS
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.UUID

internal enum class SessionPhase(val title: String) {
    CONNECTING("Connecting…"), LOADING("Loading desktop…"), RETRYING("Reconnecting…"), CONNECTED("Connected")
}

// Connected means a frame is showing. A retry stays a retry until its first frame.
internal fun sessionPhase(showing: Boolean, reconnecting: Boolean, opened: Boolean) = when {
    showing -> SessionPhase.CONNECTED
    reconnecting -> SessionPhase.RETRYING
    opened -> SessionPhase.LOADING
    else -> SessionPhase.CONNECTING
}

// Deliberately no unmute: the mic only turns on from the app.
internal enum class SessionAction(val path: String, val label: String) {
    MUTE("mute", "Mute"), DISCONNECT("disconnect", "Disconnect")
}

// "Listening" beside "Mic muted" reads as a live mic. Stop warnings still show.
internal fun notificationSkydive(state: PairhopEvent?, sending: Boolean, starting: Boolean) =
    if (!sending && state == PairhopEvent.SKYDIVE_LISTENING) "" else skydiveLabel(state, sending, starting)

// Everything the notification shows. No computer name, address or error text.
internal data class SessionStatus(val phase: SessionPhase, val sending: Boolean, val skydive: String) {
    val title: String get() = "Pairhop · ${phase.title}"
    val text: String get() = listOfNotNull(
        if (sending) "Sending mic audio" else "Mic muted",
        skydive.takeIf { phase == SessionPhase.CONNECTED && it.isNotEmpty() }
    ).joinToString(" · ")
    val actions: List<SessionAction> get() =
        if (sending) listOf(SessionAction.MUTE, SessionAction.DISCONNECT) else listOf(SessionAction.DISCONNECT)
}

// One ongoing notification for the live session. Main thread only.
internal class SessionNotification(
    private val context: Context,
    private val onMute: () -> Unit,
    private val onDisconnect: () -> Unit
) {
    private val token = UUID.randomUUID().toString()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val intents = SessionAction.entries.associateWith { action ->
        // The data URI makes each session's intents distinct. Extras alone would not.
        PendingIntent.getBroadcast(context, 0, Intent(context, SessionActionReceiver::class.java)
            .setData(Uri.parse("pairhop-session://$token/${action.path}")), PendingIntent.FLAG_IMMUTABLE)
    }
    private var latest: SessionStatus? = null
    private var posted: SessionStatus? = null
    private var postedAt = 0L
    private var scheduled = false
    private val flush = Runnable { post() }

    init {
        current = this
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "Live session",
            NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
    }

    // Android drops rapid updates, so space them out and always post the newest.
    fun update(status: SessionStatus) {
        if (current !== this) return
        latest = status
        if (scheduled || status == posted) return
        scheduled = true
        main.postDelayed(flush, (postedAt + UPDATE_GAP_MS - SystemClock.elapsedRealtime()).coerceAtLeast(0))
    }

    private fun post() {
        scheduled = false
        val status = latest ?: return
        if (current !== this || status == posted) return
        // Denied is fine. The session carries on and a later change tries again.
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.pairhop_mark)
            .setContentTitle(status.title)
            .setContentText(status.text)
            .setStyle(Notification.BigTextStyle().bigText(status.text))
            .setContentIntent(open)
            .setCategory(Notification.CATEGORY_STATUS)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setLocalOnly(true)
            .setProgress(0, 0, status.phase != SessionPhase.CONNECTED)
        status.actions.forEach { action ->
            val icon = if (action == SessionAction.MUTE) R.drawable.ic_controls else R.drawable.ic_disconnect
            notification.addAction(Notification.Action.Builder(
                Icon.createWithResource(context, icon), action.label, intents.getValue(action)).build())
        }
        manager.notify(ID, notification.build())
        posted = status
        postedAt = SystemClock.elapsedRealtime()
    }

    fun close() {
        main.removeCallbacks(flush)
        intents.values.forEach { it.cancel() }
        if (current !== this) return
        current = null
        manager.cancel(ID)
    }

    companion object {
        const val ID = 1
        private const val CHANNEL = "session"
        private const val UPDATE_GAP_MS = 250L
        private var current: SessionNotification? = null

        // A notification can outlive a killed process. Remove it if no session owns it.
        fun cancelLeftover(context: Context) {
            if (current == null) context.getSystemService(NotificationManager::class.java).cancel(ID)
        }

        fun dispatch(context: Context, data: Uri?) {
            val session = current ?: return cancelLeftover(context)
            // An action from an earlier session must not touch this one.
            if (data?.authority != session.token) return
            when (data.lastPathSegment) {
                SessionAction.MUTE.path -> session.onMute()
                SessionAction.DISCONNECT.path -> session.onDisconnect()
            }
        }
    }
}

class SessionActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = SessionNotification.dispatch(context, intent.data)
}
