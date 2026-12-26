// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import kotlin.math.roundToInt

internal enum class PairhopEvent {
    READY, CONTROL_ON, CONTROL_OFF, SECOND_ON, SECOND_OFF, VIRTUAL_ON, VIRTUAL_OFF,
    SKYDIVE_IDLE, SKYDIVE_STARTING, SKYDIVE_LISTENING, SKYDIVE_UNCONFIRMED;

    val isSkydiveStatus: Boolean get() = when (this) {
        SKYDIVE_IDLE, SKYDIVE_STARTING, SKYDIVE_LISTENING, SKYDIVE_UNCONFIRMED -> true
        else -> false
    }

    companion object {
        fun parse(message: String): PairhopEvent? = when (message) {
            "PH1:ready" -> READY
            "PH1:control:on" -> CONTROL_ON
            "PH1:control:off" -> CONTROL_OFF
            "PH1:second:on" -> SECOND_ON
            "PH1:second:off" -> SECOND_OFF
            "PH1:virtual:on" -> VIRTUAL_ON
            "PH1:virtual:off" -> VIRTUAL_OFF
            "PH1:skydive:idle" -> SKYDIVE_IDLE
            "PH1:skydive:starting" -> SKYDIVE_STARTING
            "PH1:skydive:listening" -> SKYDIVE_LISTENING
            "PH1:skydive:unconfirmed" -> SKYDIVE_UNCONFIRMED
            else -> null
        }
    }
}

// The mic belongs to the main window, which holds the only mic control and status.
internal fun mustMuteForFocus(micLive: Boolean, mainFocused: Boolean): Boolean = micLive && !mainFocused

// Sending audio is not the same as Skydive hearing it, so say which one is true.
internal fun skydiveLabel(state: PairhopEvent?, sending: Boolean): String = when (state) {
    PairhopEvent.SKYDIVE_IDLE -> if (sending) "Skydive not listening yet" else "Skydive idle"
    PairhopEvent.SKYDIVE_STARTING -> if (sending) "Starting Skydive… not listening yet" else "Starting Skydive…"
    PairhopEvent.SKYDIVE_LISTENING -> "Skydive listening"
    PairhopEvent.SKYDIVE_UNCONFIRMED -> "Check Skydive on Mac"
    else -> ""
}

// In split view the user can move focus between the two visible solo canvases.
internal fun controlCovers(requested: Screen?, target: Screen, split: Boolean): Boolean =
    requested != null && requested != Screen.BOTH && target != Screen.BOTH && (split || requested == target)

internal fun DesktopPointer.command(screen: Screen): String? {
    val display = when (screen) {
        Screen.MAIN -> 0
        Screen.SECOND -> 1
        Screen.BOTH -> return null
    }
    fun PointerPoint.wire() = "${(x * 10_000).roundToInt()} ${(y * 10_000).roundToInt()}"
    return when (this) {
        is DesktopPointer.Click -> "tap $display ${point.wire()}"
        is DesktopPointer.Drag -> "drag $display ${from.wire()} ${to.wire()}"
        is DesktopPointer.Scroll -> {
            if (!vertical.isFinite() || vertical == 0f) return null
            val lines = vertical.coerceIn(-10f, 10f).roundToInt().let {
                if (it == 0) (if (vertical > 0f) 1 else -1) else it
            }
            "scroll $display ${point.wire()} $lines"
        }
    }
}
