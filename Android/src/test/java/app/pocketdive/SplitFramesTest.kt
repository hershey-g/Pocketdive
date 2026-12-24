// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test

class SplitFramesTest {
    @Test fun splitRequestsAlternateSoloFramesAndKeepOneGeneration() {
        val split = SplitFrames()
        assertEquals(FrameRequest(Screen.MAIN, false, 4), split.request(4))
        assertEquals(FrameRequest(Screen.SECOND, false, 4), split.request(4))
        assertEquals(FrameRequest(Screen.MAIN, false, 5), split.request(5))
        split.reset()
        assertEquals(FrameRequest(Screen.MAIN, false, 6), split.request(6))
    }

    @Test fun onlyAConfirmedSecondFrameCanReachTheSideWindow() {
        val split = SplitFrames()
        val main = split.request(1)
        val second = split.request(1)
        assertFalse(split.isSecond(main, 2))
        assertFalse(split.isSecond(second, null))
        assertFalse(split.isSecond(second, 1))
        assertTrue(split.isSecond(second, 2))
    }

    @Test fun detailUsesZoomOrAWideViewportOnAFastLink() {
        assertFalse(wantsFrameDetail(Screen.BOTH, 2f, 1600f, 100))
        assertFalse(wantsFrameDetail(Screen.MAIN, 1f, 1200f, 100))
        assertFalse(wantsFrameDetail(Screen.MAIN, 1f, 1600f, null))
        assertFalse(wantsFrameDetail(Screen.MAIN, 1f, 1600f, 180))
        assertTrue(wantsFrameDetail(Screen.MAIN, 1f, 1600f, 179))
        assertTrue(wantsFrameDetail(Screen.SECOND, 1.4f, 1200f, null))
    }
}
