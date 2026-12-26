// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"image/jpeg"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestSession(t *testing.T) {
	token := strings.Repeat("a", 43)
	s := httptest.NewServer(&Host{demo: true, token: token})
	defer s.Close()
	dial := func(secret, origin string) (*websocket.Conn, int) {
		h := http.Header{"Authorization": []string{"Bearer " + secret}}
		if origin != "" {
			h.Set("Origin", origin)
		}
		c, r, e := websocket.DefaultDialer.Dial("ws"+s.URL[4:]+"/session", h)
		if r == nil {
			t.Fatal(e)
		}
		return c, r.StatusCode
	}
	if _, code := dial(strings.Repeat("b", 43), ""); code != 401 {
		t.Fatal(code)
	}
	if _, code := dial(token, "https://example.org"); code != 401 {
		t.Fatal(code)
	}
	c, code := dial(token, "")
	if code != 101 {
		t.Fatal(code)
	}
	defer c.Close()
	if _, code = dial(token, ""); code != 409 {
		t.Fatal(code)
	}
	c.SetReadDeadline(time.Now().Add(time.Second * 3))
	for _, op := range []string{"mic", "mute", "move", "click", "type", "frame"} {
		request := Event{Op: op, X: 0.2, Y: 0.2, Text: "ok"}
		if op != "frame" {
			request.XR = "meta"
		}
		if e := c.WriteJSON(request); e != nil {
			t.Fatal(e)
		}
		if op == "mic" || op == "mute" {
			c.WriteMessage(websocket.BinaryMessage, make([]byte, 960))
		}
	}
	_, b, e := c.ReadMessage()
	if e != nil {
		t.Fatal(e)
	}
	img, e := jpeg.Decode(bytes.NewReader(b))
	if e != nil {
		t.Fatal(e)
	}
	r, _, _, _ := img.At(163, 104).RGBA()
	center, _, _, _ := img.At(403, 254).RGBA()
	if r > 50000 || center < 50000 {
		t.Fatal("a legacy input moved the demo pointer")
	}
	c.WriteJSON(Event{Op: "click", X: 2})
	if _, _, e = c.ReadMessage(); e == nil {
		t.Fatal("out of bounds accepted")
	}
}
func TestSecondDisplaySharingRequiresHostConsent(t *testing.T) {
	host := Host{}
	if host.allowsSecondDisplay() {
		t.Fatal("a paired device can request the second display without host consent")
	}
	host.secondDisplay = true
	if host.allowsSecondDisplay() != (runtime.GOOS == "darwin") {
		t.Fatal("second display sharing must require consent and a Mac host")
	}
	for _, mode := range []string{"second", "pair", "second-detail", "pair-detail"} {
		frame, count := demoFrame(parseFrameRequest(mode, true), false)
		im, err := jpeg.Decode(bytes.NewReader(frame))
		if err != nil || count != 1 {
			t.Fatalf("%s did not return a single JPEG without consent: %v", mode, err)
		}
		r, _, b, _ := im.At(400, 150).RGBA()
		wantWidth := 800
		if strings.HasSuffix(mode, "-detail") {
			wantWidth *= 2
		}
		if r >= b || im.Bounds().Dx() != wantWidth {
			t.Fatalf("%s showed more than the main display without consent", mode)
		}
	}
}

func TestLiveFrameCaptureReceivesHostConsent(t *testing.T) {
	for _, consent := range []bool{false, true} {
		for _, mode := range []string{"second", "pair", "second-detail", "pair-detail"} {
			host := Host{secondDisplay: consent}
			request := parseFrameRequest(mode, true)
			expected := consent && runtime.GOOS == "darwin"
			called := false
			host.captureFrame(request, func(received frameRequest, allowSecond bool) ([]byte, int) {
				called = true
				if received != request || allowSecond != expected {
					t.Errorf("%s with consent=%t: request %v, allowSecond=%t", mode, consent, received, allowSecond)
				}
				return nil, 1
			})
			if !called {
				t.Errorf("%s with consent=%t did not reach the live capture path", mode, consent)
			}
		}
	}
}

func TestDetailFrameWriteBudget(t *testing.T) {
	small := frameWriteBudget(parseFrameRequest("main-detail", true), 256*1024)
	large := frameWriteBudget(parseFrameRequest("pair-detail", true), 4*1024*1024)
	bounded := frameWriteBudget(parseFrameRequest("pair-detail", true), 8*1024*1024)
	legacy := frameWriteBudget(parseFrameRequest("pair", false), 4*1024*1024)
	if legacy != 3*time.Second || small <= legacy || large < 8*time.Second || bounded <= large || bounded >= detailReadTimeout {
		t.Fatalf("unexpected budgets: legacy=%v small=%v large=%v maximum=%v", legacy, small, large, bounded)
	}
}

