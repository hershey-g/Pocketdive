// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unsafe"

	"pocketdive.local/host/cmd/pocketdive/internal/panel"

	"github.com/lxn/win"
	qr "github.com/skip2/go-qrcode"
	"golang.org/x/sys/windows"
)

const (
	refreshID = 101 + iota
	shareID
	qrID
	copyID
	resetID
	aboutID
)

var (
	instance                                      = win.GetModuleHandle(nil)
	window, heading, network                      win.HWND
	refresh, share, showQR, copyLink, reset, hint win.HWND

	addresses []string
	state     panel.State
	child     *exec.Cmd
	control   io.WriteCloser
	events    chan string
	bitmap    [][]bool
	protected bool
	wts       = windows.NewLazySystemDLL("wtsapi32.dll")
)

func wide(s string) *uint16 { return syscall.StringToUTF16Ptr(s) }

var dpi int32 = 96

func px(v int32) int32 { return (v*dpi + 48) / 96 }

func sendString(h win.HWND, msg uint32, s string) {
	text := wide(s)
	win.SendMessage(h, msg, 0, uintptr(unsafe.Pointer(text)))
	runtime.KeepAlive(text)
}
func label(h win.HWND, s string) {
	sendString(h, win.WM_SETTEXT, s)
}

func scan() {
	win.SendMessage(network, win.CB_RESETCONTENT, 0, 0)
	addresses = nil
	interfaces, _ := net.Interfaces()
	for _, adapter := range interfaces {
		if adapter.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, _ := adapter.Addrs()
		for _, addr := range addrs {
			prefix, err := netip.ParsePrefix(addr.String())
			if err != nil || !panel.Eligible(prefix.Addr()) {
				continue
			}
			ip := prefix.Addr().String()
			sendString(network, win.CB_ADDSTRING, adapter.Name+"   /   "+ip)
			addresses = append(addresses, ip)
		}
	}
	win.SendMessage(network, win.CB_SETCURSEL, 0, 0)
	state = panel.State{}
	if len(addresses) == 0 {
		state.Problem = "No private IPv4 address found"
	}
	render()
}

func start(revoke bool) {
	index := win.SendMessage(network, win.CB_GETCURSEL, 0, 0)
	if index >= uintptr(len(addresses)) || child != nil {
		return
	}
	ip := addresses[index]
	exe, err := os.Executable()
	if err != nil {
		stop("Cannot locate Pairhop.")
		return
	}
	args := []string{"-panel", "-ip", ip}
	if revoke {
		args = append(args, "-reset")
	}
	cmd := exec.Command(filepath.Join(filepath.Dir(exe), "PairhopHost-Windows.exe"), args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		stop("Cannot open host control pipe.")
		return
	}
	output, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		stdin.Close()
		if output != nil {
			output.Close()
		}
		stop("Cannot start host. Check app files.")
		return
	}
	child, control = cmd, stdin
	state = panel.State{IP: ip}
	render()
	lines := make(chan string, 64)
	events = lines
	go func() {
		defer close(lines)
		scanner := bufio.NewScanner(output)
		for scanner.Scan() {
			select {
			case lines <- scanner.Text():
			default:
				return // Fail closed if the window stops processing status.
			}
		}
	}()
}

// The panel host exits on pipe EOF, including when the UI crashes.
// Reap it before letting the user bind the port again.
func stop(problem string) {
	chatRun.Add(1)
	if child != nil {
		control.Close()
		child.Process.Kill()
		child.Wait()
		child, control, events = nil, nil, nil
	}
	state = panel.State{Problem: problem}
	render()
}

func poll() {
	before := state
	for events != nil {
		select {
		case line, ok := <-events:
			if !ok {
				stop("Check address, port or credentials.")
				return
			}
			if strings.HasPrefix(line, "session ") {
				chatRun.Add(1)
			}
			// Mute cancels a launch still in progress.
			if line == "voice 0" && chatBusy {
				chatRun.Add(1)
				state.RearmChat()
			}
			if !state.Receive(line) {
				stop("Incompatible host. Check app files.")
				return
			}
		default:
			pollChat()
			if before != state {
				render()
			}
			return
		}
	}
}

