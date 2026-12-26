// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import org.junit.Assert.*
import org.junit.Test

class MainPictureTest {
    @Test fun aReplyForTheWrongDisplayIsNotAPicture() {
        // A saved Second view asks for Main first, then learns there are two displays.
        val picture = MainPicture()
        assertFalse(picture.accept(Screen.MAIN, Screen.SECOND, sideActive = false, requested = Screen.MAIN))
        assertFalse(picture.shown)
        assertTrue(picture.accept(Screen.SECOND, Screen.SECOND, sideActive = false, requested = Screen.SECOND))
        assertTrue(picture.shown)
    }

    @Test fun theSecondWindowFrameDoesNotCount() {
        val picture = MainPicture()
        assertFalse(picture.accept(Screen.SECOND, Screen.MAIN, sideActive = true, requested = Screen.SECOND))
        // Without a second display the reply comes back as Main, still for the side window.
        assertFalse(picture.accept(Screen.MAIN, Screen.MAIN, sideActive = true, requested = Screen.SECOND))
        assertFalse(picture.shown)
    }

    @Test fun displaySwitchesKeepThePictureAndALostSessionDropsIt() {
        val picture = MainPicture()
        picture.accept(Screen.BOTH, Screen.BOTH, sideActive = false, requested = Screen.BOTH)
        assertFalse(picture.accept(Screen.BOTH, Screen.MAIN, sideActive = false, requested = Screen.BOTH))
        assertTrue(picture.shown)
        picture.reset()
        assertFalse(picture.shown)
    }

    @Test fun aReplacedDisplayHasNoPictureUntilItsNextFrame() {
        val picture = MainPicture()
        picture.accept(Screen.SECOND, Screen.SECOND, sideActive = false, requested = Screen.SECOND)
        picture.reset()
        // A reply for another display can't bring the progress spinner down.
        assertFalse(picture.accept(Screen.MAIN, Screen.SECOND, sideActive = false, requested = Screen.MAIN))
        assertFalse(picture.shown)
        assertTrue(picture.accept(Screen.SECOND, Screen.SECOND, sideActive = false, requested = Screen.SECOND))
        assertTrue(picture.shown)
    }
}
