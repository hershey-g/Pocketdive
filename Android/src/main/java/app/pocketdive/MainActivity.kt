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
import okhttp3.*
import okio.ByteString

class MainActivity : ComponentActivity() {
    private val vault by lazy { Vault(this) }
    private var computers = listOf<Peer>()
    private var scanner: Scanner? = null
    private var session: Session? = null
    private var microphone: Microphone? = null
    private var pending: Session? = null
    private lateinit var talk: Button
    private lateinit var micStatus: TextView
    private lateinit var root: FrameLayout
    private lateinit var displayConfiguration: Configuration
    private var redrawLiveViewer: (() -> Unit)? = null
    private var topResumed = false
    private var pairing = false
    private var cameraRequestPending = false
    private var preview = false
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
                session != null -> disconnect()
                scanner != null -> pair()
                pairing || preview -> home()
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
        preview = false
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
            addView(button("Try a sample desktop") { sample() })
            gap()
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
                val error = runCatching { vault.reset() }.exceptionOrNull()
                home(if (error == null) null else "Couldn’t reset saved computers. Unlock this device and try again.")
            }.show()
    }

    private fun document(title: String, file: String) {
        val body = assets.open(file).bufferedReader().use { it.readText() }
        AlertDialog.Builder(this).setTitle(title).setMessage(body)
            .setPositiveButton("Close", null).show()
    }

    private fun displayControls(desktop: Desktop, showBoth: Boolean = true, choose: (Boolean) -> Unit): View {
        lateinit var both: Button
        lateinit var main: Button
        fun select(showBoth: Boolean) {
            both.isSelected = showBoth
            main.isSelected = !showBoth
            choose(showBoth)
        }
        both = button("Both") { select(true) }.apply { isSelected = showBoth }
        main = button("Main") { select(false) }.apply { isSelected = !showBoth }
        return panel(true).apply {
            setPadding(dp(10), dp(6), dp(10), dp(6))
            share(both)
            addView(Space(context), dp(4), 1)
            share(main)
            addView(Space(context), dp(10), 1)
            addView(button("Fit") { desktop.reset() }, dp(50), -2)
            addView(Space(context), dp(4), 1)
            addView(button("−") { desktop.zoomBy(0.8f) }.apply {
                contentDescription = "Zoom out"
            }, dp(48), -2)
            addView(Space(context), dp(4), 1)
            addView(button("+") { desktop.zoomBy(1.25f) }.apply {
                contentDescription = "Zoom in"
            }, dp(48), -2)
        }
    }

    private fun sample() {
        preview = true
        val paired = sampleDesktop(true)
        val primary = sampleDesktop(false)
        val desktop = Desktop(this).apply { tag = "offline-sample"; show(paired) }
        show(panel().apply {
            addView(label("Sample desktop", 20, Color.WHITE).apply { gravity = Gravity.CENTER })
            addView(displayControls(desktop) { desktop.show(if (it) paired else primary) })
            addView(desktop, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(button("Exit sample", true) { home() })
        })
    }

    private fun save(updated: List<Peer>) {
        try {
            vault.save(updated)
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
            addView(label("On Mac, choose Add Pairhop XR on the paired iPhone card if available, or open Settings → Advanced → Use Pairhop XR or the iPhone app. For two displays, enable Share a second display before turning on Sharing. Then choose Pair a device."))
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

    private var timeout: Runnable? = null

    private fun open(peer: Peer) {
        val desktop = Desktop(this)
        var showBoth = true
        var requestedBoth = true
        var firstFrame = false
        lateinit var progress: TextView
        fun render() {
            progress = label("Connecting to ${peer.name}…").apply {
                gravity = Gravity.CENTER
                visibility = if (firstFrame) View.GONE else View.VISIBLE
            }
            val controls = panel(true)
            talk = button(getString(R.string.unmute), true) {
                if (microphone != null) mute()
                else if (checkSelfPermission(RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    session?.let { unmute(it) }
                } else {
                    pending = session
                    audioPermission.launch(RECORD_AUDIO)
                }
            }
            talk.isEnabled = firstFrame
            talk.alpha = if (firstFrame) 1f else 0.45f
            controls.share(talk)
            controls.addView(Space(this), dp(10), 1)
            controls.share(button("Disconnect") { disconnect() })
            controls.setPadding(dp(10), 0, dp(10), dp(8))
            micStatus = label("Mic muted", 14).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            }
            updateMicStatus()
            val status = panel(true).apply {
                setPadding(dp(12), 0, dp(12), 0)
                share(micStatus)
                addView(label("Skydive status unavailable", 14).apply { gravity = Gravity.END })
            }
            (desktop.parent as? ViewGroup)?.removeView(desktop)
            show(panel().apply {
                addView(label(peer.name, 20, Color.WHITE).apply {
                    gravity = Gravity.CENTER
                    maxLines = 1
                    ellipsize = android.text.TextUtils.TruncateAt.END
                })
                addView(displayControls(desktop, showBoth) { showBoth = it })
                addView(progress)
                addView(desktop, LinearLayout.LayoutParams(-1, 0, 1f))
                addView(status)
                addView(controls)
            })
        }
        redrawLiveViewer = ::render
        render()

        lateinit var active: Session
        fun requestFrame() {
            requestedBoth = showBoth
            active.frame(requestedBoth)
        }
        val deadline = Runnable {
            if (session === active) disconnect("No display received. Check sharing and your network.")
        }
        val listener = object : WebSocketListener() {
            private fun update(block: () -> Unit) {
                root.post { if (session === active) block() }
            }
            override fun onOpen(webSocket: WebSocket, response: Response) = update { requestFrame() }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                val bitmap = decodeFrame(bytes)
                update {
                    if (bitmap == null) {
                        disconnect("Invalid desktop image.")
                        return@update
                    }
                    root.removeCallbacks(deadline)
                    root.postDelayed(deadline, 10000)
                    if (requestedBoth == showBoth) {
                        firstFrame = true
                        progress.visibility = View.GONE
                        talk.isEnabled = true
                        talk.alpha = 1f
                        desktop.show(bitmap)
                    }
                    requestFrame()
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) = update {
                if (text.startsWith("Audio")) {
                    mute()
                    notice("Audio unavailable. Check your computer’s virtual microphone.")
                } else disconnect("Display unavailable. Check screen recording access on the computer.")
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) =
                update { disconnect("The computer ended the session.") }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = update {
                disconnect(when (response?.code) {
                    409 -> "The computer already has a session. End it or wait a moment and retry."
                    401 -> "Invitation rejected. Pair this computer again."
                    else -> "Connection failed. Check sharing and Wi-Fi. Pair again if the address or certificate changed."
                })
            }
        }
        try {
            active = Session(connect(peer, listener))
            session = active
            root.keepScreenOn = topResumed
            timeout = deadline
            root.postDelayed(deadline, 10000)
        } catch (_: Exception) {
            disconnect("Couldn’t start a secure connection.")
        }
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
        timeout?.let { root.removeCallbacks(it) }
        timeout = null
        session?.close()
        session = null
        redrawLiveViewer = null
        root.keepScreenOn = false
        home(error)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (displayConfiguration.densityDpi != newConfig.densityDpi ||
            displayConfiguration.fontScale != newConfig.fontScale
        ) {
            redrawLiveViewer?.invoke()
        }
        displayConfiguration.setTo(newConfig)
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        topResumed = isTopResumedActivity
        root.keepScreenOn = topResumed && session != null
        if (!isTopResumedActivity) {
            if (microphone != null) mute()
            stopScanForFocusLoss()
        }
    }

    private fun stopScanForFocusLoss() {
        if (scanner != null) pair("Scan paused because Pairhop XR lost focus. Choose Scan QR code to try again.")
    }

    override fun onPause() {
        root.keepScreenOn = false
        if (microphone != null) mute()
        stopScanForFocusLoss()
        super.onPause()
    }

    override fun onStop() {
        if (session != null) disconnect()
        super.onStop()
    }
}