func TestFramePairOptIn(t *testing.T) {
	token := strings.Repeat("t", 43)
	server := httptest.NewServer(&Host{demo: true, token: token})
	defer server.Close()
	header := http.Header{"Authorization": []string{"Bearer " + token}}
	conn, _, err := websocket.DefaultDialer.Dial("ws"+server.URL[4:]+"/session", header)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	pairWidth := 800
	if runtime.GOOS == "darwin" {
		pairWidth = 1616
	}
	for _, request := range []struct {
		text  string
		width int
	}{
		{"", 800},
		{"pair", pairWidth},
		{"", 800},
		{"PAIR", 800},
	} {
		conn.SetReadDeadline(time.Now().Add(3 * time.Second))
		if err := conn.WriteJSON(Event{Op: "frame", Text: request.text}); err != nil {
			t.Fatal(err)
		}
		kind, data, err := conn.ReadMessage()
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.BinaryMessage || len(data) > 8*1024*1024 {
			t.Fatalf("frame %q returned kind %d, %d bytes", request.text, kind, len(data))
		}
		img, err := jpeg.Decode(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		if bounds := img.Bounds(); bounds.Dx() != request.width || bounds.Dy() != 500 {
			t.Fatalf("frame %q is %v, want %dx500", request.text, bounds.Size(), request.width)
		}
		if request.width == 1616 {
			leftR, _, leftB, _ := img.At(400, 200).RGBA()
			rightR, _, rightB, _ := img.At(1216, 200).RGBA()
			gapR, gapG, gapB, _ := img.At(808, 200).RGBA()
			if leftB <= leftR || rightR <= rightB || gapR > 4096 || gapG > 4096 || gapB > 4096 {
				t.Fatal("pair must contain two distinct displays with a dark divider")
			}
		}
	}
}

func TestXRFrameModes(t *testing.T) {
	token := strings.Repeat("t", 43)
	server := httptest.NewServer(&Host{demo: true, token: token})
	defer server.Close()
	header := http.Header{"Authorization": []string{"Bearer " + token}}
	conn, _, err := websocket.DefaultDialer.Dial("ws"+server.URL[4:]+"/session", header)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	mac := runtime.GOOS == "darwin"
	for _, test := range []struct {
		mode, xr      string
		width, height int
	}{
		{"main", "aura", 800, 500},
		{"second", "aura", 800, 500},
		{"pair", "android", 1616, 500},
		{"main-detail", "aura", 1600, 1000},
		{"second-detail", "aura", 1600, 1000},
		{"pair-detail", "android", 3232, 1000},
		{"pair", "ios", 1616, 500},
		{"second", "meta", 800, 500},
		{"main-detail", "meta", 1600, 1000},
		{"main", "ios", 800, 500},
		{"", "", 800, 500},
		{"main", "other", 800, 500},
	} {
		conn.SetReadDeadline(time.Now().Add(10 * time.Second))
		if err := conn.WriteJSON(Event{Op: "frame", Text: test.mode, XR: test.xr}); err != nil {
			t.Fatal(err)
		}
		if test.xr == "aura" || test.xr == "android" || test.xr == "ios" || test.xr == "meta" {
			want := "XR1:1"
			if mac {
				want = "XR1:2"
			}
			kind, data, err := conn.ReadMessage()
			if err != nil || kind != websocket.TextMessage || string(data) != want {
				t.Fatalf("%s metadata: %d %q %v", test.mode, kind, data, err)
			}
		}
		kind, data, err := conn.ReadMessage()
		if err != nil || kind != websocket.BinaryMessage || len(data) > 8*1024*1024 {
			t.Fatalf("%s JPEG: kind %d, %d bytes, %v", test.mode, kind, len(data), err)
		}
		image, err := jpeg.Decode(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		if !mac && strings.HasPrefix(test.mode, "pair") {
			test.width = 800 * (test.height / 500)
		}
		if image.Bounds().Dx() != test.width || image.Bounds().Dy() != test.height {
			t.Fatalf("%s size %v, want %dx%d", test.mode, image.Bounds().Size(), test.width, test.height)
		}
		r, _, b, _ := image.At(test.width/4, test.height/4).RGBA()
		if (r > b) != (mac && strings.HasPrefix(test.mode, "second")) {
			t.Fatalf("%s returned wrong display", test.mode)
		}
	}
}

func TestXRViewerIdentityTransitions(t *testing.T) {
	for _, test := range []struct {
		current, request, next string
		metadata               bool
	}{
		{"", "ios", "ios", true},
		{"", "meta", "meta", true},
		{"ios", "meta", "meta", true},
		{"meta", "ios", "ios", true},
		{"meta", "meta", "meta", true},
		{"meta", "", "meta", false},
		{"meta", "Meta", "meta", false},
		{"", "aura", "aura", true},
		{"", "android", "android", true},
		{"aura", "android", "aura", true},
		{"aura", "meta", "aura", true},
		{"meta", "aura", "meta", true},
	} {
		metadata, next := xrFrameClient(test.current, test.request)
		if metadata != test.metadata || next != test.next {
			t.Errorf("%q to %q: got (%t, %q), want (%t, %q)", test.current, test.request, metadata, next, test.metadata, test.next)
		}
	}
}

func TestValidation(t *testing.T) {
	for _, v := range []Event{{Op: "unknown"}, {Op: "move", Y: -1}, {Op: "type", Text: strings.Repeat("A", 1025)}, {Op: "type", Text: "a\x00"}} {
		if valid(v) {
			t.Fatal(v.Op)
		}
	}
}

func TestMicReportWaitsForPlayback(t *testing.T) {
	windows := micReport{afterPlay: true}
	if windows.start() {
		t.Fatal("reported before the cable played")
	}
	if !windows.played() || windows.played() || windows.start() || windows.played() {
		t.Fatal("want one report per turn")
	}
	windows.stop()
	if windows.start() || !windows.played() {
		t.Fatal("next turn not reported")
	}
	other := micReport{}
	if !other.start() || other.played() {
		t.Fatal("changed event order elsewhere")
	}
}
