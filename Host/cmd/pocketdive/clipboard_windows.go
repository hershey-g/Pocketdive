// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"syscall"
	"unsafe"

	"github.com/lxn/win"
	"golang.org/x/sys/windows"
)

// The R1: URI is a reusable credential. Never send it to a browser or
// the shell. Ask Windows to exclude this entry from history and cloud sync.
func copyInvitation(owner win.HWND, invitation string) bool {
	if invitation == "" {
		return false
	}
	marker, _, _ := windows.NewLazySystemDLL("user32.dll").NewProc("RegisterClipboardFormatW").Call(
		uintptr(unsafe.Pointer(wide("ExcludeClipboardContentFromMonitorProcessing"))))
	text, err := syscall.UTF16FromString(invitation)
	if err != nil || marker == 0 || !win.OpenClipboard(owner) {
		return false
	}
	defer win.CloseClipboard()
	return win.EmptyClipboard() && publish(uint32(marker), []uint16{1, 0}) && publish(win.CF_UNICODETEXT, text)
}

func publish(format uint32, data []uint16) bool {
	mem := win.GlobalAlloc(win.GMEM_MOVEABLE, uintptr(len(data))*2)
	if mem == 0 {
		return false
	}
	ptr := win.GlobalLock(mem)
	if ptr != nil {
		copy(unsafe.Slice((*uint16)(ptr), len(data)), data)
		win.GlobalUnlock(mem)
		if win.SetClipboardData(format, win.HANDLE(mem)) != 0 {
			return true
		} // Windows owns it.
	}
	win.GlobalFree(mem)
	return false
}
