// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.app.AlertDialog
import android.app.Instrumentation
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Rect
import android.net.Uri
import android.os.Bundle
import android.os.PersistableBundle
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.inspector.WindowInspector
import android.widget.Button
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import androidx.lifecycle.Lifecycle
import java.io.File
import java.util.Base64

// Only for a disposable emulator with an empty vault and the loopback demo.
class DemoCheck : Instrumentation() {
    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        start()
    }

    private fun <T> find(view: View, match: (View) -> T?): T? {
        match(view)?.let { return it }
        if (view is ViewGroup) for (index in 0 until view.childCount) {
            find(view.getChildAt(index), match)?.let { return it }
        }
        return null
    }

    private fun find(view: View, label: String) =
        find(view) {
            (it as? Button)?.takeIf { button ->
                button.text.startsWith(label) || button.contentDescription?.startsWith(label) == true
            }
        }

    // Return UI failures to the instrumentation thread so the fixture is always cleaned up.
    private fun onMain(action: () -> Unit) {
        var failure: Throwable? = null
        runOnMainSync { failure = runCatching(action).exceptionOrNull() }
        failure?.let { throw it }
    }

    private fun await(message: () -> String, condition: () -> Boolean) {
        repeat(100) {
            var ready = false
            onMain { ready = condition() }
            if (ready) return
            SystemClock.sleep(100)
        }
        error(message())
    }

    private fun waitFor(activity: Activity, label: String, click: Boolean = false) =
        await({ "Missing $label" }) {
            val button = find(activity.window.decorView, label)
            if (button == null || !button.isEnabled || !button.isShown) false
            else {
                if (click) button.performClick()
                true
            }
        }

    // Notification checks need the permission on Android 13 and newer. See the Android README.
    private val notifications by lazy { targetContext.getSystemService(NotificationManager::class.java) }

    private fun sessionNotification() =
        notifications.activeNotifications.singleOrNull { it.id == SessionNotification.ID }?.notification

    private fun awaitNotification(message: String, condition: (Notification?) -> Boolean) {
        if (notifications.areNotificationsEnabled()) await({ message }) { condition(sessionNotification()) }
    }

    // Uses the notification action when it can be posted, the in-app button otherwise.
    private fun pressAction(activity: Activity, label: String) {
        if (!notifications.areNotificationsEnabled()) return waitFor(activity, label, true)
        awaitNotification("Notification lacked $label") { shown ->
            shown?.actions?.any { it.title.toString() == label } == true
        }
        checkNotNull(sessionNotification()).actions.single { it.title.toString() == label }.actionIntent.send()
    }

    private fun paste(activity: Activity, text: String) {
        val clipboard = activity.getSystemService(ClipboardManager::class.java)
        await({ "Pairing window did not have clipboard access" }) { activity.hasWindowFocus() }
        try {
            onMain {
                val clip = ClipData.newPlainText("Synthetic invitation", text)
                clip.description.extras = PersistableBundle().apply {
                    putBoolean("android.content.extra.IS_SENSITIVE", true)
                }
                clipboard.setPrimaryClip(clip)
            }
            waitFor(activity, "Paste R1 invitation", true)
        } finally {
            onMain { clipboard.clearPrimaryClip() }
        }
    }

    private fun waitForSaveDialog(click: Boolean = false) =
        await({ "Missing Save computer confirmation" }) {
            WindowInspector.getGlobalWindowViews().any { window ->
                val title = find(window) {
                    (it as? TextView)?.takeIf { label -> label.text.toString() == "Save computer?" }
                }
                val save = find(window, "Save")
                if (title?.isShown != true || save == null || !save.isShown || !save.isEnabled) false
                else {
                    if (click) save.performClick()
                    true
                }
            }
        }

    private fun checkClipboardPairing(activity: Activity, vault: Vault, peer: Peer): String {
        waitFor(activity, "Pair a computer", true)
        paste(activity, "https://example.invalid/")
        await({ "Missing invalid invitation message" }) {
            find(activity.window.decorView) {
                (it as? TextView)?.takeIf { label ->
                    label.isShown && label.text.startsWith("Use the complete private R1 code.")
                }
            } != null
        }
        check(vault.load().isEmpty()) { "Invalid clipboard content was saved" }

        paste(activity, peer.invitation)
        waitForSaveDialog()
        check(vault.load().isEmpty()) { "Invitation was saved before confirmation" }
        waitForSaveDialog(click = true)
        waitFor(activity, peer.name)
        check(vault.load().single().invitation == peer.invitation) { "Invitation did not survive a vault read" }

        val newName = "Re-paired Test Mac"
        val fields = peer.invitation.split(':').toMutableList()
        fields[3] = Base64.getUrlEncoder().withoutPadding().encodeToString(newName.encodeToByteArray())
        val updated = fields.joinToString(":")
        waitFor(activity, "Pair a computer", true)
        paste(activity, updated)
        waitForSaveDialog()
        check(vault.load().single().invitation == peer.invitation) { "Existing invitation changed before confirmation" }
        waitForSaveDialog(click = true)
        waitFor(activity, newName)
        check(vault.load().single().invitation == updated) { "Re-pairing did not replace the existing invitation" }
        return newName
    }

    private fun startSession(activity: MainActivity, peer: String, expectedMic: Boolean,
                             setMic: Boolean? = null, interruptMicStart: Boolean = false) {
        waitFor(activity, peer, true)
        await({ "Session setup lacked a focused Start with mic on switch" }) {
            activity.hasWindowFocus() &&
                find(activity.window.decorView) { it as? Switch }?.isShown == true
        }
        onMain {
            val choice = checkNotNull(find(activity.window.decorView) { it as? Switch })
            check(choice.text == "Start with mic on" && choice.isChecked == expectedMic) {
                "Incorrect saved microphone preference"
            }
            if (setMic != null) choice.isChecked = setMic
        }
        if (interruptMicStart) {
            onMain {
                check(find(activity.window.decorView, "Start session")?.performClick() == true)
                activity.onTopResumedActivityChanged(false)
            }
            await({ "The interrupted microphone start was not explained" }) {
                find(activity.window.decorView) { view ->
                    (view as? TextView)?.takeIf { it.text == "Mic stayed off. Tap Unmute." && it.isShown }
                } != null
            }
            onMain { activity.onTopResumedActivityChanged(true) }
            waitFor(activity, "Unmute")
        } else {
            waitFor(activity, "Start session", true)
            waitFor(activity, if (setMic ?: expectedMic) "Mute" else "Unmute")
        }
    }

    private fun checkSavedWorkspace(activity: Activity) {
        await({ "Display and Fill choices did not survive reconnect" }) {
            val root = activity.window.decorView
            find(root, "Main")?.isSelected == true && find(root, "Fill")?.isSelected == true
        }
        await({ "Zoom did not survive reconnect" }) {
            find(activity.window.decorView) { it as? Desktop }?.viewport?.zoom == 1.4f
        }
        waitFor(activity, "Fit", true)
        waitFor(activity, "Both", true)
    }

    private fun checkLiveLayout(activity: Activity, listing: Listing) {
        waitFor(activity, "Both")
        onMain {
            val root = activity.window.decorView
            val rows = listOf(
                "displays" to listOf("Both", "Main", "Second"),
                "zoom-controls" to listOf("−", "Fit", "+", "Fill"),
                "session-actions" to listOf("Hide controls", "Unmute", "Disconnect"),
            )
            val screen = Rect()
            check(root.getGlobalVisibleRect(screen))
            val allBounds = mutableListOf<Rect>()
            check(find(root, "Open second window")?.isShown == true)
            check(find(root, "Glance") == null)
            check(listOf("Control", "Stop control", "Choose control display", "Request Mac control",
                "Trackpad", "Click", "Drag").none { find(root, it)?.text?.startsWith(it) == true ||
                find(root, it)?.contentDescription == it }) { "A remote control affordance is present" }
            for ((tag, labels) in rows) {
                val group = checkNotNull(root.findViewWithTag<View>(tag)) { "Missing $tag group" }
                var previous: Rect? = null
                for (label in labels) {
                    val button = checkNotNull(find(group, label)) { "Missing $label in $tag" }
                    val bounds = Rect()
                    check(button.getGlobalVisibleRect(bounds) && screen.contains(bounds) &&
                        bounds.width() == button.width && bounds.height() == button.height) {
                        "$label is clipped"
                    }
                    if (button.text.isNotEmpty()) {
                        val line = button.layout
                        check(line != null && line.lineCount == 1 && line.getEllipsisCount(0) == 0 &&
                            button.paint.measureText(button.text.toString()) <=
                                button.width - button.totalPaddingLeft - button.totalPaddingRight + 1) {
                            "$label does not fit on one line"
                        }
                    } else {
                        check(button.compoundDrawables.any { it != null }) { "$label has no icon" }
                    }
                    previous?.let {
                        check(it.top == bounds.top && it.height() == bounds.height() &&
                            (it.right <= bounds.left || bounds.right <= it.left)) {
                            "$label is misaligned in $tag"
                        }
                    }
                    check(allBounds.none { Rect.intersects(it, bounds) }) { "$label overlaps another control" }
                    previous = bounds
                    allBounds += bounds
                }
            }
            listing.screen("live")
        }
    }

    private fun checkResizeAndToolsInteraction(activity: Activity) {
        val original = Configuration(activity.resources.configuration)
        lateinit var tools: ScrollView
        val start = SystemClock.uptimeMillis()
        onMain {
            val root = activity.window.decorView
            fun groupsShareRow(): Boolean {
                val displays = checkNotNull(root.findViewWithTag<View>("displays"))
                val modes = checkNotNull(root.findViewWithTag<View>("zoom-controls"))
                return (displays.parent as View).parent === (modes.parent as View).parent &&
                    ((displays.parent as View).parent as View).parent is android.widget.LinearLayout
            }
            activity.onConfigurationChanged(Configuration(original).apply {
                screenWidthDp = 720
                fontScale = 1f
            })
            check(groupsShareRow()) { "Wide viewer did not place control groups side by side" }
            activity.onConfigurationChanged(Configuration(original).apply { screenWidthDp = 320 })
            check(!groupsShareRow()) { "Narrow viewer did not stack the control groups" }
            activity.onConfigurationChanged(original)
            val displays = checkNotNull(root.findViewWithTag<View>("displays"))
            var parent = displays.parent
            while (parent != null && parent !is ScrollView) parent = parent.parent
            tools = checkNotNull(parent as? ScrollView) { "Controls are missing their scroll container" }
            val down = MotionEvent.obtain(start, start, MotionEvent.ACTION_DOWN, 1f, 1f, 0)
            try { tools.dispatchTouchEvent(down) } finally { down.recycle() }
        }
        try {
            SystemClock.sleep(3300)
            onMain { check(tools.isShown) { "Controls hid during a touch on the scroll panel" } }
        } finally {
            onMain {
                val cancel = MotionEvent.obtain(start, SystemClock.uptimeMillis(), MotionEvent.ACTION_CANCEL, 1f, 1f, 0)
                try { tools.dispatchTouchEvent(cancel) } finally { cancel.recycle() }
            }
        }
    }

    private fun checkDisplays(activity: Activity) {
        // Inspect the displayed bitmap in the debug viewer without exposing it in the app API.
        val image = Desktop::class.java.getDeclaredField("image").apply { isAccessible = true }
        fun waitForDisplay(label: String, width: Int, height: Int = 500) {
            var observed = "no bitmap"
            await({ "Expected $label selected with ${width}x$height. Last frame: $observed" }) {
                val root = activity.window.decorView
                val desktop = find(root) { it as? Desktop }
                val bitmap = desktop?.let { image.get(it) as? Bitmap }
                observed = bitmap?.let { "${it.width}x${it.height}" } ?: "no bitmap"
                val selected = find(root, label)?.isSelected == true
                val pixel = bitmap?.getPixel(0, 0) ?: 0
                val secondary = android.graphics.Color.red(pixel) > android.graphics.Color.blue(pixel)
                selected && bitmap != null && bitmap.width == width && bitmap.height == height &&
                    secondary == (label == "Second")
            }
        }
        waitForDisplay("Both", 1616)
        waitFor(activity, "Main", true)
        waitForDisplay("Main", 800)
        // Select and zoom before the next frame can arrive. Main must stay fitted.
        onMain {
            val root = activity.window.decorView
            check(find(root, "Second")?.performClick() == true)
            check(find(root, "+")?.performClick() == true)
        }
        waitForDisplay("Second", 1600, 1000)
        waitFor(activity, "Fit", true)
        waitForDisplay("Second", 800)
        waitFor(activity, "Main", true)
        waitForDisplay("Main", 800)
        waitFor(activity, "Fill", true)
        await({ "Fill was not selected" }) { find(activity.window.decorView, "Fill")?.isSelected == true }
        waitFor(activity, "Fit", true)
        await({ "Fit left the display cropped" }) { find(activity.window.decorView, "Fill")?.isSelected == false }
        waitFor(activity, "Both", true)
        waitForDisplay("Both", 1616)
    }

    private fun checkDisplayReplacementControls(activity: Activity) {
        waitFor(activity, "Second", true)
        val field = MainActivity::class.java.getDeclaredField("live").apply { isAccessible = true }
        val onPairhop = LiveConnection::class.java.getDeclaredField("onPairhop").apply { isAccessible = true }
        val onFrame = LiveConnection::class.java.getDeclaredField("onFrame").apply { isAccessible = true }
        val image = Desktop::class.java.getDeclaredField("image").apply { isAccessible = true }
        await({ "Second frame was not displayed" }) {
            val desktop = find(activity.window.decorView) { it as? Desktop }
            val bitmap = desktop?.let { image.get(it) as? Bitmap }
            val pixel = bitmap?.getPixel(0, 0) ?: 0
            android.graphics.Color.red(pixel) > android.graphics.Color.blue(pixel)
        }
        onMain {
            val root = activity.window.decorView
            val desktop = checkNotNull(find(root) { it as? Desktop })
            val oldImage = image.get(desktop) as Bitmap
            val live = field.get(activity)
            // The stock synthetic host has no desktop permissions or Mac prompt.
            // Feed a captured bitmap and simulated PH1 state transitions to the same UI callbacks.
            @Suppress("UNCHECKED_CAST")
            val event = onPairhop.get(live) as (PairhopEvent) -> Unit
            @Suppress("UNCHECKED_CAST")
            val frame = onFrame.get(live) as (FrameRequest, Bitmap, Int?, Long) -> Unit
            val progress = checkNotNull(find(root) { it as? ProgressBar })
            fun oldFrame(generation: Int) {
                frame(FrameRequest(Screen.SECOND, false, generation), oldImage, 2, 80)
                check(desktop.visibility == View.INVISIBLE) { "A replaced second display frame was shown" }
            }

            event(PairhopEvent.READY)
            for ((status, title) in listOf(
                PairhopEvent.SKYDIVE_IDLE to "Skydive idle",
                PairhopEvent.SKYDIVE_STARTING to "Starting Skydive…",
                PairhopEvent.SKYDIVE_LISTENING to "Skydive listening",
                PairhopEvent.SKYDIVE_UNCONFIRMED to "Check Skydive on Mac"
            )) {
                event(status)
                check(find(root) { view ->
                    (view as? TextView)?.takeIf { it.text == title && it.visibility == View.VISIBLE }
                } != null) { "Wrong Skydive status for $status" }
            }
            event(PairhopEvent.SECOND_ON)
            check(find(root, "Use virtual")?.isEnabled == true)
            check(find(root, "Share second")?.isEnabled == false)
            check(progress.visibility == View.VISIBLE) { "No progress while the replaced display had no picture" }
            oldFrame(0)
            frame(FrameRequest(Screen.SECOND, false, 1), oldImage, 2, 80)
            check(desktop.visibility == View.VISIBLE) { "Current second frame was rejected" }
            check(progress.visibility == View.GONE) { "Progress stayed over the new second frame" }
            event(PairhopEvent.SECOND_OFF)
            event(PairhopEvent.VIRTUAL_ON)
            check(find(root, "Use physical")?.isEnabled == true)
            check(find(root, "Add virtual")?.isEnabled == false)
            oldFrame(1)
            event(PairhopEvent.VIRTUAL_OFF)
            event(PairhopEvent.SECOND_ON)
            check(find(root, "Use virtual")?.isEnabled == true)
        }
        waitFor(activity, "Both", true)
    }

    // A dialog takes window focus while the activity stays resumed, like another window would.
    private fun checkFocusTransfer(activity: MainActivity) {
        val microphone = MainActivity::class.java.getDeclaredField("microphone").apply { isAccessible = true }
        // A tap toggles the controls. Hide then show so the auto-hide timer always restarts.
        fun revealControls() = onMain {
            val root = activity.window.decorView
            val desktop = checkNotNull(find(root) { it as? Desktop })
            if (find(root, "Disconnect")?.isShown == true) desktop.performClick()
            desktop.performClick()
        }
        revealControls()
        waitFor(activity, "Unmute", true)
        waitFor(activity, "Mute")
        SystemClock.sleep(400)
        lateinit var dialog: AlertDialog
        onMain {
            check(microphone.get(activity) != null) { "Mic was not live before the focus transfer" }
            dialog = AlertDialog.Builder(activity).setMessage("Synthetic focus transfer").show()
        }
        try {
            await({ "The main window did not lose focus" }) { !activity.hasWindowFocus() }
            await({ "Focus transfer did not mute the mic" }) { microphone.get(activity) == null }
            onMain {
                check(activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                    "The main activity did not stay resumed"
                }
                check(find(activity.window.decorView) { view ->
                    (view as? TextView)?.takeIf { it.text == "Mic off after focus change. Tap Unmute." }
                } != null) { "The focus mute was not explained" }
            }
        } finally {
            onMain { dialog.dismiss() }
        }
        await({ "Focus did not return to the main window" }) { activity.hasWindowFocus() }
        SystemClock.sleep(500)
        onMain {
            check(microphone.get(activity) == null) { "Returning focus turned the mic on" }
        }
        revealControls()
        waitFor(activity, "Unmute")
    }

    // Session A's Disconnect can arrive late, after session B has started.
    private fun checkStaleDisconnect(activity: MainActivity, oldUri: Uri, oldIntent: PendingIntent?) {
        fun field(name: String) = MainActivity::class.java.getDeclaredField(name).apply { isAccessible = true }
        val live = field("live")
        val owner = field("sessionNotification")
        val microphone = field("microphone")
        lateinit var current: Any
        lateinit var currentOwner: Any
        onMain {
            current = checkNotNull(live.get(activity))
            currentOwner = checkNotNull(owner.get(activity))
            check(microphone.get(activity) != null) { "Mic was not live before the stale Disconnect" }
        }
        fun checkUntouched() = onMain {
            check(live.get(activity) === current && owner.get(activity) === currentOwner &&
                microphone.get(activity) != null) { "An old session's Disconnect reached the new session" }
        }
        // Closing session A cancelled its intent. Sending it may only fail or do nothing.
        try { oldIntent?.send() } catch (_: PendingIntent.CanceledException) {}
        SystemClock.sleep(500)
        checkUntouched()
        // A broadcast already in flight skips that cancellation and reaches dispatch.
        onMain { SessionNotification.dispatch(targetContext, oldUri) }
        checkUntouched()
    }

    private fun checkRecovery(activity: Activity) {
        val root = activity.window.decorView
        val active = MainActivity::class.java.getDeclaredField("session").apply { isAccessible = true }
        val socket = Session::class.java.getDeclaredField("socket").apply { isAccessible = true }
        lateinit var old: Session
        onMain { old = active.get(activity) as Session }
        // A dropped transport must never implicitly re-enable the microphone.
        (socket.get(old) as okhttp3.WebSocket).cancel()
        await({ "Viewer did not reconnect muted" }) {
            val next = active.get(activity)
            next != null && next !== old && find(root, "Unmute")?.isEnabled == true
        }
        waitFor(activity, "Both")
        SystemClock.sleep(3600)
        onMain {
            check(find(root, "Both")?.isShown != true) { "Idle toolbar stayed open" }
            find(root) { it as? Desktop }?.performClick()
        }
        waitFor(activity, "Both")
        waitFor(activity, "Unmute")
    }

    override fun onStart() {
        val result = Bundle()
        var status = Activity.RESULT_CANCELED
        val vault = Vault(targetContext)
        var seeded = false
        try {
            check(vault.load().isEmpty())
            val input = File(targetContext.filesDir, "demo")
            val peer = try { Peer.parse(input.readText()) } finally { input.delete() }
            check(peer.ip == "127.0.0.1" && peer.name == "Test Mac")
            val activity = startActivitySync(Intent(targetContext, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
            val listing = Listing(activity)
            waitFor(activity, "Pair a computer")
            onMain {
                val root = activity.window.decorView
                check(listOf("Skip tour", "Replay tour", "Try a sample desktop").none { find(root, it) != null }) {
                    "Demo entry still appears on first launch"
                }
                check(activity.packageManager.getApplicationLabel(activity.applicationInfo).toString() == "Pairhop")
                for (text in listOf("pairhop", "Pair once. Hop anywhere.")) {
                    check(find(root) { (it as? TextView)?.takeIf { label -> label.text.toString() == text } } != null) {
                        "Missing home branding: $text"
                    }
                }
                listing.screen("home")
                listing.branding()
            }
            waitFor(activity, "Pair a computer", true)
            waitFor(activity, "Scan QR code")
            waitFor(activity, "Paste R1 invitation")
            onMain { listing.screen("pair") }
            waitFor(activity, "Cancel", true)
            onMain { listing.gestures() }
            seeded = true
            val pairedName = checkClipboardPairing(activity, vault, peer)
            startSession(activity, pairedName, expectedMic = false)
            checkDisplays(activity)
            awaitNotification("Missing muted session notification") { shown ->
                shown?.extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() == "Pairhop · Connected" &&
                    shown.actions.map { it.title.toString() } == listOf("Disconnect")
            }
            checkLiveLayout(activity, listing)
            checkDisplayReplacementControls(activity)
            checkResizeAndToolsInteraction(activity)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            fun checkMessage(title: String, inject: PairhopEvent? = null) = onMain {
                if (inject != null) {
                    val live = MainActivity::class.java.getDeclaredField("live").apply { isAccessible = true }
                    val callback = LiveConnection::class.java.getDeclaredField("onPairhop").apply { isAccessible = true }
                    @Suppress("UNCHECKED_CAST")
                    val event = callback.get(live.get(activity)) as (PairhopEvent) -> Unit
                    event(inject)
                }
                val status = MainActivity::class.java.getDeclaredField("skydiveStatus").apply { isAccessible = true }
                check((status.get(activity) as TextView).text == title) { "Expected Skydive status: $title" }
            }
            val starting = "Starting Skydive… not listening yet"
            val warning = "Check Skydive on Mac"
            checkMessage(starting, PairhopEvent.SKYDIVE_UNCONFIRMED)
            SystemClock.sleep(18_000)
            checkMessage(starting, PairhopEvent.SKYDIVE_UNCONFIRMED)
            SystemClock.sleep(3_000)
            checkMessage(warning)
            pressAction(activity, "Mute")
            checkFocusTransfer(activity)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            checkMessage(starting, PairhopEvent.SKYDIVE_UNCONFIRMED)
            checkMessage("Skydive listening", PairhopEvent.SKYDIVE_LISTENING)
            checkMessage(warning, PairhopEvent.SKYDIVE_UNCONFIRMED)
            SystemClock.sleep(400)
            checkRecovery(activity)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            waitFor(activity, "Main", true)
            waitFor(activity, "Fill", true)
            waitFor(activity, "+", true)
            val oldSession = MainActivity::class.java.getDeclaredField("sessionNotification")
                .apply { isAccessible = true }
            val token = SessionNotification::class.java.getDeclaredField("token").apply { isAccessible = true }
            lateinit var oldUri: Uri
            onMain {
                oldUri = Uri.parse("pairhop-session://${token.get(oldSession.get(activity))}/disconnect")
            }
            awaitNotification("Notification lacked Disconnect") { shown ->
                shown?.actions?.any { it.title.toString() == "Disconnect" } == true
            }
            val oldIntent = sessionNotification()?.actions
                ?.singleOrNull { it.title.toString() == "Disconnect" }?.actionIntent
            pressAction(activity, "Disconnect")
            awaitNotification("Notification survived Disconnect") { it == null }
            startSession(activity, pairedName, expectedMic = false, setMic = true)
            checkSavedWorkspace(activity)
            checkStaleDisconnect(activity, oldUri, oldIntent)
            waitFor(activity, "Disconnect", true)
            startSession(activity, pairedName, expectedMic = true, interruptMicStart = true)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            onMain { activity.moveTaskToBack(true) }
            var disconnected = false
            for (attempt in 1..100) {
                onMain {
                    disconnected = find(activity.window.decorView, pairedName) != null
                }
                if (disconnected) break
                SystemClock.sleep(100)
            }
            check(disconnected) { "Connection persisted in background" }
            awaitNotification("Notification survived backgrounding") { it == null }
            status = Activity.RESULT_OK
            result.putString("stream", "PASS: display JPEGs Both 1616x500, Main 800x500, Both 1616x500\n" +
                "PASS: live layout, canvas gestures, vault, mic, mute, muted recovery, auto-hide, background\n" +
                "PASS: Scan QR visibility, invalid clipboard, paste confirmation, re-pair\n" +
                "PASS: simulated second display swap, stale frame rejection and Skydive status\n" +
                "PASS: per-computer mic preference, interrupted mic start, display, Fill and zoom restore")
        } catch (e: Throwable) {
            result.putString("stream", "Failed: " + (e.message ?: e.javaClass.simpleName))
        } finally {
            if (seeded) vault.save(emptyList())
            finish(status, result)
        }
    }
}
