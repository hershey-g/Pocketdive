// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.Manifest.permission.*
import android.app.AlertDialog
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.*
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.graphics.drawable.StateListDrawable
import android.net.Uri
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.view.*
import android.widget.*
import androidx.activity.ComponentActivity
import androidx.activity.addCallback
import androidx.activity.result.contract.ActivityResultContracts.RequestPermission
import androidx.core.graphics.ColorUtils
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.Lifecycle
import java.security.MessageDigest

class MainActivity : ComponentActivity() {
    private val vault by lazy { Vault(this) }
    private var computers = listOf<Peer>()
    private var scanner: Scanner? = null
    private var session: Session? = null
    private var live: LiveConnection? = null
    private var clearViewer: (() -> Unit)? = null
    private var microphone: Microphone? = null
    private var pending: Session? = null
    private var micReadyAfterPermission: Session? = null
    private var skydiveState: PairhopEvent? = null
    private var missedMicStart = false
    private var mutedForFocus = false
    private lateinit var skydiveStatus: TextView
    private var selectedComputer: Peer? = null
    private lateinit var talk: Button
    private lateinit var micStatus: TextView
    private lateinit var root: FrameLayout
    private lateinit var displayConfiguration: Configuration
    private var redrawLiveViewer: (() -> Unit)? = null
    private var updateViewerFocus: (() -> Unit)? = null
    private var topResumed = false
    private var pairing = false
    private var cameraRequestPending = false
    private val preferences by lazy { getSharedPreferences("viewer", MODE_PRIVATE) }
    private enum class Layout { STANDARD, CINEMA }
    private enum class SecondSource(val request: String) { PHYSICAL("second"), VIRTUAL("virtual") }
    private val accent = Color.rgb(18, 194, 176)
    private val ink = Color.rgb(14, 23, 48)
    private val navy = Color.rgb(20, 33, 61)
    private val muted = Color.rgb(179, 197, 206)
    private val cameraPermission = registerForActivityResult(RequestPermission()) {
        val requested = cameraRequestPending
        cameraRequestPending = false
        if (requested && pairing) {
            if (it) scan()
            else pair("Camera access denied. Allow camera access in Settings, or paste your R1 invitation.",
                cameraSettings = true)
        }
    }
    private val audioPermission = registerForActivityResult(RequestPermission()) { allowed ->
        val target = pending
        pending = null
        if (target != null && target === session) {
            if (allowed) {
                micReadyAfterPermission = target
                root.post { resumeMicAfterPermission() }
            } else notice("Microphone access denied. You can still view the desktop.")
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        displayConfiguration = Configuration(resources.configuration)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        root = FrameLayout(this).apply {
            setBackgroundColor(ink)
            ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
                val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                    WindowInsetsCompat.Type.displayCutout())
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        }
        setContentView(root)
        onBackPressedDispatcher.addCallback(this) {
            when {
                live != null -> disconnect()
                scanner != null -> pair()
                pairing || selectedComputer != null -> home()
                else -> finish()
            }
        }
        home()
    }

    private fun dp(n: Int) = (resources.displayMetrics.density * n).toInt()
    private fun notice(message: String) = Toast.makeText(this, message, Toast.LENGTH_LONG).show()
    private fun panel(horizontal: Boolean = false) = LinearLayout(this).apply {
        orientation = if (horizontal) LinearLayout.HORIZONTAL else LinearLayout.VERTICAL
        gravity = Gravity.CENTER_VERTICAL
    }
    private fun label(value: String, size: Int = 16, color: Int = muted) = TextView(this).apply {
        text = value
        textSize = size.toFloat()
        setTextColor(color)
        setPadding(0, dp(6), 0, dp(8))
        if (size >= 20) setTypeface(typeface, Typeface.BOLD)
    }

