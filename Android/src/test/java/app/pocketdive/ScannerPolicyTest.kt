// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import org.junit.Assert.assertEquals
import org.junit.Test

class ScannerPolicyTest {
    @Test fun rearThenAlternativeThenFront() {
        val cameras = listOf(CameraSelector.LENS_FACING_FRONT, CameraSelector.LENS_FACING_EXTERNAL, null,
            CameraSelector.LENS_FACING_BACK)
        assertEquals(listOf(CameraSelector.LENS_FACING_BACK, CameraSelector.LENS_FACING_EXTERNAL, null,
            CameraSelector.LENS_FACING_FRONT), cameras.sortedBy(::scanCameraPriority))
    }

    @Test fun recoverableErrorsKeepCameraAndStartAtMostOneRecoveryDeadline() {
        val retrying = CameraState.create(CameraState.Type.OPENING,
            CameraState.StateError.create(CameraState.ERROR_OTHER_RECOVERABLE_ERROR))
        val waiting = CameraState.create(CameraState.Type.PENDING_OPEN,
            CameraState.StateError.create(CameraState.ERROR_CAMERA_IN_USE))
        assertEquals(ScanErrorAction.WAIT_FOR_RECOVERY, scanErrorAction(retrying, deadlineRunning = false))
        assertEquals(ScanErrorAction.KEEP_CAMERA, scanErrorAction(retrying, deadlineRunning = true))
        assertEquals(ScanErrorAction.KEEP_CAMERA, scanErrorAction(waiting, deadlineRunning = true))
        assertEquals(ScanErrorAction.KEEP_CAMERA,
            scanErrorAction(CameraState.create(CameraState.Type.OPEN), deadlineRunning = true))
    }

    @Test fun criticalErrorTriesNextCameraImmediately() {
        val fatal = CameraState.create(CameraState.Type.CLOSED,
            CameraState.StateError.create(CameraState.ERROR_CAMERA_FATAL_ERROR))
        assertEquals(ScanErrorAction.TRY_NEXT_CAMERA, scanErrorAction(fatal, deadlineRunning = true))
        assertEquals(ScanErrorAction.TRY_NEXT_CAMERA, scanErrorAction(fatal, deadlineRunning = false))
    }
}
