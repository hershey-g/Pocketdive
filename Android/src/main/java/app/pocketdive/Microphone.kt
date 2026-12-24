// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import kotlin.concurrent.thread

internal class Microphone(private val session: Session) {
    @Volatile private var active = false
    private var recorder: AudioRecord? = null

    // Called only from the foreground activity after RECORD_AUDIO approval.
    @SuppressLint("MissingPermission")
    fun start(failed: () -> Unit) {
        val channel = AudioFormat.CHANNEL_IN_MONO
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val size = AudioRecord.getMinBufferSize(24000, channel, encoding)
        check(size > 0)
        val input = AudioRecord(MediaRecorder.AudioSource.MIC, 24000, channel, encoding, maxOf(size, 3840))
        recorder = input
        try {
            input.startRecording()
            check(input.recordingState == AudioRecord.RECORDSTATE_RECORDING && session.start(this))
            active = true
            thread(name = "Pocketdive audio") {
                val samples = ShortArray(480)
                try {
                    while (active) {
                        val n = input.read(samples, 0, samples.size)
                        if (!active || !session.audio(this, samples, n)) break
                    }
                } catch (_: IllegalStateException) {
                    // Recording can be interrupted by the operating system.
                } finally {
                    if (active) failed()
                }
            }
        } catch (error: Exception) {
            stop()
            throw error
        }
    }

    fun stop() {
        active = false
        session.mute()
        recorder?.let {
            runCatching { it.stop() }
            it.release()
        }
        recorder = null
    }
}