func render() {
	running := child != nil
	ready := state.PairingLink() != ""
	win.EnableWindow(copyLink, ready)
	win.EnableWindow(network, !running)
	win.EnableWindow(refresh, !running)
	win.EnableWindow(share, running || len(addresses) > 0)
	win.EnableWindow(reset, !running && len(addresses) > 0)
	win.EnableWindow(showQR, ready && protected)
	if running {
		label(share, "Stop sharing")
	} else {
		label(share, "Start sharing")
	}
	label(heading, state.Status())
	bitmap = nil
	label(showQR, "Show pairing QR")
	message := "Choose your private network. Start sharing to let a paired phone or headset view the primary display.\r\n\r\nVoice needs VB-CABLE. Select CABLE Output in the receiving app.\r\n\r\nClosing this window stops sharing. Saved pairings remain valid."
	switch {
	case len(addresses) == 0:
		message = "Connect to a private Wi-Fi, Ethernet or Tailscale network, then click Refresh."
	case state.Connected:
		message = "One phone or headset is connected. Use it to unmute or mute.\r\n\r\nStop sharing disconnects it and turns off the host."
		if guide := state.Chat.Guide(); guide != "" {
			message += "\r\n\r\n" + guide
		}
	case ready && !protected:
		message = "Windows could not protect the pairing QR from screen capture. Use Copy pairing link and paste it in Pairhop."
	case ready && protected && state.Visible:
		code, err := qr.New(state.Invitation, qr.Medium)
		if err != nil {
			message = "Could not create QR code."
			state.Visible = false
			break
		}
		bitmap = code.Bitmap()
		label(showQR, "Hide pairing QR")
		message = "Scan or paste in Pairhop on your iPhone or Android XR device. Keep this reusable link private."
	case ready:
		message = "Open Pairhop on your iPhone or Android XR device and pair this PC with the QR code or link.\r\n\r\nAlready paired? Select this PC there."
	}
	height := int32(360)
	if bitmap != nil {
		height = 50
	}
	win.MoveWindow(hint, px(22), px(207), px(416), px(height), true)
	label(hint, message)
	win.InvalidateRect(window, nil, true)
}

func paint(h win.HWND) {
	var ps win.PAINTSTRUCT
	dc := win.BeginPaint(h, &ps)
	defer win.EndPaint(h, &ps)
	if len(bitmap) == 0 {
		return
	}
	step := px(310) / int32(len(bitmap))
	size := step * int32(len(bitmap))
	x, y := (px(460)-size)/2, px(260)+(px(310)-size)/2
	// With NULL_PEN, Rectangle draws one pixel less in each dimension.
	pen := win.SelectObject(dc, win.GetStockObject(win.NULL_PEN))
	brush := win.SelectObject(dc, win.GetStockObject(win.WHITE_BRUSH))
	win.Rectangle_(dc, x, y, x+size+1, y+size+1)
	win.SelectObject(dc, win.GetStockObject(win.BLACK_BRUSH))
	for i, row := range bitmap {
		for j, dark := range row {
			if dark {
				a, b := x+int32(j)*step, y+int32(i)*step
				win.Rectangle_(dc, a, b, a+step+1, b+step+1)
			}
		}
	}
	win.SelectObject(dc, brush)
	win.SelectObject(dc, pen)
}

func proc(h win.HWND, m uint32, w, l uintptr) uintptr {
	switch m {
	case win.WM_COMMAND:
		if w>>16 != 0 {
			return 0
		}
		switch uint16(w) {
		case refreshID:
			if child == nil {
				scan()
			}
		case shareID:
			if child != nil {
				stop("")
			} else {
				start(false)
			}
		case copyID:
			poll()
			if link := state.PairingLink(); link != "" {
				if copyInvitation(h, link) {
					label(hint, "Pairing link copied. Paste it in Pairhop on your phone or headset. Keep it private.")
				} else {
					label(hint, "Could not copy. Try again or scan the QR.")
				}
			}
		case qrID:
			if protected && state.Invitation != "" && !state.Connected {
				state.Visible = !state.Visible
				render()
			}
		case resetID:
			if child == nil && win.MessageBox(h, wide("Revoke every saved phone and headset and start sharing with a new pairing code?"), wide("Pairhop"), win.MB_YESNO|win.MB_DEFBUTTON2) == win.IDYES {
				start(true)
			}
		case aboutID:
			win.MessageBox(h, wide("Pairhop by Hershey G\r\nPair once. Hop anywhere.\r\n\r\n"+
				"Pairhop lets you see your PC's screens, show your phone camera and talk to Skydive from your phone.\r\n\r\nThis Windows build shares the main display and sends phone or headset microphone audio to a compatible input. When you unmute, it can open the ChatGPT app. You select Skydive yourself. Camera preview and Skydive controls are available on Mac.\r\n\r\n"+
				"Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.\r\n\r\n"+
				"Pairhop is a fork of Pocketdive by Samraaj Bath, licensed GPL-3.0-only."), wide("About Pairhop"), win.MB_OK)
		case win.IDCANCEL:
			win.DestroyWindow(h)
		}
		return 0
	case win.WM_TIMER:
		poll()
		return 0
	case win.WM_PAINT:
		paint(h)
		return 0
	case 0x02B1: // WM_WTSSESSION_CHANGE
		if w == 7 || w == 2 || w == 4 {
			stop("")
		}
	case win.WM_POWERBROADCAST:
		if w == 4 {
			stop("")
		}
	case win.WM_DESTROY:
		stop("")
		wts.NewProc("WTSUnRegisterSessionNotification").Call(uintptr(h))
		win.PostQuitMessage(0)
		return 0
	}
	return win.DefWindowProc(h, m, w, l)
}

