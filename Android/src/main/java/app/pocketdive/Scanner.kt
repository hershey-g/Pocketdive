// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.camera.core.CameraInfo
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.lifecycle.Observer
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal class Scanner(private val activity: ComponentActivity) {
    val view = PreviewView(activity).apply {
        implementationMode = PreviewView.ImplementationMode.COMPATIBLE
        scaleType = PreviewView.ScaleType.FIT_CENTER
    }
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var provider: ProcessCameraProvider? = null
    private var releaseCamera: (() -> Unit)? = null
    private var deadline: Runnable? = null
    private var stopped = false

    fun start(status: (String) -> Unit, result: (Peer?) -> Unit) {
        val future = try {
            ProcessCameraProvider.getInstance(activity)
        } catch (_: Exception) {
            result(null)
            return
        }
        watchStartup { result(null) }
        future.addListener({
            if (stopped) return@addListener
            clearDeadline()
            val cameras = try {
                val current = future.get()
                provider = current
                current.availableCameraInfos.sortedBy { info ->
                    scanCameraPriority(runCatching { info.lensFacing }.getOrNull())
                }.iterator()
            } catch (_: Exception) {
                result(null)
                return@addListener
            }
            tryCamera(cameras, status, result)
        }, activity.mainExecutor)
    }

    private fun tryCamera(cameras: Iterator<CameraInfo>, status: (String) -> Unit, result: (Peer?) -> Unit) {
        releaseCamera?.invoke()
        clearDeadline()
        if (!cameras.hasNext()) {
            result(null)
            return
        }
        val info = cameras.next()
        val current = checkNotNull(provider)
        status("Opening camera…")
        val preview = Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }
        val analysis = ImageAnalysis.Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
        fun tryNext() = tryCamera(cameras, status, result)
        val camera = try {
            current.bindToLifecycle(activity, info.cameraSelector, preview, analysis)
        } catch (_: Exception) {
            current.unbind(preview, analysis)
            tryNext()
            return
        }
        val awaitingFrame = AtomicBoolean(true)
        var nextDecode = 0L
        var reportedInvalid = false
        analysis.setAnalyzer(executor) { image ->
            try {
                if (awaitingFrame.compareAndSet(true, false)) {
                    main.post {
                        if (!stopped && current.isBound(analysis)) {
                            clearDeadline()
                            status("Aim at the private QR code on your computer.")
                        }
                    }
                }
                val now = SystemClock.elapsedRealtime()
                if (now < nextDecode) return@setAnalyzer
                nextDecode = now + 160
                val plane = image.planes.firstOrNull() ?: return@setAnalyzer
                val buffer = plane.buffer.duplicate()
                val data = ByteArray(buffer.remaining()).also { buffer.get(it) }
                val code = readQr(data, plane.rowStride, image.width, image.height, plane.pixelStride)
                    ?: return@setAnalyzer
                val peer = runCatching { Peer.parse(code) }.getOrNull()
                if (peer != null || !reportedInvalid) {
                    reportedInvalid = peer == null
                    main.post {
                        if (!stopped && current.isBound(analysis)) {
                            if (peer != null) result(peer)
                            else status("Use the private R1 QR code from your computer.")
                        }
                    }
                }
            } finally {
                image.close()
            }
        }
        val cameraState = camera.cameraInfo.cameraState
        val observer = Observer<CameraState> { state ->
            when (scanErrorAction(state, deadline != null)) {
                ScanErrorAction.KEEP_CAMERA -> Unit
                ScanErrorAction.WAIT_FOR_RECOVERY -> {
                    awaitingFrame.set(true)
                    status("Waiting for camera…")
                    watchStartup { tryNext() }
                }
                ScanErrorAction.TRY_NEXT_CAMERA -> tryNext()
            }
        }
        releaseCamera = {
            cameraState.removeObserver(observer)
            analysis.clearAnalyzer()
            current.unbind(preview, analysis)
            releaseCamera = null
        }
        watchStartup { tryNext() }
        cameraState.observe(activity, observer)
    }

    private fun watchStartup(expired: () -> Unit) {
        deadline = Runnable { if (!stopped) expired() }.also { main.postDelayed(it, 7_000) }
    }

    private fun clearDeadline() {
        deadline?.let { main.removeCallbacks(it) }
        deadline = null
    }

    fun stop() {
        stopped = true
        clearDeadline()
        releaseCamera?.invoke()
        executor.shutdown()
    }
}

internal fun scanCameraPriority(lensFacing: Int?): Int = when (lensFacing) {
    CameraSelector.LENS_FACING_BACK -> 0
    CameraSelector.LENS_FACING_FRONT -> 2
    else -> 1
}

internal enum class ScanErrorAction { KEEP_CAMERA, WAIT_FOR_RECOVERY, TRY_NEXT_CAMERA }

internal fun scanErrorAction(state: CameraState, deadlineRunning: Boolean): ScanErrorAction {
    val error = state.error ?: return ScanErrorAction.KEEP_CAMERA
    if (error.type == CameraState.ErrorType.CRITICAL) return ScanErrorAction.TRY_NEXT_CAMERA
    // CameraX retries recoverable errors. Repeated state updates must not extend the deadline.
    return if (deadlineRunning) ScanErrorAction.KEEP_CAMERA else ScanErrorAction.WAIT_FOR_RECOVERY
}

internal fun readQr(data: ByteArray, rowStride: Int, width: Int, height: Int, pixelStride: Int = 1): String? {
    if (width <= 0 || height <= 0 || pixelStride <= 0) return null
    val rowSize = (width - 1L) * pixelStride + 1
    if (rowStride < rowSize || (height - 1L) * rowStride + rowSize > data.size) return null
    // Some cameras omit padding after the final row. ZXing needs a complete luminance rectangle.
    val pixels = if (rowStride == width && pixelStride == 1) data else ByteArray(width * height).apply {
        for (y in 0 until height) {
            if (pixelStride == 1) {
                data.copyInto(this, y * width, y * rowStride, y * rowStride + width)
            } else {
                for (x in 0 until width) this[y * width + x] = data[y * rowStride + x * pixelStride]
            }
        }
    }
    val source = PlanarYUVLuminanceSource(pixels, width, height, 0, 0, width, height, false)
    fun decode(bitmap: BinaryBitmap): String? = try {
        QRCodeReader().decode(bitmap, mapOf(DecodeHintType.TRY_HARDER to true)).text
    } catch (_: ReaderException) {
        null
    }
    return decode(BinaryBitmap(HybridBinarizer(source)))
        ?: decode(BinaryBitmap(HybridBinarizer(source.invert())))
}
