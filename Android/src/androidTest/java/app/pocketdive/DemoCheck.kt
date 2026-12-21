// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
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

    private fun find(view: View, label: String): Button? {
        if (view is Button && view.text.startsWith(label)) return view
        if (view is ViewGroup) for (index in 0 until view.childCount) {
            find(view.getChildAt(index), label)?.let { return it }
        }
        return null
    }

    private fun waitFor(activity: Activity, label: String, click: Boolean = false) {
        repeat(100) {
            var ready = false
            runOnMainSync {
                val button = find(activity.window.decorView, label)
                if (button != null && button.isEnabled && button.isShown) {
                    ready = true
                    if (click) button.performClick()
                }
            }
            if (ready) return
            SystemClock.sleep(100)
        }
        error("Missing $label")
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
            waitFor(activity, "Scan QR code")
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
            result.putString("stream", "PASS: sample gestures, vault, JPEG, mic, mute, reconnect, background")
        } catch (e: Exception) {
            result.putString("stream", "Failed: " + (if (e is IllegalStateException) e.message else e.javaClass.simpleName))
        } finally {
            if (seeded) vault.save(emptyList())
            finish(status, result)
        }
    }
}
