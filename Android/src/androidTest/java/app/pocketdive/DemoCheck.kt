// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.graphics.Bitmap
import android.os.Bundle
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import java.io.File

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
        find(view) { (it as? Button)?.takeIf { button -> button.text.startsWith(label) } }

    private fun await(message: () -> String, condition: () -> Boolean) {
        repeat(100) {
            var ready = false
            runOnMainSync { ready = condition() }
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

    private fun checkDisplays(activity: Activity) {
        // Inspect the displayed bitmap in the debug viewer without exposing it in the app API.
        val image = Desktop::class.java.getDeclaredField("image").apply { isAccessible = true }
        fun waitForDisplay(label: String, width: Int) {
            var observed = "no bitmap"
            await({ "Expected $label selected with ${width}x500. Last frame: $observed" }) {
                val root = activity.window.decorView
                val desktop = find(root) { it as? Desktop }
                val bitmap = desktop?.let { image.get(it) as? Bitmap }
                observed = bitmap?.let { "${it.width}x${it.height}" } ?: "no bitmap"
                val selected = find(root, label)?.isSelected == true
                selected && bitmap != null && bitmap.width == width && bitmap.height == 500
            }
        }
        waitForDisplay("Both", 1616)
        waitFor(activity, "Main", true)
        waitForDisplay("Main", 800)
        waitFor(activity, "Both", true)
        waitForDisplay("Both", 1616)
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
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            val listing = Listing(activity)
            waitFor(activity, "Pair a computer")
            runOnMainSync {
                listing.screen("home")
                listing.branding()
            }
            waitFor(activity, "Pair a computer", true)
            waitFor(activity, "Paste R1 invitation")
            runOnMainSync { listing.screen("pair") }
            waitFor(activity, "Cancel", true)
            waitFor(activity, "Try a sample desktop", true)
            waitFor(activity, "Exit sample")
            waitForIdleSync()
            var gestureError: Throwable? = null
            runOnMainSync {
                gestureError = runCatching {
                    listing.screen("sample")
                    listing.gestures()
                }.exceptionOrNull()
            }
            check(gestureError == null) { "Offline sample gesture test failed" }
            vault.save(listOf(peer))
            seeded = true
            check(vault.load().single().invitation == peer.invitation)
            waitFor(activity, "Exit sample", true)
            waitFor(activity, "Test Mac", true)
            checkDisplays(activity)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            SystemClock.sleep(500)
            waitFor(activity, "Mute", true)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            waitFor(activity, "Disconnect", true)
            waitFor(activity, "Test Mac", true)
            waitFor(activity, "Unmute", true)
            waitFor(activity, "Mute")
            runOnMainSync { activity.moveTaskToBack(true) }
            var disconnected = false
            for (attempt in 1..100) {
                runOnMainSync {
                    disconnected = find(activity.window.decorView, "Test Mac") != null
                }
                if (disconnected) break
                SystemClock.sleep(100)
            }
            check(disconnected) { "Connection persisted in background" }
            status = Activity.RESULT_OK
            result.putString("stream", "PASS: display JPEGs Both 1616x500, Main 800x500, Both 1616x500\n" +
                "PASS: sample gestures, vault, JPEG, mic, mute, reconnect, background")
        } catch (e: Exception) {
            result.putString("stream", "Failed: " + (if (e is IllegalStateException) e.message else e.javaClass.simpleName))
        } finally {
            if (seeded) vault.save(emptyList())
            finish(status, result)
        }
    }
}
