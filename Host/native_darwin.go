// SPDX-License-Identifier: GPL-3.0-only

package main

/*
#cgo CFLAGS: -mmacosx-version-min=14.0
#cgo LDFLAGS: -framework Foundation -framework ApplicationServices -framework ScreenCaptureKit -framework AudioToolbox -framework CoreAudio -framework ImageIO
#include <stdlib.h>
void *grab(int *, unsigned int);
void *grabPair(int *);
int cableAvailableNative(void);
int audio(void*,int);
void silence(void);
int takeRenderPeak(void);
*/
import "C"
import "unsafe"

func cableAvailable() bool { return C.cableAvailableNative() != 0 }
func capture() []byte      { return captureDisplay(0) }
func captureDisplay(id uint32) []byte {
	var n C.int
	p := C.grab(&n, C.uint(id))
	if p == nil {
		return nil
	}
	defer C.free(p)
	return C.GoBytes(p, n)
}
func capturePair() []byte {
	var n C.int
	p := C.grabPair(&n)
	if p == nil {
		return nil
	}
	defer C.free(p)
	return C.GoBytes(p, n)
}
func play(b []byte) bool { return C.audio(unsafe.Pointer(&b[0]), C.int(len(b))) != 0 }
func stopAudio()         { C.silence() }

func takeRenderPeak() int { return int(C.takeRenderPeak()) }
