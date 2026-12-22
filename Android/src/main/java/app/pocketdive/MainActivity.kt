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
    private lateinit var talk: Button
    private lateinit var micStatus: TextView
    private lateinit var root: FrameLayout
    private lateinit var displayConfiguration: Configuration
    private var redrawLiveViewer: (() -> Unit)? = null
    private var releaseViewerControl: (() -> Unit)? = null
    private var topResumed = false
    private var pairing = false
    private var cameraRequestPending = false
    private val preferences by lazy { getSharedPreferences("viewer", MODE_PRIVATE) }
    private enum class Layout { STANDARD, CINEMA, GLANCE }
    private val accent = Color.rgb(105, 231, 200)
    private val ink = Color.rgb(12, 20, 27)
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
            if (allowed) root.post { if (target === session) unmute(target) }
            else notice("Microphone access denied. You can still view the desktop.")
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
                pairing -> home()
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
        val fill = if (primary) accent else Color.rgb(35, 50, 61)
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

    private fun page(title: String, content: LinearLayout.() -> Unit) {
        val column = panel().apply {
            setPadding(dp(22), dp(28), dp(22), dp(20))
            addView(ImageView(context).apply { setImageResource(R.drawable.mark) }, dp(52), dp(52))
            addView(label(title, 30, Color.WHITE))
            content()
        }
        show(ScrollView(this).apply { addView(column) })
    }

    private fun LinearLayout.gap() = addView(Space(context), 1, dp(14))
    private fun LinearLayout.share(view: View) = addView(view, LinearLayout.LayoutParams(0, -2, 1f))
    private fun Peer.details() = (if (platform == "darwin") "Mac" else "Windows") + "  ·  " + ip

    private fun home(error: String? = null) {
        pairing = false
        cameraRequestPending = false
        stopScan()
        page(getString(R.string.app_name)) {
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
                addView(label("Connect over trusted Wi-Fi or a private VPN. Viewer controls stay on this device. Your microphone starts muted."))
            } else {
                addView(label("YOUR COMPUTERS", 13, accent))
                for (peer in computers) {
                    val row = panel(true)
                    row.share(button(peer.name + "\n" + peer.details()) { open(peer) })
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
                    .setItems(arrayOf("Pocketdive · GPL v3", "Android libraries · Apache 2.0")) { _, index ->
                        if (index == 0) document("Pocketdive", "GPL-3.0.txt")
                        else document("AndroidX, Kotlin, OkHttp, Okio and ZXing", "Apache-2.0.txt")
                    }.show()
            })
            addView(links)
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

    private fun document(title: String, file: String) {
        val body = assets.open(file).bufferedReader().use { it.readText() }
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
            addView(label("On Mac, choose Pairhop XR in the Pocketdive menu. On older builds, look under Settings → Advanced. For two displays, enable Share a second display before turning on Sharing. Then choose Pair a device."))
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

    private fun controlRow(id: String, actions: List<Button>) = panel(true).apply {
        tag = id
        actions.forEachIndexed { index, action ->
            addView(action, LinearLayout.LayoutParams(0, -2, 1f).apply {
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

    private fun open(peer: Peer) {
        val desktop = Desktop(this)
        val key = workspaceKey(peer)
        val savedScreen = preferences.getString("$key.screen", null)
        val savedLayout = preferences.getString("$key.layout", null)
        var screen = Screen.entries.firstOrNull { it.name == savedScreen } ?: Screen.BOTH
        var layout = Layout.entries.firstOrNull { it.name == savedLayout } ?: Layout.STANDARD
        val availability = DisplayAvailability()
        var presented = screen
        var displayedFrame = false
        var connected = false
        var pairhopReady = false
        var requestedScreen: Screen? = null
        var controlGranted = false
        var releasingControl = false
        var requestingDisplay: String? = null
        var virtualShared = false
        var quality = "Connecting…"
        var latency: Double? = null
        var lastStatusUpdate = 0L
        var toolsVisible = true
        var touchingTools = false
        var screenButtons = emptyMap<Screen, Button>()
        lateinit var tools: View
        lateinit var qualityLabel: TextView
        lateinit var toolsButton: Button
        lateinit var cinema: Button
        lateinit var glance: Button
        lateinit var remotelyControl: Button
        lateinit var secondDisplay: Button
        lateinit var virtualDisplay: Button
        lateinit var displayActions: View

        fun frameScreen() = if (screen == Screen.SECOND && !availability.secondUsable) Screen.MAIN else screen
        fun viewport(option: Screen): Desktop.Viewport {
            val base = "$key.${option.name}"
            fun number(field: String, default: Float) = preferences.getFloat("$base.$field", default)
                .takeIf { it.isFinite() } ?: default
            return Desktop.Viewport(
                zoom = number("zoom", 1f).coerceIn(1f, 6f), panX = number("x", 0f), panY = number("y", 0f),
                previousZoom = number("lastZoom", 1f).coerceIn(1f, 6f),
                previousPanX = number("lastX", 0f), previousPanY = number("lastY", 0f),
                workspaceX = number("workspaceX", 0f), workspaceY = number("workspaceY", 0f))
        }
        val views = Screen.entries.associateWith(::viewport).toMutableMap()
        fun saveView() {
            val edit = preferences.edit().putString("$key.screen", screen.name).putString("$key.layout", layout.name)
            for ((option, view) in views) {
                val base = "$key.${option.name}"
                edit.putFloat("$base.zoom", view.zoom).putFloat("$base.x", view.panX).putFloat("$base.y", view.panY)
                    .putFloat("$base.lastZoom", view.previousZoom).putFloat("$base.lastX", view.previousPanX)
                    .putFloat("$base.lastY", view.previousPanY)
                    .putFloat("$base.workspaceX", view.workspaceX).putFloat("$base.workspaceY", view.workspaceY)
            }
            edit.apply()
        }
        val saveLater = Runnable { saveView() }
        fun scheduleSave() {
            root.removeCallbacks(saveLater)
            root.postDelayed(saveLater, 350)
        }

        fun canPointAt(target: Screen) = topResumed && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            connected && pairhopReady && target != Screen.BOTH && displayedFrame &&
            target == screen && target == presented && target == frameScreen()

        val forwardPointer: (DesktopPointer) -> Unit = { gesture ->
            val target = requestedScreen
            if (controlGranted && target != null && canPointAt(target)) session?.pointer(target, gesture)
        }

        fun syncControls() {
            for ((option, control) in screenButtons) {
                control.isSelected = option == frameScreen()
                control.isEnabled = option != Screen.SECOND || availability.count == 2
                control.alpha = if (control.isEnabled) 1f else 0.42f
            }
            cinema.isSelected = layout == Layout.CINEMA
            glance.isSelected = layout == Layout.GLANCE
            tools.visibility = if (toolsVisible) View.VISIBLE else View.GONE
            toolsButton.contentDescription = if (toolsVisible) "Hide controls" else "Show controls"
            qualityLabel.text = quality
            val nextSender = if (controlGranted && requestedScreen?.let(::canPointAt) == true) forwardPointer else null
            desktop.onPointer = nextSender
            remotelyControl.text = when {
                controlGranted -> "Stop control"
                requestedScreen != null -> "Cancel request"
                else -> "Control"
            }
            remotelyControl.isSelected = controlGranted
            remotelyControl.isEnabled = connected && !releasingControl
            remotelyControl.contentDescription = when {
                controlGranted -> "Stop controlling the Mac"
                requestedScreen != null -> "Cancel Mac control request"
                else -> "Request Mac control"
            }
            displayActions.visibility = if (pairhopReady) View.VISIBLE else View.GONE
            secondDisplay.isEnabled = connected && requestingDisplay == null && availability.count != 2
            virtualDisplay.isEnabled = connected && requestingDisplay == null && !virtualShared && availability.count != 2
            secondDisplay.text = if (requestingDisplay == "second") "Requested…" else "Share second"
            virtualDisplay.text = if (requestingDisplay == "virtual") "Requested…" else "Add virtual"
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

        fun requestDisplay(kind: String) {
            if (!topResumed || !connected || !pairhopReady || requestingDisplay != null || availability.count == 2) return
            if (session?.pairhop("request $kind") == true) {
                requestingDisplay = kind
                notice("Approve the display request on your Mac.")
                setTools()
            }
        }

        fun choose(option: Screen) {
            if (option != screen) releaseControl()
            screen = option
            if (screen == Screen.SECOND) availability.retrySecond()
            if (screen == Screen.BOTH && layout == Layout.CINEMA) layout = Layout.STANDARD
            desktop.setCinema(layout == Layout.CINEMA)
            scheduleSave()
            setTools()
        }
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
            desktop.scaleX = if (layout == Layout.GLANCE) 0.62f else 1f
            desktop.scaleY = desktop.scaleX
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
            cinema = compactButton("Cinema") { applyLayout(Layout.CINEMA) }
            glance = compactButton("Glance") { applyLayout(Layout.GLANCE) }

            val controlGroups = listOf(
                controlGroup("Displays", "displays", screenButtons.values.toList()),
                controlGroup("View", "view-modes", listOf(cinema, glance)),
                controlGroup("Zoom", "zoom-controls", listOf(zoomOut, fit, zoomIn)),
            )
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
                            addView(group, LinearLayout.LayoutParams(0, -2, if (index == 1) 2f else 3f).apply {
                                if (index > 0) marginStart = dp(16)
                            })
                        }
                    })
                } else {
                    controlGroups.forEach { addView(it, -1, -2) }
                }
                addView(displayActions, -1, -2)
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
                setBackgroundColor(Color.argb(246, 12, 20, 27))
                addView(content)
            }
            talk = compactButton(getString(R.string.unmute)) {
                if (microphone != null) mute()
                else if (checkSelfPermission(RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    session?.let { unmute(it) }
                } else {
                    pending = session
                    audioPermission.launch(RECORD_AUDIO)
                }
            }
            micStatus = label("Mic muted", 12).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
            }
            toolsButton = compactButton("Controls") { setTools(!toolsVisible) }
            remotelyControl = compactButton("Control") {
                val target = screen
                when {
                    controlGranted || requestedScreen != null -> releaseControl()
                    !pairhopReady -> notice("Update Pocketdive on your Mac to use remote control.")
                    target == Screen.BOTH -> {
                        setTools()
                        notice("Select Main or Second before requesting control.")
                    }
                    canPointAt(target) && session?.pairhop("request control") == true -> {
                        requestedScreen = target
                        notice("Approve the control request on your Mac.")
                        syncControls()
                    }
                }
            }
            val status = panel().apply {
                setPadding(dp(12), dp(2), dp(12), dp(10))
                setBackgroundColor(Color.argb(246, 12, 20, 27))
                addView(panel(true).apply {
                    share(micStatus.apply { setPadding(0, dp(5), 0, dp(6)) })
                    addView(remotelyControl)
                }, -1, -2)
                addView(controlRow("session-actions", listOf(toolsButton, talk, compactButton("Disconnect") {
                    disconnect()
                })))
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
        desktop.scaleX = if (layout == Layout.GLANCE) 0.62f else 1f
        desktop.scaleY = desktop.scaleX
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
            root.removeCallbacks(saveLater)
            root.removeCallbacks(hideTools)
            saveView()
        }
        redrawLiveViewer = {
            releaseControl()
            render()
        }
        releaseViewerControl = { releaseControl() }
        render()

        val connection = LiveConnection(
            peer = peer,
            inForeground = { topResumed && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) },
            chooseFrame = { detailAllowed ->
                val option = frameScreen()
                val detailed = detailAllowed && availability.count != null && views.getValue(option).zoom >= 1.3f
                FrameRequest(option, detailed)
            },
            onSession = { next ->
                if (next == null) {
                    mute()
                    connected = false
                    pairhopReady = false
                    displayedFrame = false
                    requestingDisplay = null
                    virtualShared = false
                    releaseControl(notifyHost = false)
                    latency = null
                } else {
                    availability.reset()
                }
                session = next
            },
            onFrame = { request, bitmap, count, roundTrip ->
                val monitorsChanged = availability.count != count
                val actual = availability.receive(request.screen, count)
                val target = frameScreen()
                if (requestedScreen != null && requestedScreen != target) releaseControl()
                if (actual == target) {
                    if (!displayedFrame || presented != target) {
                        presented = target
                        desktop.restoreViewport(views.getValue(presented))
                    }
                    desktop.show(bitmap)
                    displayedFrame = true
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
                if (first) setTools()
                else if (updateStatus || monitorsChanged) syncControls()
            },
            onStatus = { message ->
                quality = message
                setTools()
            },
            onPairhop = { event ->
                when (event) {
                    PairhopEvent.READY -> pairhopReady = true
                    PairhopEvent.CONTROL_ON -> {
                        val target = requestedScreen
                        if (target != null && !releasingControl && canPointAt(target)) {
                            controlGranted = true
                        } else if (!releasingControl) {
                            releasingControl = session?.pairhop("release control") == true
                        }
                    }
                    PairhopEvent.CONTROL_OFF -> releaseControl(notifyHost = false)
                    PairhopEvent.SECOND_ON, PairhopEvent.SECOND_OFF -> {
                        if (requestingDisplay == "second") {
                            requestingDisplay = null
                            notice(if (event == PairhopEvent.SECOND_ON) "Second display shared. Choose Second or Both."
                                else "The second display wasn’t shared. Check your Mac.")
                        }
                    }
                    PairhopEvent.VIRTUAL_ON, PairhopEvent.VIRTUAL_OFF -> {
                        virtualShared = event == PairhopEvent.VIRTUAL_ON
                        if (requestingDisplay == "virtual") {
                            requestingDisplay = null
                            notice(if (virtualShared) "Virtual display shared. Choose Second or Both."
                                else "The virtual display wasn’t shared. Check your Mac.")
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

    private fun unmute(target: Session) {
        if (microphone != null || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return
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
        microphone?.stop()
        microphone = null
        if (::talk.isInitialized) updateMicStatus()
    }

    private fun updateMicStatus() {
        val sending = microphone != null
        talk.setText(if (sending) R.string.mute else R.string.unmute)
        micStatus.text = if (sending) "Sending mic audio" else "Mic muted"
        micStatus.setTextColor(if (sending) accent else muted)
    }

    private fun disconnect(error: String? = null) {
        mute()
        live?.close()
        live = null
        session = null
        clearViewer?.invoke()
        clearViewer = null
        redrawLiveViewer = null
        releaseViewerControl = null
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
        if (!isTopResumedActivity) {
            releaseViewerControl?.invoke()
            if (microphone != null) mute()
            if (live?.reconnecting == true) disconnect("Connection ended when the app left the foreground.")
            stopScanForFocusLoss()
        }
    }

    private fun stopScanForFocusLoss() {
        if (scanner != null) pair("Scan paused because Pairhop XR lost focus. Choose Scan QR code to try again.")
    }

    override fun onPause() {
        root.keepScreenOn = false
        releaseViewerControl?.invoke()
        if (microphone != null) mute()
        stopScanForFocusLoss()
        super.onPause()
    }

    override fun onStop() {
        if (live != null) disconnect()
        super.onStop()
    }
}