func main() {
	runtime.LockOSThread()
	mutex, err := windows.CreateMutex(nil, false, wide("Local\\PocketdiveDesktop"))
	if err != nil {
		win.MessageBox(0, wide("Could not start. Check if Pairhop is already open."), wide("Pairhop"), 0)
		return
	}
	defer windows.CloseHandle(mutex)
	loadIcon := func(width, height int32) win.HICON {
		return win.HICON(win.LoadImage(instance, wide("PAIRHOP"), win.IMAGE_ICON,
			win.GetSystemMetrics(width), win.GetSystemMetrics(height), win.LR_DEFAULTCOLOR))
	}
	icon := loadIcon(win.SM_CXICON, win.SM_CYICON)
	smallIcon := loadIcon(win.SM_CXSMICON, win.SM_CYSMICON)
	class := win.WNDCLASSEX{
		HInstance: instance, LpszClassName: wide("PocketdiveDesktop"),
		LpfnWndProc: syscall.NewCallback(proc), HbrBackground: win.GetSysColorBrush(win.COLOR_BTNFACE),
		HIcon: icon, HIconSm: smallIcon,
	}
	class.CbSize = uint32(unsafe.Sizeof(class))
	if win.RegisterClassEx(&class) == 0 {
		return
	}
	const style = win.WS_CAPTION | win.WS_SYSMENU | win.WS_MINIMIZEBOX | win.WS_CLIPCHILDREN
	dc := win.GetDC(0)
	if value := win.GetDeviceCaps(dc, win.LOGPIXELSX); value >= 96 {
		dpi = value
	}
	win.ReleaseDC(0, dc)
	rect := win.RECT{Right: px(460), Bottom: px(631)}
	win.AdjustWindowRect(&rect, style, false)
	window = win.CreateWindowEx(0, class.LpszClassName, wide("Pairhop"), style, win.CW_USEDEFAULT, win.CW_USEDEFAULT, rect.Right-rect.Left, rect.Bottom-rect.Top, 0, 0, instance, nil)
	if window == 0 {
		return
	}
	ok, _, _ := windows.NewLazySystemDLL("user32.dll").NewProc("SetWindowDisplayAffinity").Call(uintptr(window), 0x11)
	protected = ok != 0
	registered, _, _ := wts.NewProc("WTSRegisterSessionNotification").Call(uintptr(window), 0)
	if registered == 0 || win.SetTimer(window, 1, 100, 0) == 0 {
		win.MessageBox(window, wide("Cannot monitor session changes. Reopen Pairhop."), wide("Pairhop"), 0)
		return
	}
	font := func(size int32) win.HFONT {
		lf := win.LOGFONT{LfHeight: -px(size)}
		copy(lf.LfFaceName[:], syscall.StringToUTF16("Segoe UI"))
		return win.CreateFontIndirect(&lf)
	}
	body, title := font(16), font(23)
	defer win.DeleteObject(win.HGDIOBJ(body))
	defer win.DeleteObject(win.HGDIOBJ(title))
	add := func(kind, text string, id win.HMENU, style uint32, x, y, width, height int32) win.HWND {
		c := win.CreateWindowEx(0, wide(kind), wide(text), win.WS_CHILD|win.WS_VISIBLE|style, px(x), px(y), px(width), px(height), window, id, instance, nil)
		win.SendMessage(c, win.WM_SETFONT, uintptr(body), 1)
		return c
	}
	heading = add("STATIC", "", 0, 0, 22, 18, 420, 38)
	win.SendMessage(heading, win.WM_SETFONT, uintptr(title), 1)
	network = add("COMBOBOX", "", 0, win.CBS_DROPDOWNLIST|win.WS_TABSTOP|win.WS_VSCROLL, 22, 65, 306, 240)
	refresh = add("BUTTON", "Refresh", refreshID, win.WS_TABSTOP, 338, 61, 100, 34)
	share = add("BUTTON", "", shareID, win.WS_TABSTOP, 22, 109, 199, 42)
	showQR = add("BUTTON", "", qrID, win.WS_TABSTOP, 22, 160, 199, 34)
	copyLink = add("BUTTON", "Copy pairing link", copyID, win.WS_TABSTOP, 231, 160, 207, 34)
	reset = add("BUTTON", "Revoke pairings...", resetID, win.WS_TABSTOP, 231, 109, 207, 42)
	hint = add("STATIC", "", 0, 0, 22, 207, 416, 360)
	add("STATIC", "Pairhop by Hershey G", 0, win.SS_CENTERIMAGE, 22, 581, 286, 30)
	add("BUTTON", "About", aboutID, win.WS_TABSTOP, 338, 581, 100, 30)
	// Keep the QR area clear of child controls while pairing.
	scan()
	win.ShowWindow(window, win.SW_SHOW)
	var msg win.MSG
	for win.GetMessage(&msg, 0, 0, 0) > 0 {
		if !win.IsDialogMessage(window, &msg) {
			win.TranslateMessage(&msg)
			win.DispatchMessage(&msg)
		}
	}
}
