// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"github.com/lxn/win"
	"golang.org/x/sys/windows"
	"os"
	"pocketdive.local/host/cmd/pocketdive/internal/panel"
	"runtime"
	"strings"
	"testing"
	"unsafe"
)

func TestWindowsPairingControls(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("PAIRHOP_DISPOSABLE_CLIPBOARD") != "1" {
		t.Skip("requires a disposable Windows desktop")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	window = win.CreateWindowEx(0, wide("STATIC"), wide("Pairhop test"), 0, 0, 0, 460, 631, 0, 0, instance, nil)
	if window == 0 {
		t.Fatal("test window")
	}
	defer win.DestroyWindow(window)
	defer func() { state = panel.State{}; window = 0 }()
	for _, control := range []*win.HWND{&hint, &showQR, &copyLink, &share, &heading, &reset, &refresh, &network} {
		*control = win.CreateWindowEx(0, wide("BUTTON"), wide(""), win.WS_CHILD, 0, 0, 100, 30, window, 0, instance, nil)
		if *control == 0 {
			t.Fatal("child window")
		}
	}
	addresses = []string{"10.0.0.1"}
	state = panel.State{IP: addresses[0]}
	key := strings.Repeat("A", 43)
	uri := strings.Join([]string{"R1", addresses[0], "windows", "UEM", key, key}, ":")
	if !state.Receive("ready " + uri) {
		t.Fatal("synthetic readiness")
	}
	protected = true
	render()
	if len(bitmap) == 0 || !win.IsWindowEnabled(copyLink) {
		t.Fatal("missing QR or copy button")
	}
	proc(window, win.WM_COMMAND, qrID, 0)
	if len(bitmap) != 0 {
		t.Fatal("hide failed")
	}
	proc(window, win.WM_COMMAND, copyID, 0)
	if !win.OpenClipboard(window) {
		t.Fatal("read clipboard")
	}
	defer win.CloseClipboard()
	defer win.EmptyClipboard()
	marker, _, _ := windows.NewLazySystemDLL("user32.dll").NewProc("RegisterClipboardFormatW").Call(uintptr(unsafe.Pointer(wide("ExcludeClipboardContentFromMonitorProcessing"))))
	if !win.IsClipboardFormatAvailable(uint32(marker)) {
		t.Fatal("missing privacy marker")
	}
	mem := win.HGLOBAL(win.GetClipboardData(win.CF_UNICODETEXT))
	ptr := win.GlobalLock(mem)
	if ptr == nil {
		t.Fatal("missing text")
	}
	got := windows.UTF16PtrToString((*uint16)(ptr))
	win.GlobalUnlock(mem)
	if got != uri {
		t.Fatal("clipboard mismatch")
	}
	proc(window, win.WM_COMMAND, qrID, 0)
	if len(bitmap) == 0 {
		t.Fatal("show failed")
	}
	state.Receive("session phone")
	render()
	if len(bitmap) != 0 || win.IsWindowEnabled(copyLink) {
		t.Fatal("still publishing while connected")
	}
}
