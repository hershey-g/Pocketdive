// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.Manifest.permission.*
import android.app.AlertDialog
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.graphics.*
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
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
    private lateinit var root: FrameLayout
    private var pairing = false
    private var preview = false
    private val accent = Color.rgb(105, 231, 200)
    private val ink = Color.rgb(12, 20, 27)
    private val muted = Color.rgb(179, 197, 206)
    private val cameraPermission = registerForActivityResult(RequestPermission()) {
        if (pairing && it) scan() else if (pairing) pair("Camera access denied. Paste a private invitation instead.")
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
        background = GradientDrawable().apply {
            cornerRadius = dp(16).toFloat()
            setColor(if (primary) accent else Color.rgb(35, 50, 61))
        }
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
        preview = false
        stopScan()
        page("Pocketdive") {
            if (error != null) addView(label(error, 16, Color.rgb(255, 177, 157)))
            try {
                computers = vault.load()
            } catch (_: Exception) {
                addView(label("Couldn’t unlock saved computers. Unlock your phone and try again."))
                addView(button("Retry") { home() })
                return@page
            }
            gap()
            if (computers.isEmpty()) {
                addView(label("View your computer", 21, Color.WHITE))
                addView(label("Connect over trusted Wi-Fi or a private VPN. Touch stays on this phone. Your microphone starts muted."))
            } else {
                addView(label("YOUR COMPUTERS", 13, accent))
                for (peer in computers) {
                    val row = panel(true)
                    row.share(button(peer.name + "\n" + peer.details()) { open(peer) })
                    row.addView(button("⋮") {
                        AlertDialog.Builder(this@MainActivity).setTitle("Forget ${peer.name}?")
                            .setMessage("This removes the invitation from this phone only.")
                            .setNegativeButton("Cancel", null)
                            .setPositiveButton("Forget") { _, _ -> save(computers - peer) }.show()
                    }.apply { contentDescription = "Forget ${peer.name}" }, dp(50), dp(52))
                    addView(row)
                    gap()
                }
            }
            gap()
            addView(button("Pair a computer", true) { pair() })
            gap()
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

    private fun document(title: String, file: String) {
        val body = assets.open(file).bufferedReader().use { it.readText() }
        AlertDialog.Builder(this).setTitle(title).setMessage(body)
            .setPositiveButton("Close", null).show()
    }

    private fun sample() {
        preview = true
        val desktop = Desktop(this).apply { tag = "offline-sample"; show(sampleDesktop()) }
        show(panel().apply {
            addView(label("Sample desktop", 20, Color.WHITE).apply { gravity = Gravity.CENTER })
            addView(desktop, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(label("Pinch to zoom, drag to pan or double-tap to fill.").apply {
                gravity = Gravity.CENTER
            })
            addView(button("Exit sample", true) { home() })
        })
    }

    private fun save(updated: List<Peer>) {
        try {
            vault.save(updated)
            home()
        } catch (_: Exception) {
            notice("Couldn’t save changes on this phone.")
        }
    }

    private fun pair(error: String? = null) {
        pairing = true
        stopScan()
        page("Pair a computer") {
            addView(label("On Mac, open Settings → Advanced → Use the private iPhone app. Enable Sharing and choose Pair iPhone app. On Windows, use the host’s private R1 code."))
            addView(label("Keep this reusable code private. Anyone with it can view your screen and send voice.", 15, accent))
            if (error != null) addView(label(error, 16, Color.rgb(255, 177, 157)))
            gap()
            addView(button("Scan QR code", true) { cameraPermission.launch(CAMERA) })
            gap()
            addView(button("Paste R1 invitation") {
                val clip = runCatching { getSystemService(ClipboardManager::class.java).primaryClip }.getOrNull()
                review(clip?.getItemAt(0)?.text?.toString().orEmpty())
            })
            gap()
            addView(button("Cancel") { home() })
        }
    }

    private fun review(text: String) {
        val peer = try { Peer.parse(text) } catch (_: Exception) {
            pair("Use the complete private R1 code. Browser pairing links won’t work here.")
            return
        }
        pair()
        AlertDialog.Builder(this).setTitle("Save computer?")
            .setMessage("${peer.name}\n${peer.details()}\n\nCheck the name and address on your computer before saving.")
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Save") { _, _ -> save(computers.filterNot { it.pin == peer.pin } + peer) }.show()
    }

    private fun scan() {
        val current = Scanner(this)
        scanner = current
        show(panel().apply {
            addView(current.view, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(button("Cancel scan") { pair() })
        })
        current.start { code ->
            if (code == null) pair("Camera unavailable. Paste an invitation instead.") else review(code)
        }
    }

    private fun stopScan() {
        scanner?.stop()
        scanner = null
    }

    private var timeout: Runnable? = null

    private fun open(peer: Peer) {
        val desktop = Desktop(this)
        val progress = label("Connecting to ${peer.name}…").apply { gravity = Gravity.CENTER }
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
        talk.isEnabled = false
        talk.alpha = 0.45f
        controls.share(talk)
        controls.addView(Space(this), dp(10), 1)
        controls.share(button("Disconnect") { disconnect() })
        controls.setPadding(dp(10), dp(8), dp(10), dp(8))
        show(panel().apply {
            addView(progress)
            addView(desktop, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(controls)
        })

        lateinit var active: Session
        val deadline = Runnable {
            if (session === active) disconnect("No display received. Check sharing and your network.")
        }
        val listener = object : WebSocketListener() {
            private fun update(block: () -> Unit) {
                root.post { if (session === active) block() }
            }
            override fun onOpen(webSocket: WebSocket, response: Response) = update { active.frame() }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                val bitmap = decodeFrame(bytes)
                update {
                    if (bitmap == null) {
                        disconnect("Invalid desktop image.")
                        return@update
                    }
                    root.removeCallbacks(deadline)
                    root.postDelayed(deadline, 10000)
                    progress.visibility = View.GONE
                    talk.isEnabled = true
                    talk.alpha = 1f
                    desktop.show(bitmap)
                    active.frame()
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
                    409 -> "Another phone is connected. End that session first."
                    401 -> "Invitation rejected. Pair this computer again."
                    else -> "Connection failed. Check sharing and Wi-Fi. Pair again if the address or certificate changed."
                })
            }
        }
        try {
            active = Session(connect(peer, listener))
            session = active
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
            talk.setText(R.string.mute)
            talk.backgroundTintList = android.content.res.ColorStateList.valueOf(Color.rgb(255, 158, 143))
        } catch (_: Exception) {
            notice("Microphone unavailable. This phone must support 24 kHz recording.")
        }
    }

    private fun mute() {
        pending = null
        microphone?.stop()
        microphone = null
        if (::talk.isInitialized) {
            talk.setText(R.string.unmute)
            talk.backgroundTintList = null
        }
    }

    private fun disconnect(error: String? = null) {
        mute()
        timeout?.let { root.removeCallbacks(it) }
        timeout = null
        session?.close()
        session = null
        home(error)
    }

    override fun onPause() {
        if (microphone != null) mute()
        super.onPause()
    }

    override fun onStop() {
        if (session != null) disconnect()
        if (scanner != null) pair()
        super.onStop()
    }
}