    private fun button(value: String, primary: Boolean = false, action: () -> Unit) = Button(this).apply {
        isAllCaps = false
        text = value
        textSize = 16f
        minHeight = dp(52)
        setTextColor(if (primary) ink else Color.WHITE)
        val fill = if (primary) accent else navy
        fun shape(color: Int, outline: Int? = null) = GradientDrawable().apply {
            cornerRadius = dp(16).toFloat()
            setColor(color)
            if (outline != null) setStroke(dp(2), outline)
        }
        val states = StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_focused), shape(fill, Color.WHITE))
            addState(intArrayOf(android.R.attr.state_selected), shape(fill, accent))
            addState(intArrayOf(android.R.attr.state_hovered), shape(fill, muted))
            addState(intArrayOf(), shape(fill))
        }
        background = RippleDrawable(ColorStateList.valueOf(0x40ffffff), states, null)
        setPadding(dp(8), 0, dp(8), 0)
        isFocusable = true
        setOnClickListener { action() }
    }

    private fun show(view: View) {
        root.removeAllViews()
        root.addView(view)
    }

    private fun page(title: String? = null, content: LinearLayout.() -> Unit) {
        val column = panel().apply {
            setPadding(dp(22), dp(28), dp(22), dp(20))
            if (title == null) {
                addView(panel(true).apply {
                    addView(ImageView(context).apply { setImageResource(R.drawable.mark) }, dp(52), dp(52))
                    addView(label(getString(R.string.brand_wordmark), 30, Color.WHITE).apply {
                        setPadding(dp(12), 0, 0, 0)
                        setAccessibilityHeading(true)
                    })
                })
                addView(label(getString(R.string.brand_tagline)))
            } else {
                addView(ImageView(context).apply { setImageResource(R.drawable.mark) }, dp(52), dp(52))
                addView(label(title, 30, Color.WHITE).apply { setAccessibilityHeading(true) })
            }
            content()
        }
        show(ScrollView(this).apply { addView(column) })
    }

    private fun LinearLayout.gap() = addView(Space(context), 1, dp(14))
    private fun LinearLayout.share(view: View) = addView(view, LinearLayout.LayoutParams(0, -2, 1f))
    private fun Peer.details() = (if (platform == "darwin") "Mac" else "Windows") + "  ·  " + ip

    private fun home(error: String? = null) {
        selectedComputer = null
        pairing = false
        cameraRequestPending = false
        stopScan()
        page {
            if (error != null) addView(label(error, 16, Color.rgb(255, 177, 157)))
            val vaultReadable = try {
                computers = vault.load()
                true
            } catch (_: Exception) {
                computers = emptyList()
                false
            }
            gap()
            if (!vaultReadable) {
                addView(label("Couldn’t unlock saved computers. Unlock this device and try again."))
                addView(button("Retry") { home() })
                gap()
                addView(button("Reset saved computers") { confirmVaultReset() })
            } else if (computers.isEmpty()) {
                addView(label("View your computer", 21, Color.WHITE))
                addView(label("Connect over trusted Wi-Fi or a private VPN. Mac control requires approval. Your microphone starts muted."))
            } else {
                addView(label("YOUR COMPUTERS", 13, accent))
                for (peer in computers) {
                    val row = panel(true)
                    row.share(button(peer.name + "\n" + peer.details()) { startSession(peer) })
                    row.addView(button("⋮") {
                        AlertDialog.Builder(this@MainActivity).setTitle("Forget ${peer.name}?")
                            .setMessage("This removes the invitation from this device only.")
                            .setNegativeButton("Cancel", null)
                            .setPositiveButton("Forget") { _, _ -> save(computers - peer) }.show()
                    }.apply { contentDescription = "Forget ${peer.name}" }, dp(50), dp(52))
                    addView(row)
                    gap()
                }
            }
            gap()
            if (vaultReadable) {
                addView(button("Pair a computer", true) { pair() })
                gap()
            }
            val links = panel(true)
            links.share(button("Privacy") { document("Privacy policy", "privacy.txt") })
            links.addView(Space(context), dp(8), 1)
            links.share(button("Licenses") {
                AlertDialog.Builder(this@MainActivity).setTitle("Open source licenses")
                    .setItems(arrayOf("Pairhop · GPL-3.0-only", "Android libraries · Apache 2.0")) { _, index ->
                        if (index == 0) document("Pairhop", "GPL-3.0.txt", getString(R.string.fork_credit))
                        else document("AndroidX, Kotlin, OkHttp, Okio and ZXing", "Apache-2.0.txt")
                    }.show()
            })
            addView(links)
        }
    }

    private fun startSession(peer: Peer) {
        selectedComputer = peer
        val key = workspaceKey(peer) + ".startWithMic"
        page(peer.name) {
            addView(label(peer.details()))
            gap()
            val mic = Switch(context).apply {
                text = "Start with mic on"
                textSize = 16f
                minHeight = dp(52)
                setTextColor(Color.WHITE)
                isChecked = preferences.getBoolean(key, false)
                setOnCheckedChangeListener { _, checked ->
                    preferences.edit().putBoolean(key, checked).apply()
                }
            }
            addView(mic, -1, -2)
            gap()
            addView(button("Start session", primary = true) {
                if (selectedComputer === peer && live == null && hasWindowFocus()) {
                    selectedComputer = null
                    open(peer, startWithMic = mic.isChecked)
                }
            })
            gap()
            addView(button("Back") { home() })
        }
    }

    private fun confirmVaultReset() {
        AlertDialog.Builder(this).setTitle("Reset saved computers?")
            .setMessage("This removes all saved invitations from this device. Pair each computer again to connect.")
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Reset") { _, _ ->
                val error = runCatching {
                    vault.reset()
                    preferences.edit().clear().apply()
                }.exceptionOrNull()
                home(if (error == null) null else "Couldn’t reset saved computers. Unlock this device and try again.")
            }.show()
    }

    private fun document(title: String, file: String, introduction: String? = null) {
        val text = assets.open(file).bufferedReader().use { it.readText() }
        val body = if (introduction == null) text else "$introduction\n\n$text"
        AlertDialog.Builder(this).setTitle(title).setMessage(body)
            .setPositiveButton("Close", null).show()
    }

    private fun save(updated: List<Peer>) {
        try {
            vault.save(updated)
            val removed = computers.filter { former -> updated.none { it.pin == former.pin } }
            if (removed.isNotEmpty()) {
                val editor = preferences.edit()
                val keys = preferences.all.keys
                removed.forEach { peer ->
                    val prefix = workspaceKey(peer) + "."
                    keys.filter { it.startsWith(prefix) }.forEach { editor.remove(it) }
                }
                editor.apply()
            }
            home()
        } catch (_: Exception) {
            notice("Couldn’t save changes on this device.")
        }
    }

    // Saves a computer's learned addresses without leaving the viewer.
    private fun remember(updated: Peer) {
        if (computers.none { it.pin == updated.pin }) return
        val next = computers.map { if (it.pin == updated.pin) updated else it }
        try {
            vault.save(next)
            computers = next
        } catch (_: Exception) {
            // Keep using the saved invite. The next session learns the addresses again.
        }
    }

    private fun pair(error: String? = null, cameraSettings: Boolean = false) {
        pairing = true
        stopScan()
        page("Pair a computer") {
            addView(button("Scan QR code", true) { requestScan() })
            gap()
            addView(button("Paste R1 invitation") { pasteInvitation() })
            if (error != null) addView(label(error, 16, Color.rgb(255, 177, 157)))
            if (cameraSettings) {
                gap()
                addView(button("Open app settings") {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", packageName, null)))
                })
            }
            gap()
            addView(label("On your Mac, open Private app sharing in the Pairhop menu, turn on Sharing, then choose Pair a device. For two displays, turn on Share a second display before turning on Sharing."))
            addView(label("On Windows, use the private R1 QR code from the standalone host."))
            addView(label("If your updated Mac app offers Copy R1 invitation, it copies to the Mac only. Paste here uses this device’s clipboard."))
            addView(label("Keep this reusable code private. Anyone with it can view your screen and send voice.", 15, accent))
            gap()
            addView(button("Cancel") { home() })
        }
    }

    private fun requestScan() {
        if (checkSelfPermission(CAMERA) == PackageManager.PERMISSION_GRANTED) {
            scan()
        } else if (!cameraRequestPending) {
            cameraRequestPending = true
            cameraPermission.launch(CAMERA)
        }
    }

    private fun pasteInvitation() {
        val raw = runCatching {
            val clip = getSystemService(ClipboardManager::class.java).primaryClip
            if (clip != null && clip.itemCount > 0) clip.getItemAt(0).text?.toString() else null
        }.getOrNull()
        if (raw.isNullOrBlank()) {
            pair("No text on this device’s clipboard. Copy the R1 invitation to this device, then try again.")
            return
        }
        val peer = runCatching { Peer.parse(raw) }.getOrNull()
        if (peer == null) {
            pair("Use the complete private R1 code. Browser pairing links won’t work here.")
        } else {
            review(peer)
        }
    }

    private fun review(peer: Peer) {
        pair()
        AlertDialog.Builder(this).setTitle("Save computer?")
            .setMessage("${peer.name}\n${peer.details()}\n\nCheck the name and address on your computer before saving.")
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Save") { _, _ -> save(computers.filterNot { it.pin == peer.pin } + peer) }.show()
    }

    private fun scan() {
        stopScan()
        val current = Scanner(this)
        scanner = current
        val status = label("Opening camera…").apply {
            gravity = Gravity.CENTER
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        show(panel().apply {
            addView(status)
            addView(current.view, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(button("Paste R1 invitation") { pasteInvitation() })
            addView(button("Cancel scan") { pair() })
        })
        current.start({ status.text = it }) { peer ->
            if (scanner === current) {
                if (peer == null) {
                    pair("No usable camera opened. Check camera access, try scanning again, or paste your R1 invitation.")
                } else {
                    review(peer)
                }
            }
        }
    }

    private fun stopScan() {
        scanner?.stop()
        scanner = null
    }

    private fun compactButton(value: String, action: () -> Unit) = button(value, action = action).apply {
        minHeight = dp(48)
        minimumHeight = dp(48)
        maxLines = 1
        ellipsize = android.text.TextUtils.TruncateAt.END
        includeFontPadding = false
        minimumWidth = 0
        minWidth = 0
        textSize = 14f
        setPadding(dp(6), 0, dp(6), 0)
    }

    private fun Button.setActionIcon(icon: Int, description: String) {
        text = ""
        textSize = 0f
        contentDescription = description
        tooltipText = description
        setCompoundDrawablesWithIntrinsicBounds(0, icon, 0, 0)
        val iconHeight = compoundDrawables[1]?.intrinsicHeight ?: 0
        setPadding(dp(8), (dp(48) - iconHeight) / 2, dp(8), 0)
    }

    private fun controlRow(id: String, actions: List<Button>, buttonHeight: Int = -2) = panel(true).apply {
        tag = id
        isBaselineAligned = false
        actions.forEachIndexed { index, action ->
            addView(action, LinearLayout.LayoutParams(0, buttonHeight, 1f).apply {
                if (index > 0) marginStart = dp(8)
            })
        }
    }

    private fun controlGroup(title: String, id: String, actions: List<Button>) = panel().apply {
        addView(label(title, 13).apply { isAccessibilityHeading = true })
        addView(controlRow(id, actions), -1, -2)
    }

    private fun workspaceKey(peer: Peer): String =
        android.util.Base64.encodeToString(
            MessageDigest.getInstance("SHA-256").digest(peer.pin.encodeToByteArray()),
            android.util.Base64.URL_SAFE or android.util.Base64.NO_WRAP or android.util.Base64.NO_PADDING)

    private fun mainHasFocus() = topResumed && hasWindowFocus() &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        window.decorView.windowVisibility == View.VISIBLE

    private fun open(peer: Peer, startWithMic: Boolean) {
        val desktop = Desktop(this)
        val key = workspaceKey(peer)
        val savedScreen = preferences.getString("$key.screen", null)
        val savedLayout = preferences.getString("$key.layout", null)
        var screen = Screen.entries.firstOrNull { it.name == savedScreen } ?: Screen.BOTH
        var layout = Layout.entries.firstOrNull { it.name == savedLayout } ?: Layout.STANDARD
        val availability = DisplayAvailability()
        missedMicStart = false
        mutedForFocus = false
        var startMicOnFirstFrame = startWithMic
        var preferSecondWindow = preferences.getBoolean("$key.split", false)
        var restoreAttempted = false
        var presented = screen
        var displayedFrame = false
        var connected = false
        var pairhopReady = false
        var requestedScreen: Screen? = null
        var controlGranted = false
        var releasingControl = false
        var requestingDisplay: String? = null
        var secondGeneration = 0
        var secondSource: SecondSource? = null
        var quality = "Connecting…"
        var latency: Double? = null
        var normalLatency: Long? = null
        var frameWidthPerHeight = 0f
        var lastStatusUpdate = 0L
        var toolsVisible = true
        var touchingTools = false
        var screenButtons = emptyMap<Screen, Button>()
        lateinit var tools: View
        lateinit var qualityLabel: TextView
        lateinit var toolsButton: Button
        lateinit var cinema: Button
        lateinit var remotelyControl: Button
        lateinit var displayHint: TextView
        lateinit var secondWindowButton: Button
        lateinit var secondDisplay: Button
        lateinit var virtualDisplay: Button
        lateinit var displayActions: View
        val splitFrames = SplitFrames()
        var sideClosed: (userRequested: Boolean) -> Unit = {}
        val side = SideWindow(this) { userRequested -> sideClosed(userRequested) }

        fun frameScreen() = if (side.active || (screen == Screen.SECOND && !availability.secondUsable)) {
            Screen.MAIN
        } else screen
        fun viewport(name: String): Desktop.Viewport {
            val base = "$key.$name"
            fun number(field: String, default: Float) = preferences.getFloat("$base.$field", default)
                .takeIf { it.isFinite() } ?: default
            return Desktop.Viewport(
                zoom = number("zoom", 1f).coerceIn(1f, 6f), panX = number("x", 0f), panY = number("y", 0f),
                previousZoom = number("lastZoom", 1f).coerceIn(1f, 6f),
                previousPanX = number("lastX", 0f), previousPanY = number("lastY", 0f),
                workspaceX = number("workspaceX", 0f), workspaceY = number("workspaceY", 0f))
        }
        val views = Screen.entries.associateWith { viewport(it.name) }.toMutableMap()
        side.viewport = viewport("sideWindow")
        fun saveView() {
            val edit = preferences.edit().putString("$key.screen", screen.name)
                .putString("$key.layout", layout.name).putBoolean("$key.split", preferSecondWindow)
            fun putViewport(name: String, view: Desktop.Viewport) {
                val base = "$key.$name"
                edit.putFloat("$base.zoom", view.zoom).putFloat("$base.x", view.panX).putFloat("$base.y", view.panY)
                    .putFloat("$base.lastZoom", view.previousZoom).putFloat("$base.lastX", view.previousPanX)
                    .putFloat("$base.lastY", view.previousPanY)
                    .putFloat("$base.workspaceX", view.workspaceX).putFloat("$base.workspaceY", view.workspaceY)
            }
            views.forEach { (option, view) -> putViewport(option.name, view) }
            putViewport("sideWindow", side.viewport)
            edit.apply()
        }
        val saveLater = Runnable { saveView() }
        fun scheduleSave() {
            root.removeCallbacks(saveLater)
            root.postDelayed(saveLater, 350)
        }

        side.onViewportChanged = { scheduleSave() }

        fun mainCanPoint() = mainHasFocus() && displayedFrame && desktop.isShown && presented == frameScreen()
        fun sideCanPoint() = side.active && side.hasFocus && side.hasFrame
        fun canPointAt(target: Screen, sideWindow: Boolean) = connected && pairhopReady &&
            requestingDisplay == null && if (sideWindow) target == Screen.SECOND && sideCanPoint()
            else target != Screen.BOTH && target == frameScreen() && mainCanPoint()

        fun forwardPointer(sideWindow: Boolean, gesture: DesktopPointer) {
            val target = if (sideWindow) Screen.SECOND else frameScreen()
            if (controlGranted && controlCovers(requestedScreen, target, side.active) &&
                canPointAt(target, sideWindow)) session?.pointer(target, gesture)
        }
        val mainPointer: (DesktopPointer) -> Unit = { forwardPointer(false, it) }
        val sidePointer: (DesktopPointer) -> Unit = { forwardPointer(true, it) }

        fun syncControls() {
            for ((option, control) in screenButtons) {
                control.isSelected = option == frameScreen()
                control.isEnabled = (!side.active || option == Screen.MAIN) &&
                    (option != Screen.SECOND || availability.count == 2)
                control.alpha = if (control.isEnabled) 1f else 0.42f
            }
            cinema.isSelected = layout == Layout.CINEMA
            val toolsVisibility = if (toolsVisible) View.VISIBLE else View.GONE
            if (tools.visibility != toolsVisibility) {
                tools.visibility = toolsVisibility
                desktop.trackpadObstructionsChanged()
            }
            toolsButton.contentDescription = if (toolsVisible) "Hide controls" else "Show controls"
            qualityLabel.text = quality
            val mainScreen = frameScreen()
            desktop.onPointer = mainPointer.takeIf {
                controlGranted && controlCovers(requestedScreen, mainScreen, side.active) &&
                    canPointAt(mainScreen, sideWindow = false)
            }
            val localControlLabel = when {
                controlGranted -> "Stop control"
                requestedScreen != null -> "Cancel request"
                frameScreen() == Screen.BOTH -> "Choose control display"
                else -> "Control"
            }
            remotelyControl.text = localControlLabel
            remotelyControl.isSelected = controlGranted
            val controlAvailable = connected && requestingDisplay == null && !releasingControl
            remotelyControl.isEnabled = controlAvailable
            side.updateControl(
                label = localControlLabel,
                enabled = controlAvailable && (controlGranted || requestedScreen != null || side.hasFrame),
                active = controlGranted,
                sender = sidePointer.takeIf {
                    controlGranted && controlCovers(requestedScreen, Screen.SECOND, side.active) &&
                        canPointAt(Screen.SECOND, sideWindow = true)
                }
            )
            remotelyControl.contentDescription = when {
                controlGranted -> "Stop controlling the Mac"
                requestedScreen != null -> "Cancel Mac control request"
                frameScreen() == Screen.BOTH -> "Choose which Mac display to control"
                else -> "Request Mac control"
            }
            secondWindowButton.text = if (side.active) "Close second window" else "Open second window"
            secondWindowButton.isSelected = side.active
            secondWindowButton.isEnabled = connected || side.active
            displayActions.visibility = if (pairhopReady) View.VISIBLE else View.GONE
            val virtualShared = secondSource == SecondSource.VIRTUAL
            val hasSecond = availability.count == 2
            secondDisplay.isEnabled = connected && requestingDisplay == null && (!hasSecond || virtualShared)
            virtualDisplay.isEnabled = connected && requestingDisplay == null && (!hasSecond || !virtualShared)
            secondDisplay.text = when {
                requestingDisplay == "second" -> "Requested…"
                hasSecond && virtualShared -> "Use physical"
                else -> "Share second"
            }
            virtualDisplay.text = when {
                requestingDisplay == "virtual" -> "Requested…"
                hasSecond && !virtualShared -> "Use virtual"
                else -> "Add virtual"
            }
            displayHint.text = when {
                side.active -> "Main is here. Focus the Second window to control its display."
                screen == Screen.BOTH && availability.count == 2 ->
                    "Select Main or Second to control it. Use Open second window to give each display its own window."
                availability.count == 2 && virtualShared -> "Virtual display shared. Use physical to switch with Mac approval."
                availability.count == 2 && pairhopReady -> "Use virtual to replace the shared second display with Mac approval."
                availability.count == 2 -> ""
                pairhopReady -> "Use Share second or Add virtual to get a second display."
                else -> "Share a second display on your Mac to open a second window."
            }
            displayHint.visibility = if (displayHint.text.isEmpty()) View.GONE else View.VISIBLE
            talk.isEnabled = connected
            talk.alpha = if (connected) 1f else 0.55f
            updateMicStatus()
        }
        val hideTools = object : Runnable {
            override fun run() {
                if (!connected) return
                if (touchingTools || tools.hasFocus() || (getSystemService(android.view.accessibility.AccessibilityManager::class.java)
                        ?.isTouchExplorationEnabled == true)) {
                    root.postDelayed(this, 3_000)
                    return
                }
                toolsVisible = false
                syncControls()
            }
        }
        fun refreshToolsTimeout() {
            root.removeCallbacks(hideTools)
            if (toolsVisible && connected) root.postDelayed(hideTools, 3_000)
        }
        fun setTools(visible: Boolean = true) {
            toolsVisible = visible
            syncControls()
            refreshToolsTimeout()
        }
        fun releaseControl(notifyHost: Boolean = true) {
            val needsRelease = requestedScreen != null || controlGranted
            requestedScreen = null
            controlGranted = false
            desktop.onPointer = null
            if (needsRelease && notifyHost) releasingControl = session?.pairhop("release control") == true
            if (!notifyHost) releasingControl = false
            syncControls()
        }

        fun requestControl(target: Screen, sideWindow: Boolean) {
            when {
                if (sideWindow) !side.hasFocus else !mainHasFocus() -> return
                controlGranted || requestedScreen != null -> releaseControl()
                !pairhopReady -> notice("Update Pairhop on your Mac to use remote control.")
                releasingControl -> return
                canPointAt(target, sideWindow) && session?.pairhop("request control") == true -> {
                    requestedScreen = target
                    notice("Approve the control request on your Mac.")
                    syncControls()
                }
                else -> notice("Wait for the ${target.label.lowercase()} display before requesting control.")
            }
        }

        // A freeform focus change can report the old window losing focus before the new one gains it.
        // Input is disabled immediately in the old window and the grant is revoked if neither gains focus.
        val revokeWithoutFocus = Runnable {
            if (!mainHasFocus() && !side.hasFocus) releaseControl()
        }
        fun updateWindowFocus() {
            root.removeCallbacks(revokeWithoutFocus)
            // Unlike control, the mic never follows focus to the second window.
            if (mustMuteForFocus(microphone != null, mainHasFocus())) {
                mutedForFocus = true
                mute()
            }
            syncControls()
            if (!mainHasFocus() && !side.hasFocus) {
                if (side.active) root.postDelayed(revokeWithoutFocus, 350)
                else revokeWithoutFocus.run()
            }
        }
        side.onStateChanged = { updateWindowFocus() }
        side.onControl = { requestControl(Screen.SECOND, sideWindow = true) }

        fun invalidateSecond() {
            ++secondGeneration
            side.clearFrame()
            if (presented == Screen.SECOND) {
                displayedFrame = false
                desktop.onPointer = null
                desktop.visibility = View.INVISIBLE
            }
        }

        fun requestDisplay(kind: String) {
            if (!mainHasFocus() || !connected || !pairhopReady || requestingDisplay != null) return
            releaseControl()
            if (session?.pairhop("request $kind") == true) {
                requestingDisplay = kind
                notice("Approve the display request on your Mac.")
                setTools()
            }
        }

        fun choose(option: Screen) {
            if (side.active && option != Screen.MAIN) return
            if (option != screen) releaseControl()
            screen = option
            if (screen == Screen.SECOND) availability.retrySecond()
            if (screen == Screen.BOTH && layout == Layout.CINEMA) layout = Layout.STANDARD
            desktop.setCinema(layout == Layout.CINEMA)
            scheduleSave()
            setTools()
        }
        fun closeSecondWindow(userRequested: Boolean) {
            if (userRequested) {
                preferSecondWindow = false
                scheduleSave()
            }
            splitFrames.reset()
            releaseControl()
            setTools()
        }
        fun openSecondWindow(): Boolean {
            if (!side.open()) return false
            releaseControl()
            splitFrames.reset()
            availability.retrySecond()
            if (presented != Screen.MAIN) desktop.visibility = View.INVISIBLE
            return true
        }
        fun toggleSecondWindow() {
            if (side.active) {
                side.close(userRequested = true)
                return
            }
            if (!mainHasFocus() || !connected) return
            if (availability.count != 2) {
                notice(if (pairhopReady) "Choose Share second or Add virtual and approve on your Mac."
                    else "Turn on Share a second display on your Mac, or update the Mac companion.")
                setTools()
                return
            }
            restoreAttempted = true
            if (openSecondWindow()) {
                preferSecondWindow = true
                scheduleSave()
                setTools()
            } else {
                notice("Separate windows aren’t available here. Choose Second or Both to view both displays.")
            }
        }
        sideClosed = { closeSecondWindow(it) }
        // Button presses belong to the selected screen even while the previous JPEG is still visible.
        fun editSelectedViewport(editCanvas: () -> Unit, editPending: (Desktop.Viewport) -> Desktop.Viewport) {
            val target = frameScreen()
            if (displayedFrame && target == presented) {
                editCanvas()
            } else {
                views[target] = editPending(views.getValue(target))
                scheduleSave()
            }
            setTools()
        }
        fun zoomSelection(factor: Float) {
            editSelectedViewport({ desktop.zoomBy(factor) }) { it.zoomFromCenter(factor) }
        }
        fun applyLayout(target: Layout) {
            layout = if (layout == target) Layout.STANDARD else target
            if (layout == Layout.CINEMA && screen == Screen.BOTH) screen = Screen.MAIN
            desktop.setCinema(layout == Layout.CINEMA)
            scheduleSave()
            setTools()
        }

        fun render() {
            qualityLabel = label(quality, 13, Color.WHITE).apply {
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
            }
            val fit = compactButton("Fit") {
                if (layout == Layout.CINEMA) {
                    layout = Layout.STANDARD
                    desktop.setCinema(false)
                    scheduleSave()
                }
                editSelectedViewport({ desktop.reset() }) { it.fitted().copy(workspaceX = 0f, workspaceY = 0f) }
            }
            val zoomOut = compactButton("−") { zoomSelection(0.8f) }.apply {
                contentDescription = "Zoom out"
            }
            val zoomIn = compactButton("+") { zoomSelection(1.4f) }.apply {
                contentDescription = "Zoom in"
            }
            screenButtons = Screen.entries.associateWith { option ->
                compactButton(option.label) { choose(option) }
            }
            cinema = compactButton("Fill") { applyLayout(Layout.CINEMA) }

            val controlGroups = listOf(
                controlGroup("Displays", "displays", screenButtons.values.toList()),
                controlGroup("View", "zoom-controls", listOf(zoomOut, fit, zoomIn, cinema)),
            )
            secondWindowButton = compactButton("Open second window") { toggleSecondWindow() }
            displayHint = label("", 13)
            secondDisplay = compactButton("Share second") { requestDisplay("second") }
            virtualDisplay = compactButton("Add virtual") { requestDisplay("virtual") }
            displayActions = controlGroup("More displays", "display-requests", listOf(secondDisplay, virtualDisplay))
            val wide = displayConfiguration.screenWidthDp >= 680 && displayConfiguration.fontScale <= 1.3f
            val content = panel().apply {
                setPadding(dp(12), dp(8), dp(12), dp(12))
                addView(panel(true).apply {
                    share(label(peer.name, 16, Color.WHITE).apply {
                        maxLines = 1
                        setTypeface(typeface, Typeface.BOLD)
                        ellipsize = android.text.TextUtils.TruncateAt.END
                    })
                    addView(qualityLabel)
                })
                if (wide) {
                    addView(panel(true).apply {
                        controlGroups.forEachIndexed { index, group ->
                            addView(group, LinearLayout.LayoutParams(0, -2, if (index == 0) 3f else 4f).apply {
                                if (index > 0) marginStart = dp(16)
                            })
                        }
                    })
                } else {
                    controlGroups.forEach { addView(it, -1, -2) }
                }
                addView(secondWindowButton, -1, -2)
                addView(displayActions, -1, -2)
                addView(displayHint, -1, -2)
            }
            val maxToolsHeight = dp((displayConfiguration.screenHeightDp - 152).coerceAtLeast(96))
            touchingTools = false
            tools = object : ScrollView(this) {
                override fun dispatchTouchEvent(event: MotionEvent): Boolean {
                    when (event.actionMasked) {
                        MotionEvent.ACTION_DOWN -> touchingTools = true
                        MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> touchingTools = false
                    }
                    refreshToolsTimeout()
                    return super.dispatchTouchEvent(event)
                }

                override fun onScrollChanged(left: Int, top: Int, oldLeft: Int, oldTop: Int) {
                    super.onScrollChanged(left, top, oldLeft, oldTop)
                    refreshToolsTimeout()
                }

                override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                    val parentLimit = if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.UNSPECIFIED) {
                        maxToolsHeight
                    } else MeasureSpec.getSize(heightMeasureSpec)
                    super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(
                        minOf(maxToolsHeight, parentLimit), MeasureSpec.AT_MOST))
                }
            }.apply {
                setBackgroundColor(ColorUtils.setAlphaComponent(ink, 246))
                addView(content)
            }
            talk = compactButton(getString(R.string.unmute)) {
                if (microphone != null) mute()
                else session?.let { requestMicrophone(it) }
            }
            micStatus = label("Mic muted", 12).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                maxLines = 2
                ellipsize = android.text.TextUtils.TruncateAt.END
            }
            skydiveStatus = label("", 12).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                setPadding(0, 0, 0, dp(5))
            }
            toolsButton = compactButton("") { setTools(!toolsVisible) }.apply {
                setActionIcon(R.drawable.ic_controls, "Controls")
            }
            remotelyControl = compactButton("Control") {
                val target = frameScreen()
                if (target == Screen.BOTH) {
                    setTools()
                    val options = if (availability.secondUsable) listOf(Screen.MAIN, Screen.SECOND)
                        else listOf(Screen.MAIN)
                    AlertDialog.Builder(this)
                        .setTitle("Choose a display to control")
                        .setItems(options.map { it.label }.toTypedArray()) { _, i ->
                            choose(options[i])
                            notice("${options[i].label} selected. Tap Control to ask your Mac.")
                        }
                        .setNegativeButton("Cancel", null)
                        .show()
                } else {
                    requestControl(target, sideWindow = false)
                }
            }
            val status = panel().apply {
                setPadding(dp(12), 0, dp(12), dp(4))
                setBackgroundColor(ColorUtils.setAlphaComponent(ink, 246))
                addView(panel(true).apply {
                    share(panel().apply {
                        addView(micStatus.apply { setPadding(0, dp(5), 0, dp(6)) })
                        addView(skydiveStatus)
                    })
                    addView(remotelyControl)
                }, -1, -2)
                val disconnectButton = compactButton("") { disconnect() }.apply {
                    setActionIcon(R.drawable.ic_disconnect, "Disconnect")
                }
                addView(TrackpadControls(context, desktop, ::compactButton), -1, -2)
                addView(controlRow("session-actions", listOf(toolsButton, talk, disconnectButton), dp(48)))
            }
            val topOverlay = tools
            desktop.trackpadVerticalInsets = {
                val top = if (topOverlay.visibility == View.VISIBLE) {
                    (topOverlay.bottom - desktop.top).coerceAtLeast(0)
                } else 0
                val bottom = (desktop.bottom - status.top).coerceAtLeast(0)
                top to bottom
            }
            for (overlay in listOf(topOverlay, status)) {
                overlay.addOnLayoutChangeListener { _, _, top, _, bottom, _, oldTop, _, oldBottom ->
                    if (top != oldTop || bottom != oldBottom) desktop.trackpadObstructionsChanged()
                }
            }
            (desktop.parent as? ViewGroup)?.removeView(desktop)
            show(FrameLayout(this).apply {
                addView(desktop, FrameLayout.LayoutParams(-1, -1))
                addView(tools, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))
                addView(status, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
            })
            syncControls()
        }

        desktop.setCinema(layout == Layout.CINEMA)
        desktop.restoreViewport(views.getValue(presented))
        desktop.onRevealControls = { setTools(!toolsVisible) }
        desktop.onViewportChanged = { view ->
            views[presented] = view
            scheduleSave()
        }
        desktop.onSwitchScreen = { step ->
            val options = if (availability.secondUsable) Screen.entries else listOf(Screen.BOTH, Screen.MAIN)
            choose(options[(options.indexOf(frameScreen()) + step).mod(options.size)])
        }
        clearViewer = {
            sideClosed = {}
            side.onStateChanged = {}
            side.onControl = {}
            side.close()
            root.removeCallbacks(revokeWithoutFocus)
            root.removeCallbacks(saveLater)
            root.removeCallbacks(hideTools)
            saveView()
        }
        redrawLiveViewer = {
            releaseControl()
            render()
        }
        updateViewerFocus = { updateWindowFocus() }
        render()

        val connection = LiveConnection(
            onPeerUpdate = ::remember,
            peer = peer,
            inForeground = { mainHasFocus() || side.hasFocus },
            chooseFrame = { detailAllowed ->
                val option = frameScreen()
                if (side.active) splitFrames.request(secondGeneration) else {
                    val fittedWidth = if (displayedFrame && presented == option) {
                        minOf(desktop.width.toFloat(), desktop.height * frameWidthPerHeight)
                    } else 0f
                    val detailed = detailAllowed && availability.count != null &&
                        wantsFrameDetail(option, views.getValue(option).zoom, fittedWidth, normalLatency)
                    FrameRequest(option, detailed, secondGeneration)
                }
            },
            onSession = { next ->
                if (next == null) {
                    if (startMicOnFirstFrame) missedMicStart = true
                    startMicOnFirstFrame = false
                    skydiveState = null
                    mute()
                    connected = false
                    pairhopReady = false
                    displayedFrame = false
                    desktop.visibility = View.INVISIBLE
                    requestingDisplay = null
                    secondSource = null
                    releaseControl(notifyHost = false)
                    side.clearFrame()
                    splitFrames.reset()
                    restoreAttempted = side.active
                    latency = null
                    normalLatency = null
                    frameWidthPerHeight = 0f
                } else {
                    availability.reset()
                }
                session = next
            },
            onFrame = frame@{ request, bitmap, count, roundTrip ->
                if (request.secondGeneration != secondGeneration) return@frame
                val monitorsChanged = availability.count != count
                val actual = availability.receive(request.screen, count)
                if (side.active) {
                    if (count != 2) {
                        if (requestingDisplay == null) {
                            side.close()
                            // Avoid repeatedly reopening a display that the Mac lists but cannot capture.
                            if (request.screen != Screen.SECOND) restoreAttempted = false
                            notice("The second display is unavailable. Showing Main.")
                        } else {
                            side.clearFrame()
                        }
                    } else if (splitFrames.isSecond(request, count)) {
                        availability.retrySecond()
                        side.show(bitmap)
                    }
                }
                val target = frameScreen()
                if (requestedScreen != null && !side.active && requestedScreen != target) releaseControl()
                val changedCanvas = actual == target && (!displayedFrame || presented != target)
                if (actual == target && !(side.active && request.screen == Screen.SECOND)) {
                    if (!displayedFrame || presented != target) {
                        presented = target
                        desktop.restoreViewport(views.getValue(presented))
                    }
                    desktop.show(bitmap)
                    desktop.visibility = View.VISIBLE
                    frameWidthPerHeight = bitmap.width.toFloat() / bitmap.height
                    displayedFrame = true
                    if (!request.detail) normalLatency = roundTrip
                }
                val smooth = latency?.let { 0.8 * it + 0.2 * roundTrip } ?: roundTrip.toDouble()
                latency = smooth
                val name = when {
                    smooth < 180 -> "Good"
                    smooth < 500 -> "Fair"
                    else -> "Slow"
                }
                val now = SystemClock.elapsedRealtime()
                val updateStatus = now - lastStatusUpdate >= 1_000L || !connected
                if (updateStatus) {
                    quality = "$name • ${smooth.toInt()} ms"
                    lastStatusUpdate = now
                }
                val first = !connected
                connected = true
                if (first) {
                    setTools()
                    if (startMicOnFirstFrame) {
                        startMicOnFirstFrame = false
                        val targetSession = session
                        if (targetSession == null || !requestMicrophone(targetSession)) {
                            missedMicStart = true
                            updateMicStatus()
                        }
                    }
                } else if (updateStatus || monitorsChanged || changedCanvas) syncControls()
                // Restore the local layout only after the Mac already shares a second display.
                if (preferSecondWindow && !restoreAttempted && !side.active && availability.secondUsable &&
                    mainHasFocus() && pending == null && micReadyAfterPermission == null) {
                    restoreAttempted = true
                    // Restoring the window takes focus, which would undo an explicit mic start.
                    if (microphone == null && openSecondWindow()) setTools()
                }
            },
            onStatus = { message ->
                quality = message
                setTools()
            },
            onPairhop = { event ->
                when (event) {
                    PairhopEvent.READY -> pairhopReady = true
                    PairhopEvent.SKYDIVE_IDLE, PairhopEvent.SKYDIVE_STARTING,
                    PairhopEvent.SKYDIVE_LISTENING, PairhopEvent.SKYDIVE_UNCONFIRMED -> skydiveState = event
                    PairhopEvent.CONTROL_ON -> {
                        val target = requestedScreen
                        val focusedDisplay = when {
                            side.active && side.hasFocus -> Screen.SECOND
                            mainHasFocus() -> frameScreen()
                            else -> null
                        }
                        if (!releasingControl && focusedDisplay != null &&
                            controlCovers(target, focusedDisplay, side.active) &&
                            canPointAt(focusedDisplay, sideWindow = side.active && side.hasFocus)) {
                            controlGranted = true
                        } else if (!releasingControl) {
                            releasingControl = session?.pairhop("release control") == true
                        }
                    }
                    PairhopEvent.CONTROL_OFF -> {
                        if (requestedScreen != null && !controlGranted) notice("Mac control wasn’t granted.")
                        releaseControl(notifyHost = false)
                    }
                    PairhopEvent.SECOND_ON, PairhopEvent.SECOND_OFF, PairhopEvent.VIRTUAL_ON, PairhopEvent.VIRTUAL_OFF -> {
                        val source = if (event == PairhopEvent.SECOND_ON || event == PairhopEvent.SECOND_OFF) {
                            SecondSource.PHYSICAL
                        } else SecondSource.VIRTUAL
                        val shared = event == PairhopEvent.SECOND_ON || event == PairhopEvent.VIRTUAL_ON
                        val newSource = if (shared) source else secondSource.takeUnless { it == source }
                        if (newSource != secondSource) {
                            invalidateSecond()
                            secondSource = newSource
                        }
                        if (requestingDisplay == source.request) {
                            requestingDisplay = null
                            val name = if (source == SecondSource.PHYSICAL) "Second display" else "Virtual display"
                            notice(if (shared) "$name shared. Open a second window or choose Second or Both."
                                else "$name wasn’t shared. Check your Mac.")
                        }
                    }
                }
                syncControls()
            },
            onAudioError = {
                mute()
                notice("Audio unavailable. Check your computer’s virtual microphone.")
            },
            onEnd = { message -> disconnect(message) }
        )
        live = connection
        root.keepScreenOn = topResumed
        connection.start()
    }

    private fun requestMicrophone(target: Session): Boolean {
        if (!mainHasFocus() || target !== session || microphone != null || pending != null ||
            micReadyAfterPermission != null) return false
        missedMicStart = false
        mutedForFocus = false
        updateMicStatus()
        if (checkSelfPermission(RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            unmute(target)
        } else {
            pending = target
            audioPermission.launch(RECORD_AUDIO)
        }
        return true
    }

    private fun resumeMicAfterPermission() {
        val target = micReadyAfterPermission ?: return
        if (!mainHasFocus()) return
        micReadyAfterPermission = null
        if (target === session) unmute(target)
    }

    private fun unmute(target: Session) {
        if (microphone != null || target !== session || !mainHasFocus() ||
            checkSelfPermission(RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return
        val mic = Microphone(target)
        try {
            mic.start {
                root.post {
                    if (mic === microphone) {
                        mute()
                        notice("Microphone interrupted.")
                    }
                }
            }
            microphone = mic
            updateMicStatus()
        } catch (_: Exception) {
            notice("Microphone unavailable. This device must support 24 kHz recording.")
        }
    }

    private fun mute() {
        pending = null
        micReadyAfterPermission = null
        microphone?.stop()
        microphone = null
        if (::talk.isInitialized) updateMicStatus()
    }

    private fun updateMicStatus() {
        val sending = microphone != null
        talk.setText(if (sending) R.string.mute else R.string.unmute)
        micStatus.text = when {
            sending -> "Sending mic audio"
            mutedForFocus -> "Mic off after focus change. Tap Unmute."
            missedMicStart -> "Mic stayed off. Tap Unmute."
            else -> "Mic muted"
        }
        micStatus.setTextColor(if (sending) accent else muted)
        skydiveStatus.text = skydiveLabel(skydiveState, sending)
        skydiveStatus.visibility = if (skydiveStatus.text.isEmpty()) View.GONE else View.VISIBLE
        skydiveStatus.setTextColor(if (skydiveState == PairhopEvent.SKYDIVE_LISTENING) accent else muted)
    }

    private fun disconnect(error: String? = null) {
        mute()
        live?.close()
        live = null
        session = null
        clearViewer?.invoke()
        clearViewer = null
        redrawLiveViewer = null
        updateViewerFocus = null
        root.keepScreenOn = false
        home(error)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val redraw = displayConfiguration.densityDpi != newConfig.densityDpi ||
            displayConfiguration.fontScale != newConfig.fontScale ||
            displayConfiguration.screenWidthDp != newConfig.screenWidthDp ||
            displayConfiguration.screenHeightDp != newConfig.screenHeightDp
        displayConfiguration.setTo(newConfig)
        if (redraw) redrawLiveViewer?.invoke()
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        topResumed = isTopResumedActivity
        root.keepScreenOn = topResumed && live != null
        updateViewerFocus?.invoke()
        if (isTopResumedActivity) resumeMicAfterPermission()
        if (!isTopResumedActivity) {
            stopScanForFocusLoss()
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        updateViewerFocus?.invoke()
        if (hasFocus) resumeMicAfterPermission()
    }

    override fun onResume() {
        super.onResume()
        // ComponentActivity publishes RESUMED after Activity.onResume returns.
        root.post {
            updateViewerFocus?.invoke()
            resumeMicAfterPermission()
        }
    }

    private fun stopScanForFocusLoss() {
        if (scanner != null) pair("Scan paused because Pairhop lost focus. Choose Scan QR code to try again.")
    }

    override fun onPause() {
        root.keepScreenOn = false
        if (microphone != null) mute()
        stopScanForFocusLoss()
        super.onPause()
        updateViewerFocus?.invoke()
    }

    override fun onStop() {
        if (live != null) disconnect()
        super.onStop()
    }
}
