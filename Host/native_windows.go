// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"image"
	"image/jpeg"
	"runtime"
	"strings"
	"unsafe"

	"github.com/kbinani/screenshot"
	"github.com/lxn/win"
	"golang.org/x/image/draw"
	"golang.org/x/sys/windows"
)

var user = windows.NewLazySystemDLL("user32.dll")
var monitorFromRect = user.NewProc("MonitorFromRect")

func init() { user.NewProc("SetProcessDPIAware").Call() }

func primaryDisplay() (win.HMONITOR, image.Rectangle) {
	// The primary display contains the virtual desktop origin.
	origin := win.RECT{Right: 1, Bottom: 1}
	handle, _, _ := monitorFromRect.Call(uintptr(unsafe.Pointer(&origin)), win.MONITOR_DEFAULTTONULL)
	monitor := win.HMONITOR(handle)
	var info win.MONITORINFO
	info.CbSize = uint32(unsafe.Sizeof(info))
	if monitor == 0 || !win.GetMonitorInfo(monitor, &info) {
		return 0, image.Rectangle{}
	}
	return monitor, primaryBounds(info)
}

func primaryBounds(info win.MONITORINFO) image.Rectangle {
	if info.DwFlags&win.MONITORINFOF_PRIMARY == 0 {
		return image.Rectangle{}
	}
	r := info.RcMonitor
	return image.Rectangle{Min: image.Pt(int(r.Left), int(r.Top)), Max: image.Pt(int(r.Right), int(r.Bottom))}
}

func capture() []byte {
	monitor, r := primaryDisplay()
	if r.Empty() {
		return nil
	}
	src, e := screenshot.CaptureRect(r)
	if e != nil {
		return nil
	}
	// Discard a frame if the primary monitor changed during capture.
	if current, bounds := primaryDisplay(); monitor != current || r != bounds {
		return nil
	}
	if r.Dx() > 1280 {
		dst := image.NewRGBA(image.Rect(0, 0, 1280, 1280*r.Dy()/r.Dx()))
		draw.ApproxBiLinear.Scale(dst, dst.Bounds(), src, src.Bounds(), draw.Src, nil)
		src = dst
	}
	var b bytes.Buffer
	jpeg.Encode(&b, src, &jpeg.Options{Quality: 64})
	return b.Bytes()
}

var mm = windows.NewLazySystemDLL("winmm.dll")
var out uintptr

type waveHeader struct {
	Data             *byte
	Length, Recorded uint32
	User             uintptr
	Flags, Loops     uint32
	Next, Reserved   uintptr
}
type wavePacket struct {
	h   waveHeader
	pin runtime.Pinner
}

var packets []*wavePacket

func release() {
	for len(packets) > 0 {
		p := packets[0]
		r, _, _ := mm.NewProc("waveOutUnprepareHeader").Call(out, uintptr(unsafe.Pointer(&p.h)), unsafe.Sizeof(p.h))
		if r != 0 {
			break
		}
		p.pin.Unpin()
		packets = packets[1:]
	}
}
func stopAudio() {
	if out != 0 {
		mm.NewProc("waveOutReset").Call(out)
		release()
		mm.NewProc("waveOutClose").Call(out)
		out = 0
	}
}
func play(b []byte) bool {
	if out == 0 {
		count, _, _ := mm.NewProc("waveOutGetNumDevs").Call()
		for i := uintptr(0); i < count; i++ {
			var caps struct {
				IDs, Version               uint32
				Name                       [32]uint16
				Formats, Channels, Support uint32
			}
			n, _, _ := mm.NewProc("waveOutGetDevCapsW").Call(i, uintptr(unsafe.Pointer(&caps)), unsafe.Sizeof(caps))
			if n != 0 || !strings.HasPrefix(windows.UTF16ToString(caps.Name[:]), "CABLE Input (VB-Audio") {
				continue
			}
			fmt := [9]uint16{1, 1, 24000, 0, 48000, 0, 2, 16, 0}
			n, _, _ = mm.NewProc("waveOutOpen").Call(uintptr(unsafe.Pointer(&out)), i, uintptr(unsafe.Pointer(&fmt)), 0, 0, 0)
			if n != 0 {
				return false
			}
			break
		}
		if out == 0 {
			return false
		}
	}
	release()
	if len(packets) >= 6 {
		return true
	}
	p := &wavePacket{h: waveHeader{Data: &b[0], Length: uint32(len(b))}}
	p.pin.Pin(p)
	p.pin.Pin(&b[0])
	n, _, _ := mm.NewProc("waveOutPrepareHeader").Call(out, uintptr(unsafe.Pointer(&p.h)), unsafe.Sizeof(p.h))
	if n != 0 {
		p.pin.Unpin()
		return false
	}
	packets = append(packets, p)
	n, _, _ = mm.NewProc("waveOutWrite").Call(out, uintptr(unsafe.Pointer(&p.h)), unsafe.Sizeof(p.h))
	return n == 0
}

func pairhopDisplayActive(uint32) bool   { return false }
func pairhopLegacySecondDisplay() uint32 { return 0 }

func capturePrivateFrame(_ frameRequest, _ bool) ([]byte, int) { return capture(), 1 }

func captureDisplay(_ uint32, _ bool) []byte { return capture() }
func cableAvailable() bool                   { return false }

// Windows has no menu voice route.
func takeRenderPeak() int { return -1 }
