// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import androidx.activity.ComponentActivity
import androidx.camera.core.*
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import com.google.zxing.*
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.util.concurrent.Executors

internal class Scanner(private val activity: ComponentActivity) {
    val view = PreviewView(activity)
    private val executor = Executors.newSingleThreadExecutor()
    private var camera: ProcessCameraProvider? = null
    private var stopped = false

    fun start(result: (String?) -> Unit) {
        val future = ProcessCameraProvider.getInstance(activity)
        future.addListener({
            if (stopped) return@addListener
            try {
                val provider = future.get()
                camera = provider
                val preview = Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }
                val analysis = ImageAnalysis.Builder()
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
                analysis.setAnalyzer(executor) { image ->
                    val code = try { decode(image) } finally { image.close() }
                    if (code != null) activity.runOnUiThread { if (!stopped) result(code) }
                }
                provider.bindToLifecycle(activity, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis)
            } catch (_: Exception) {
                result(null)
            }
        }, activity.mainExecutor)
    }

    private fun decode(image: ImageProxy): String? {
        val plane = image.planes.first()
        val data = ByteArray(plane.buffer.remaining())
        plane.buffer.get(data)
        return readQr(data, plane.rowStride, image.width, image.height)
    }

    fun stop() {
        stopped = true
        camera?.unbindAll()
        executor.shutdown()
    }
}

// CameraX may add padding at the end of each row in the luminance plane.
internal fun readQr(data: ByteArray, rowStride: Int, width: Int, height: Int): String? {
    val source = PlanarYUVLuminanceSource(data, rowStride, height, 0, 0, width, height, false)
    return try {
        QRCodeReader().decode(BinaryBitmap(HybridBinarizer(source))).text
    } catch (_: ReaderException) {
        null
    }
}
