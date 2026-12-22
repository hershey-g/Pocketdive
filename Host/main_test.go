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
		if e := c.WriteJSON(Event{Op: op, X: 0.2, Y: 0.2, Text: "ok"}); e != nil {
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
	if host.wantsDisplayPair("pair") {
		t.Fatal("a paired device can request the second display without host consent")
	}
	host.secondDisplay = true
	if host.wantsDisplayPair("pair") != (runtime.GOOS == "darwin") {
		t.Fatal("second display sharing must require consent and a Mac host")
	}
	if host.wantsDisplayPair("") {
		t.Fatal("ordinary frame requests must still show the main display after host consent")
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
	conn.SetReadDeadline(time.Now().Add(3 * time.Second))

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

func TestValidation(t *testing.T) {
	for _, v := range []Event{{Op: "unknown"}, {Op: "move", Y: -1}, {Op: "type", Text: strings.Repeat("A", 1025)}, {Op: "type", Text: "a\x00"}} {
		if valid(v) {
			t.Fatal(v.Op)
		}
	}
}
