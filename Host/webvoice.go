// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

const defaultSite = "https://pocketdive.ai"

// The pairing site. A fork can run its own copy of Web/ and point the Mac at
// it with POCKETDIVE_SITE. Anything but a bare https origin falls back.
var webOrigin = siteOrigin(os.Getenv("POCKETDIVE_SITE"))

func siteOrigin(value string) string {
	u, err := url.Parse(value)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Host == "" || u.Port() != "" ||
		u.Hostname() != strings.ToLower(u.Hostname()) || !strings.Contains(u.Hostname(), ".") ||
		(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" || u.Opaque != "" ||
		strings.ContainsAny(value, "?#%[") {
		return defaultSite
	}
	return "https://" + u.Hostname()
}

const webAddr = "127.0.0.1:49877"

// A separate entry point for the *Mac* tab. No R1 identity, LAN listener,
// desktop capture, or input dispatcher is reachable here. The parent writes
// the ephemeral key and, after local consent, one approval over a private pipe.
func runWebVoice(demo bool) error {
	if !panel {
		return errors.New("web voice requires a menu pipe")
	}
	lines := bufio.NewScanner(io.LimitReader(os.Stdin, 1024))
	if !lines.Scan() || len(lines.Text()) != 64 {
		return errors.New("missing web session")
	}
	key, err := hex.DecodeString(lines.Text())
	if err != nil {
		return errors.New("invalid web session")
	}
	approved := make(chan string, 1)
	done := make(chan struct{})
	go func() {
		defer close(done)
		if lines.Scan() {
			approved <- lines.Text()
		}
		// EOF (parent exit) or any further input revokes this session.
		lines.Scan()
	}()
	ln, err := net.Listen("tcp4", webAddr)
	if err != nil {
		return errors.New("web voice port unavailable")
	}
	defer ln.Close()
	used := make(chan struct{})
	h := &voiceHandler{key: key, demo: demo, approved: approved, started: used, finished: make(chan struct{})}
	srv := &http.Server{Handler: h, ReadHeaderTimeout: 3 * time.Second, IdleTimeout: 5 * time.Second, MaxHeaderBytes: 4096}
	defer srv.Close()
	go func() { _ = srv.Serve(ln) }()
	emit("web", "ready")
	select {
	case <-done:
		return nil
	case <-time.After(45 * time.Second):
		return nil
	case <-used:
	}
	// Hijacked WebSockets are closed by their handler or by process exit.
	_ = ln.Close()
	select {
	case <-done:
	case <-h.finished:
	}
	return nil
}

type voiceHandler struct {
	key               []byte
	demo              bool
	approved          <-chan string
	claimed           atomic.Bool
	started, finished chan struct{}
}

func webMAC(key []byte, role, code string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("pocketdive-voice-v1/" + role + "/" + code))
	return mac.Sum(nil)
}

func (h *voiceHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	origins := r.Header.Values("Origin")
	if r.Host != webAddr || r.URL.RequestURI() != "/voice" || len(origins) != 1 ||
		!(origins[0] == webOrigin || (h.demo && origins[0] == "http://127.0.0.1:5173")) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	up := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }} // exact allowlist above
	c, err := up.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer c.Close()
	c.SetReadLimit(1024)
	c.SetReadDeadline(time.Now().Add(4 * time.Second))
	k, b, err := c.ReadMessage()
	var hello struct{ Proof, Code string }
	if err != nil || k != websocket.TextMessage || json.Unmarshal(b, &hello) != nil || len(hello.Code) != 6 ||
		strings.Trim(hello.Code, "0123456789") != "" {
		return
	}
	sig, err := base64.StdEncoding.DecodeString(hello.Proof)
	if err != nil || !hmac.Equal(sig, webMAC(h.key, "browser", hello.Code)) || !h.claimed.CompareAndSwap(false, true) {
		return
	}
	close(h.started)
	defer close(h.finished)
	send := func(stage string) error {
		c.SetWriteDeadline(time.Now().Add(2 * time.Second))
		return c.WriteJSON(map[string]string{"stage": stage, "proof": base64.StdEncoding.EncodeToString(webMAC(h.key, "mac", hello.Code))})
	}
	if send("confirm") != nil {
		return
	}
	emit("confirm", hello.Code)
	select {
	case answer := <-h.approved:
		if answer != "allow "+hello.Code {
			return
		}
	case <-time.After(60 * time.Second):
		return
	}
	if send("ready") != nil {
		return
	}
	emit("session", "browser")
	defer emit("session", "-")
	var speaking bool
	mute := func() {
		if speaking {
			if !h.demo {
				stopAudio()
			}
			speaking = false
			emit("voice", 0)
		}
	}
	defer mute()
	// Browser timers can be throttled while another Mac tab is in front.
	// A WebSocket pong proves the local socket is alive even then. It must
	// never extend the much shorter deadline for active microphone audio.
	c.SetPongHandler(func(string) error {
		if speaking {
			return nil
		}
		return c.SetReadDeadline(time.Now().Add(16 * time.Second))
	})
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	go func() {
		for {
			select {
			case <-h.finished:
				return
			case <-ticker.C:
				if c.WriteControl(websocket.PingMessage, nil, time.Now().Add(time.Second)) != nil {
					return
				}
			}
		}
	}()
	var meter, window, last time.Time
	frames := 0
	for {
		// Silence, a suspended tab or a missing heartbeat must release Skydive.
		deadline := time.Now().Add(16 * time.Second)
		if speaking {
			deadline = last.Add(2 * time.Second)
		}
		c.SetReadDeadline(deadline)
		kind, data, err := c.ReadMessage()
		if err != nil {
			return
		}
		now := time.Now()
		if now.Sub(window) >= time.Second {
			window = now
			frames = 0
		}
		frames++
		if frames > 95 {
			return
		}
		if kind == websocket.TextMessage {
			switch string(data) {
			case "ping":
				continue
			case "mute":
				mute()
				continue
			default:
				return
			}
		}
		// Exactly 20 ms of mono little-endian signed 16-bit PCM at 24 kHz.
		if kind != websocket.BinaryMessage || len(data) != 960 {
			return
		}
		if !h.demo && !play(data) {
			mute()
			_ = send("audio-error")
			emit("error", "audio")
			return
		}
		last = now
		if !speaking {
			speaking = true
			emit("voice", 1)
		}
		if now.Sub(meter) > 75*time.Millisecond {
			meter = now
			emit("peak", audioPeak(data))
		}
	}
}

func audioPeak(data []byte) int {
	peak := 0
	for i := 0; i+1 < len(data); i += 2 {
		v := int(int16(binary.LittleEndian.Uint16(data[i:])))
		if v < 0 {
			v = -v
		}
		if v > peak {
			peak = v
		}
	}
	return peak
}
