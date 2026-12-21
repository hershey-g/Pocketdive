// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/pion/webrtc/v4"
)

// Acceptance tests for "the Mac shows the code, the iPhone enters it" (mac-host track, Host/).
//
// APIs these tests require in package main (Host/):
//
//	func newPairCode() string
//	    // six ASCII digits, zero padded ("%06d"), minted with crypto/rand (never math/rand).
//	type pocketAnswer struct { ...; Entry bool `json:"entry"` }
//	    // the phone's sealed answer gains `entry`; old phones simply omit it (false).
//	type pocketRoom struct { ...; entry bool; code string }
//	    // negotiate sets r.entry = answer.Entry. When qr != "" negotiate also sets r.code = newPairCode()
//	    // and prints the pipe event `code NNNNNN` (emit("code", digits)) BEFORE the `pocket <link>` event.
//	    // With qr == "" (trusted or resumed reconnect) there is no code and no `code` event.
//	func verifyEntry(ctx context.Context, send func(string) error, code string,
//	    packets <-chan webrtc.DataChannelMessage, photos <-chan []byte) error
//	    // Entry mode check, run by connectPocket instead of verifyPhone when room.entry is set. It first sends
//	    // exactly one message to the phone, the positive signal {"type":"entry"} (byte for byte), and nothing else.
//	    // If that send fails it prints `verify failed left` and returns an error. Otherwise it prints `verify entry`,
//	    // never reads the menu's approvals channel, takes exactly ONE packet and compares it constant-time
//	    // (crypto/subtle) against code inside verifyWindow.
//	    //   {"type":"code","code":"<6 digits>"} equal to code          -> nil
//	    //   {"type":"code","code":"<any other string>"}                -> `verify failed wrong`
//	    //   anything else (other JSON, missing or non-string code, text, binary, a photo, ctx done) -> `verify failed left`
//	    //   nothing within verifyWindow                                -> `verify failed timeout`
//	    //   code == "" or not exactly six digits (nothing minted)       -> always an error, never a match
//	// connectPocket (signature unchanged): qr != "" picks verifyEntry(ctx, channel.SendText, room.code, ...) when
//	// room.entry, else the unchanged verifyPhone, and traces `verify mode=entry` or `verify mode=legacy` before it,
//	// then `verify ok after Nms` or `verify failed after Nms`. The trace and every other pipe event never carry
//	// the digits. An entry phone gets {"type":"entry"} exactly once and nothing else before approval (a failed
//	// check may then send "ended"). A legacy phone never gets {"type":"entry"}.

// ---- helpers ----

// emitTap reads the helper's stdout pipe events while the test is still running, so a fake phone can
// react to the `code` line the way the person would read it off the menu.
type emitTap struct {
	mu    sync.Mutex
	got   []string
	w     *os.File
	done  chan struct{}
	saved *os.File
	panel bool
}

func tapEmitted(t *testing.T) *emitTap {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	e := &emitTap{w: w, done: make(chan struct{}), saved: os.Stdout, panel: panel}
	os.Stdout, panel = w, true
	go func() {
		defer close(e.done)
		in := bufio.NewScanner(r)
		for in.Scan() {
			e.mu.Lock()
			e.got = append(e.got, in.Text())
			e.mu.Unlock()
		}
	}()
	t.Cleanup(func() {
		os.Stdout, panel = e.saved, e.panel
		_ = w.Close()
		<-e.done
		_ = r.Close()
	})
	return e
}

func (e *emitTap) lines() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	return append([]string(nil), e.got...)
}

func (e *emitTap) waitFor(prefix string, d time.Duration) (string, bool) {
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		for _, line := range e.lines() {
			if strings.HasPrefix(line, prefix) {
				return line, true
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	return "", false
}

func (e *emitTap) index(prefix string) int {
	for i, line := range e.lines() {
		if strings.HasPrefix(line, prefix) {
			return i
		}
	}
	return -1
}

func (e *emitTap) count(prefix string) int {
	n := 0
	for _, line := range e.lines() {
		if strings.HasPrefix(line, prefix) {
			n++
		}
	}
	return n
}

var codeLine = regexp.MustCompile(`^code ([0-9]{6})$`)

// shownCode waits for the `code NNNNNN` pipe event and returns the digits.
func (e *emitTap) shownCode(t *testing.T) string {
	t.Helper()
	line, ok := e.waitFor("code ", 15*time.Second)
	if !ok {
		t.Fatalf("the helper never printed a code event; got %q", e.lines())
	}
	m := codeLine.FindStringSubmatch(line)
	if m == nil {
		t.Fatalf("code event must be exactly `code NNNNNN`: %q", line)
	}
	return m[1]
}

// recordingSignal is a fake pairing service that also keeps every request body, so a test can prove
// the digits never travel to it.
type recordingSignal struct {
	mu     sync.Mutex
	slots  map[string]map[string]string
	bodies []string
}

func newRecordingSignal(t *testing.T) (*httptest.Server, *recordingSignal) {
	f := &recordingSignal{slots: map[string]map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var req map[string]string
		if json.Unmarshal(raw, &req) != nil {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		f.bodies = append(f.bodies, string(raw))
		reply := pocketReply{}
		switch req["action"] {
		case "send":
			if f.slots[req["id"]] == nil {
				f.slots[req["id"]] = map[string]string{}
			}
			f.slots[req["id"]][req["slot"]] = req["box"]
		case "read":
			reply.Box = f.slots[req["id"]][req["slot"]]
		}
		_ = json.NewEncoder(w).Encode(reply)
	}))
	t.Cleanup(srv.Close)
	return srv, f
}

func (f *recordingSignal) seen() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.bodies, "\n")
}

// entryPhone plays the iPhone app. It declares `entry` in the sealed answer when asked and sends
// "ready" as soon as both channels are open. It never sends the code by itself: the test does, after
// reading the digits from the helper's `code` event.
type entryPhone struct {
	messages chan string
	mu       sync.Mutex
	control  *webrtc.DataChannel
	ready    chan struct{} // closed once the channels are open and `ready` went out
	entry    chan struct{} // closed when {"type":"entry"} arrives
	log      []string      // every text message from the Mac, in order
	entered  bool
}

func startEntryPhone(t *testing.T, ctx context.Context, origin string, key []byte, entry bool) *entryPhone {
	phone := &entryPhone{messages: make(chan string, 64), ready: make(chan struct{}), entry: make(chan struct{})}
	room := roomForKey(origin, key)
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	opened := make(chan struct{}, 2)
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		dc.OnOpen(func() { opened <- struct{}{} })
		if dc.Label() == "pocketdive" {
			phone.mu.Lock()
			phone.control = dc
			phone.mu.Unlock()
			dc.OnMessage(func(m webrtc.DataChannelMessage) {
				if m.IsString {
					phone.mu.Lock()
					phone.log = append(phone.log, string(m.Data))
					if string(m.Data) == `{"type":"entry"}` && !phone.entered {
						phone.entered = true
						close(phone.entry)
					}
					phone.mu.Unlock()
					select {
					case phone.messages <- string(m.Data):
					default:
					}
				}
			})
		}
	})
	go func() {
		nonce := make([]byte, 32)
		_, _ = rand.Read(nonce)
		hello, _ := room.seal("hello", hex.EncodeToString(nonce))
		if _, err := room.api(ctx, "send", "hello", hello); err != nil {
			return
		}
		var offer struct {
			Nonce string                    `json:"nonce"`
			Offer webrtc.SessionDescription `json:"offer"`
		}
		if room.read(ctx, "offer", &offer) != nil || pc.SetRemoteDescription(offer.Offer) != nil {
			return
		}
		answer, err := pc.CreateAnswer(nil)
		if err != nil {
			return
		}
		gathered := webrtc.GatheringCompletePromise(pc)
		if pc.SetLocalDescription(answer) != nil {
			return
		}
		<-gathered
		sealed, _ := room.seal("answer", pocketAnswer{Nonce: hex.EncodeToString(nonce), Answer: *pc.LocalDescription(),
			Native: true, Repeats: true, Entry: entry})
		if _, err := room.api(ctx, "send", "answer", sealed); err != nil {
			return
		}
		for i := 0; i < 2; i++ {
			select {
			case <-opened:
			case <-ctx.Done():
				return
			}
		}
		phone.send("ready")
		close(phone.ready)
	}()
	return phone
}

// received returns every text message the Mac has sent so far, in order.
func (p *entryPhone) received() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]string(nil), p.log...)
}

// sendAfterEntry is what the new app does: the code goes out only once the Mac said {"type":"entry"}.
func (p *entryPhone) sendAfterEntry(t *testing.T, s string) {
	t.Helper()
	select {
	case <-p.entry:
	case <-time.After(20 * time.Second):
		t.Fatalf("the Mac never sent the entry signal; got %q", p.received())
	}
	p.send(s)
}

// sendWhenOpen sends as soon as the channel is open (a legacy phone has no entry signal to wait for).
func (p *entryPhone) sendWhenOpen(t *testing.T, s string) {
	t.Helper()
	select {
	case <-p.ready:
	case <-time.After(20 * time.Second):
		t.Fatal("the channel never opened")
	}
	p.send(s)
}

func (p *entryPhone) send(s string) {
	p.mu.Lock()
	dc := p.control
	p.mu.Unlock()
	if dc != nil {
		_ = dc.SendText(s)
	}
}

// waitFor returns the first control message for which match is true.
func (p *entryPhone) waitFor(t *testing.T, d time.Duration, match func(string) bool) (string, bool) {
	t.Helper()
	timeout := time.After(d)
	for {
		select {
		case msg := <-p.messages:
			if match(msg) {
				return msg, true
			}
		case <-timeout:
			return "", false
		}
	}
}

func messageType(msg string) string {
	var m struct{ Type string }
	_ = json.Unmarshal([]byte(msg), &m)
	return m.Type
}

func noSend(string) error { return nil }

const entrySignal = `{"type":"entry"}`

func codeMessage(code string) string {
	raw, _ := json.Marshal(map[string]string{"type": "code", "code": code})
	return string(raw)
}

// wrongCode returns six digits that differ from code.
func wrongCode(code string) string {
	if code[0] == '9' {
		return "8" + code[1:]
	}
	return "9" + code[1:]
}

type entryRun struct {
	t       *testing.T
	tap     *emitTap
	trace   *syncBuffer
	signal  *recordingSignal
	phone   *entryPhone
	result  chan error
	qr      string
	ctx     context.Context
	cancel  context.CancelFunc
	ready   chan struct{}
	approve chan string
}

// startEntryRun runs one fresh-QR connectPocket against a fake phone. onReady decides how far the
// session goes after approval.
func startEntryRun(t *testing.T, entry bool, seed byte, onReady func(context.Context) error) *entryRun {
	t.Helper()
	return startEntryRunWindow(t, entry, seed, 10*time.Second, onReady)
}

func startEntryRunWindow(t *testing.T, entry bool, seed byte, window time.Duration, onReady func(context.Context) error) *entryRun {
	t.Helper()
	setDurations(t, 20*time.Second, window, 3*time.Second)
	r := &entryRun{t: t, ready: make(chan struct{}, 1), result: make(chan error, 1), approve: make(chan string)}
	r.tap = tapEmitted(t)
	r.trace = captureTrace(t)
	key := keyFrom(seed)
	srv, signal := newRecordingSignal(t)
	r.signal = signal
	room := roomForKey(srv.URL, key)
	r.qr = srv.URL + "/#pocket=" + b64.EncodeToString(key)
	r.ctx, r.cancel = context.WithTimeout(context.Background(), 40*time.Second)
	t.Cleanup(r.cancel)
	r.phone = startEntryPhone(t, r.ctx, srv.URL, key, entry)
	go func() {
		r.result <- connectPocket(r.ctx, room, r.qr, "resume", r.approve, onReady, func() {}, false, true,
			[]uint32{1}, &pocketVoice{}, nil, nil)
	}()
	return r
}

func (r *entryRun) wait() error {
	r.t.Helper()
	select {
	case err := <-r.result:
		return err
	case <-time.After(30 * time.Second):
		r.t.Fatal("connectPocket never returned")
		return nil
	}
}

// onlyCodeLineHasDigits: no pipe event other than `code NNNNNN` may carry the digits.
func (r *entryRun) assertDigitsStayInTheCodeEvent(code string) {
	r.t.Helper()
	for _, line := range r.tap.lines() {
		if strings.HasPrefix(line, "code ") {
			continue
		}
		if strings.Contains(line, code) || strings.Contains(line, code[:3]+"-"+code[3:]) {
			r.t.Errorf("a pipe event carries the digits: %q", line)
		}
	}
	assertNoSecrets(r.t, "helper trace", r.trace.String(), map[string]string{
		"digits": code, "hyphenated digits": code[:3] + "-" + code[3:]})
	assertNoSecrets(r.t, "pairing service traffic", r.signal.seen(), map[string]string{"digits": code})
	assertNoSecrets(r.t, "pairing link", r.qr, map[string]string{"digits": code})
}

// ---- the code itself ----

func TestNewPairCodeShapeAndSpread(t *testing.T) {
	seen := map[string]bool{}
	leadingZero := false
	for i := 0; i < 3000; i++ {
		code := newPairCode()
		if !regexp.MustCompile(`^[0-9]{6}$`).MatchString(code) {
			t.Fatalf("code %q is not exactly six ASCII digits", code)
		}
		if code[0] == '0' {
			leadingZero = true
		}
		seen[code] = true
	}
	if !leadingZero {
		t.Fatal("no code in 3000 started with 0: leading zeros must be kept (zero padded)")
	}
	if len(seen) < 2800 {
		t.Fatalf("only %d distinct codes in 3000 draws: not random", len(seen))
	}
}

func TestPairCodesAreNotFromMathRand(t *testing.T) {
	files, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		name := f.Name()
		if !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
			continue
		}
		raw, _ := os.ReadFile(name)
		if bytes.Contains(raw, []byte(`"math/rand"`)) || bytes.Contains(raw, []byte(`"math/rand/v2"`)) {
			t.Errorf("%s imports math/rand: codes and keys must come from crypto/rand", name)
		}
	}
}

func TestEntryCheckComparesInConstantTime(t *testing.T) {
	raw, err := os.ReadFile("pocket.go")
	if err != nil {
		t.Fatal(err)
	}
	src := string(raw)
	start := strings.Index(src, "func verifyEntry(")
	if start < 0 {
		t.Fatal("verifyEntry is missing")
	}
	body := src[start:]
	if next := strings.Index(body[1:], "\nfunc "); next >= 0 {
		body = body[:next+1]
	}
	if !strings.Contains(body, "subtle.ConstantTimeCompare") {
		t.Fatal("verifyEntry must compare the entered code with subtle.ConstantTimeCompare")
	}
}

func TestSealedAnswerCarriesEntry(t *testing.T) {
	var with, without pocketAnswer
	if err := json.Unmarshal([]byte(`{"Nonce":"n","Answer":{"type":"answer","sdp":"v=0"},"native":true,"repeats":true,"entry":true}`), &with); err != nil {
		t.Fatal(err)
	}
	if !with.Entry || !with.Native || !with.Repeats {
		t.Fatalf("entry/native/repeats not parsed: %+v", with)
	}
	if err := json.Unmarshal([]byte(`{"Nonce":"n","Answer":{"type":"answer","sdp":"v=0"},"native":true,"repeats":true}`), &without); err != nil {
		t.Fatal(err)
	}
	if without.Entry {
		t.Fatal("a build 8 to 10 answer has no entry and must parse as legacy")
	}
	out, _ := json.Marshal(pocketAnswer{Nonce: "n", Entry: true})
	if !strings.Contains(string(out), `"entry":true`) {
		t.Fatalf("entry must serialize as the lowercase key entry: %s", out)
	}
}

// ---- the entry check, one packet at a time ----

func TestVerifyEntryOutcomes(t *testing.T) {
	type tc struct {
		name   string
		reason string // "" means approved
		send   func(code string) (webrtc.DataChannelMessage, bool)
	}
	text := func(s string) (webrtc.DataChannelMessage, bool) {
		return webrtc.DataChannelMessage{IsString: true, Data: []byte(s)}, true
	}
	cases := []tc{
		{"correct code", "", func(c string) (webrtc.DataChannelMessage, bool) { return text(codeMessage(c)) }},
		{"correct code, leading zeros", "", func(string) (webrtc.DataChannelMessage, bool) { return webrtc.DataChannelMessage{}, false }},
		{"wrong code", "wrong", func(c string) (webrtc.DataChannelMessage, bool) { return text(codeMessage(wrongCode(c))) }},
		{"too short", "wrong", func(c string) (webrtc.DataChannelMessage, bool) { return text(codeMessage(c[:5])) }},
		{"too long", "wrong", func(c string) (webrtc.DataChannelMessage, bool) { return text(codeMessage(c + "0")) }},
		{"hyphenated", "wrong", func(c string) (webrtc.DataChannelMessage, bool) { return text(codeMessage(c[:3] + "-" + c[3:])) }},
		{"letters", "wrong", func(string) (webrtc.DataChannelMessage, bool) { return text(codeMessage("abcdef")) }},
		{"empty string", "wrong", func(string) (webrtc.DataChannelMessage, bool) { return text(codeMessage("")) }},
		{"no code field", "left", func(string) (webrtc.DataChannelMessage, bool) { return text(`{"type":"code"}`) }},
		{"code is a number", "left", func(c string) (webrtc.DataChannelMessage, bool) { return text(`{"type":"code","code":` + c + `}`) }},
		{"not json", "left", func(string) (webrtc.DataChannelMessage, bool) { return text("hello") }},
		{"verify echo", "left", func(c string) (webrtc.DataChannelMessage, bool) {
			return text(`{"type":"verify","code":"` + c + `"}`)
		}},
		{"remote allow", "left", func(c string) (webrtc.DataChannelMessage, bool) { return text("allow " + c) }},
		{"bye", "left", func(string) (webrtc.DataChannelMessage, bool) { return text("bye") }},
		{"second ready", "left", func(string) (webrtc.DataChannelMessage, bool) { return text("ready") }},
		{"binary audio", "left", func(string) (webrtc.DataChannelMessage, bool) {
			return webrtc.DataChannelMessage{Data: []byte{1, 2, 3}}, true
		}},
		{"photo", "left", func(string) (webrtc.DataChannelMessage, bool) { return webrtc.DataChannelMessage{}, false }},
		{"phone leaves", "left", func(string) (webrtc.DataChannelMessage, bool) { return webrtc.DataChannelMessage{}, false }},
		{"silence", "timeout", func(string) (webrtc.DataChannelMessage, bool) { return webrtc.DataChannelMessage{}, false }},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var lines []string
			var result error
			var elapsed time.Duration
			var sent []string
			send := func(m string) error { sent = append(sent, m); return nil }
			minted := "004217"
			if c.name != "correct code, leading zeros" {
				minted = "730915"
			}
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				packets := make(chan webrtc.DataChannelMessage, 4)
				photos := make(chan []byte, 1)
				switch c.name {
				case "correct code, leading zeros":
					packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(minted))}
				case "photo":
					photos <- []byte{1, 2}
				case "phone leaves":
					cancel()
				case "silence":
				default:
					msg, _ := c.send(minted)
					packets <- msg
				}
				start := time.Now()
				lines = captureEmitted(t, func() { result = verifyEntry(ctx, send, minted, packets, photos) })
				elapsed = time.Since(start)
			})
			if len(sent) != 1 || sent[0] != `{"type":"entry"}` {
				t.Fatalf("the phone must get exactly {\"type\":\"entry\"} and nothing else, got %q", sent)
			}
			if (result == nil) != (c.reason == "") {
				t.Fatalf("outcome %v, want approved=%v", result, c.reason == "")
			}
			if len(lines) == 0 || lines[0] != "verify entry" {
				t.Fatalf("the first event must be `verify entry`, got %q", lines)
			}
			if c.reason != "" {
				if want := "verify failed " + c.reason; lines[len(lines)-1] != want {
					t.Fatalf("last event %q, want %q", lines[len(lines)-1], want)
				}
			}
			for _, line := range lines {
				if strings.Contains(line, minted) || strings.ContainsAny(strings.TrimPrefix(line, "verify "), "0123456789") {
					t.Fatalf("a verify event carries digits: %q", line)
				}
			}
			if (elapsed >= 90*time.Second) != (c.reason == "timeout") {
				t.Fatalf("unexpected lifetime %v for %s", elapsed, c.name)
			}
		})
	}
}

// If the entry signal cannot be sent the check fails as `left` and waits for nothing.
func TestVerifyEntryFailsWhenTheSignalCannotBeSent(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var result error
		tries := 0
		packets := make(chan webrtc.DataChannelMessage, 1)
		packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage("730915"))}
		start := time.Now()
		lines := captureEmitted(t, func() {
			result = verifyEntry(context.Background(), func(string) error { tries++; return errors.New("closed") }, "730915", packets, make(chan []byte))
		})
		if result == nil || tries != 1 || len(lines) == 0 || lines[len(lines)-1] != "verify failed left" {
			t.Fatalf("send failure: %v tries=%d lines=%q", result, tries, lines)
		}
		if time.Since(start) >= verifyWindow {
			t.Fatal("a failed send must not wait out the verify window")
		}
	})
}

// Never a match when no code was minted: an empty or malformed minted code fails closed.
func TestVerifyEntryFailsClosedWithoutAMintedCode(t *testing.T) {
	for _, minted := range []string{"", "12345", "1234567", "abcdef", "12 456"} {
		t.Run("minted="+minted, func(t *testing.T) {
			var result error
			var lines []string
			synctest.Test(t, func(t *testing.T) {
				packets := make(chan webrtc.DataChannelMessage, 1)
				packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(minted))}
				lines = captureEmitted(t, func() {
					result = verifyEntry(context.Background(), noSend, minted, packets, make(chan []byte))
				})
			})
			if result == nil {
				t.Fatal("an empty or malformed minted code must never be matched, not even by itself")
			}
			if len(lines) == 0 || !strings.HasPrefix(lines[len(lines)-1], "verify failed ") {
				t.Fatalf("a failure must be reported: %q", lines)
			}
		})
	}
}

// One attempt per QR. The check takes exactly one packet: a wrong first code is final even if the
// right one follows, and a right first code leaves a second code unread for the session to reject.
func TestVerifyEntryTakesExactlyOnePacket(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		code := "730915"
		packets := make(chan webrtc.DataChannelMessage, 4)
		packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(wrongCode(code)))}
		packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(code))}
		var result error
		lines := captureEmitted(t, func() { result = verifyEntry(context.Background(), noSend, code, packets, make(chan []byte)) })
		if result == nil || lines[len(lines)-1] != "verify failed wrong" {
			t.Fatalf("a second try after a wrong code must not exist: %v %q", result, lines)
		}
		if len(packets) != 1 {
			t.Fatalf("the check read %d packets, want exactly 1", 2-len(packets))
		}
	})
	synctest.Test(t, func(t *testing.T) {
		code := "730915"
		packets := make(chan webrtc.DataChannelMessage, 4)
		packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(code))}
		packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte(codeMessage(code))}
		var result error
		_ = captureEmitted(t, func() { result = verifyEntry(context.Background(), noSend, code, packets, make(chan []byte)) })
		if result != nil {
			t.Fatalf("the right code was refused: %v", result)
		}
		if len(packets) != 1 {
			t.Fatalf("the second code must stay unread for the session to refuse, %d left", len(packets))
		}
	})
}

// ---- end to end through connectPocket ----

func TestEntryPairingEndToEnd(t *testing.T) {
	r := startEntryRun(t, true, 31, func(context.Context) error { return errTestDone })
	code := r.tap.shownCode(t)
	if !regexp.MustCompile(`^[0-9]{6}$`).MatchString(code) {
		t.Fatalf("shown code %q", code)
	}
	// The code is printed before the link, so the menu has it the moment the QR appears.
	if ci, pi := r.tap.index("code "), r.tap.index("pocket "); ci < 0 || pi < 0 || ci > pi {
		t.Fatalf("`code` must come before `pocket` (code at %d, pocket at %d): %q", ci, pi, r.tap.lines())
	}
	// The phone waits for the helper's entry signal before it sends the code.
	r.phone.sendAfterEntry(t, codeMessage(code))
	err := r.wait()
	if !errors.Is(err, errTestDone) {
		t.Fatalf("the right code must approve the phone, got %v", err)
	}
	// Before approval the phone is sent the entry signal once and nothing else: no verify challenge.
	if got := r.phone.received(); len(got) != 1 || got[0] != entrySignal {
		t.Fatalf("an entry phone must get exactly one {\"type\":\"entry\"} before approval, got %q", got)
	}
	trace := r.trace.String()
	if !strings.Contains(trace, "trace verify mode=entry\n") || strings.Contains(trace, "verify mode=legacy") {
		t.Fatalf("trace must say verify mode=entry:\n%s", trace)
	}
	if !regexp.MustCompile(`trace verify ok after [0-9]+ms\n`).MatchString(trace) {
		t.Fatalf("trace must say verify ok after Nms:\n%s", trace)
	}
	if n := r.tap.count("code "); n != 1 {
		t.Fatalf("exactly one code per QR, got %d", n)
	}
	if r.tap.count("verify entry") != 1 || r.tap.count("verify phone") != 0 {
		t.Fatalf("entry mode prints `verify entry`, never `verify phone`: %q", r.tap.lines())
	}
	r.assertDigitsStayInTheCodeEvent(code)
	assertTraceSafe(t, trace)
}

func TestEntryWrongCodeIsFinal(t *testing.T) {
	r := startEntryRun(t, true, 32, func(context.Context) error { t.Error("approved with a wrong code"); return nil })
	code := r.tap.shownCode(t)
	r.phone.sendAfterEntry(t, codeMessage(wrongCode(code)))
	if err := r.wait(); !errors.Is(err, pairingFailed) {
		t.Fatalf("a wrong code must fail pairing, got %v", err)
	}
	if _, ok := r.tap.waitFor("verify failed wrong", 2*time.Second); !ok {
		t.Fatalf("the menu must be told `verify failed wrong`: %q", r.tap.lines())
	}
	entries := 0
	for _, m := range r.phone.received() {
		switch m {
		case entrySignal:
			entries++
		case "ended":
		default:
			t.Fatalf("unexpected message to an entry phone: %q", m)
		}
	}
	if entries != 1 {
		t.Fatalf("entry signal sent %d times, want exactly 1", entries)
	}
	trace := r.trace.String()
	if !strings.Contains(trace, "trace verify mode=entry\n") || !regexp.MustCompile(`trace verify failed after [0-9]+ms\n`).MatchString(trace) {
		t.Fatalf("trace:\n%s", trace)
	}
	if r.tap.count("session ") != 0 {
		t.Fatal("no session may start after a wrong code")
	}
	r.assertDigitsStayInTheCodeEvent(code)
	assertTraceSafe(t, trace)
}

func TestEntryModeIgnoresMenuApprovals(t *testing.T) {
	r := startEntryRunWindow(t, true, 33, 2*time.Second, func(context.Context) error { t.Error("approved through the menu"); return nil })
	code := r.tap.shownCode(t)
	// `allow <digits>` from the menu is the legacy path. In entry mode nobody reads it.
	select {
	case r.approve <- code:
		t.Fatal("entry mode must not read the menu's approvals")
	case <-time.After(300 * time.Millisecond):
	}
	if err := r.wait(); !errors.Is(err, pairingFailed) {
		t.Fatalf("got %v", err)
	}
	if _, ok := r.tap.waitFor("verify failed timeout", time.Second); !ok {
		t.Fatalf("with no code from the phone the check times out: %q", r.tap.lines())
	}
}

func TestEntryPhoneLeavingFailsWithLeft(t *testing.T) {
	r := startEntryRun(t, true, 34, func(context.Context) error { t.Error("approved"); return nil })
	_ = r.tap.shownCode(t)
	r.phone.sendAfterEntry(t, "bye")
	if err := r.wait(); !errors.Is(err, pairingFailed) {
		t.Fatalf("got %v", err)
	}
	if _, ok := r.tap.waitFor("verify failed left", time.Second); !ok {
		t.Fatalf("%q", r.tap.lines())
	}
}

// After approval a second code (or any unexpected packet) still ends the session. Only one code is ever accepted.
func TestEntrySecondCodeEndsTheSession(t *testing.T) {
	r := startEntryRun(t, true, 35, func(context.Context) error { return nil })
	code := r.tap.shownCode(t)
	r.phone.sendAfterEntry(t, codeMessage(code))
	r.phone.send(codeMessage(code))
	err := r.wait()
	if !errors.Is(err, pairingFailed) {
		t.Fatalf("a second code message must end the session, got %v", err)
	}
}

func TestLegacyPhoneKeepsTheDigitsFlow(t *testing.T) {
	r := startEntryRun(t, false, 36, func(context.Context) error { return errTestDone })
	shown := r.tap.shownCode(t) // the menu cannot know the phone is old yet, so a code is shown either way
	challenge, ok := r.phone.waitFor(t, 15*time.Second, func(m string) bool { return messageType(m) == "verify" })
	if !ok {
		t.Fatal("an old phone (no entry flag) must still be sent the verify challenge")
	}
	var v struct{ Type, Code string }
	_ = json.Unmarshal([]byte(challenge), &v)
	if len(v.Code) != 6 {
		t.Fatalf("challenge %q", challenge)
	}
	if _, ok := r.tap.waitFor("verify phone", 2*time.Second); !ok {
		t.Fatalf("legacy mode still prints `verify phone`: %q", r.tap.lines())
	}
	select {
	case r.approve <- v.Code:
	case <-time.After(5 * time.Second):
		t.Fatal("legacy approval from the menu was not read")
	}
	if err := r.wait(); !errors.Is(err, errTestDone) {
		t.Fatalf("legacy approval failed: %v", err)
	}
	for _, m := range r.phone.received() {
		if messageType(m) == "entry" {
			t.Fatalf("a legacy phone must never be sent the entry signal: %q", r.phone.received())
		}
	}
	trace := r.trace.String()
	if !strings.Contains(trace, "trace verify mode=legacy\n") || strings.Contains(trace, "verify mode=entry") {
		t.Fatalf("trace must say verify mode=legacy:\n%s", trace)
	}
	if r.tap.count("verify entry") != 0 {
		t.Fatal("legacy mode never prints `verify entry`")
	}
	r.assertDigitsStayInTheCodeEvent(v.Code)
	r.assertDigitsStayInTheCodeEvent(shown)
	assertTraceSafe(t, trace)
}

// A phone that did not declare entry cannot use the code message: any packet during legacy verify is `left`.
func TestLegacyPhoneCannotEnterTheCodeOnTheMac(t *testing.T) {
	r := startEntryRun(t, false, 37, func(context.Context) error { t.Error("approved"); return nil })
	code := r.tap.shownCode(t)
	if _, ok := r.phone.waitFor(t, 15*time.Second, func(m string) bool { return messageType(m) == "verify" }); !ok {
		t.Fatal("no verify challenge")
	}
	r.phone.sendWhenOpen(t, codeMessage(code))
	if err := r.wait(); !errors.Is(err, pairingFailed) {
		t.Fatalf("got %v", err)
	}
	if _, ok := r.tap.waitFor("verify failed left", time.Second); !ok {
		t.Fatalf("%q", r.tap.lines())
	}
}

// A trusted or resumed reconnect (qr == "") has no code and no verify, whatever the phone declares.
func TestTrustedReconnectHasNoCodeOrVerify(t *testing.T) {
	setDurations(t, 20*time.Second, 10*time.Second, 3*time.Second)
	tap := tapEmitted(t)
	sink := captureTrace(t)
	key := keyFrom(38)
	srv, _ := newRecordingSignal(t)
	room := roomForKey(srv.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	_ = startEntryPhone(t, ctx, srv.URL, key, false)
	err := connectPocket(ctx, room, "", "resume", make(chan string), func(context.Context) error { return errTestDone },
		func() {}, false, true, []uint32{1}, &pocketVoice{}, nil, nil)
	if !errors.Is(err, errTestDone) {
		t.Fatalf("a reconnect must go straight to ready: %v", err)
	}
	if tap.count("code ") != 0 || tap.count("verify") != 0 {
		t.Fatalf("no code or verify on a reconnect: %q", tap.lines())
	}
	if strings.Contains(sink.String(), "verify mode") {
		t.Fatalf("no verify mode on a reconnect:\n%s", sink.String())
	}
}

// A new QR is a new code: two fresh negotiations print two code events.
func TestEveryQRMintsItsOwnCode(t *testing.T) {
	codes := map[string]bool{}
	for i := 0; i < 3; i++ {
		func() {
			r := startEntryRun(t, true, byte(40+i), func(context.Context) error { return errTestDone })
			code := r.tap.shownCode(t)
			codes[code] = true
			r.phone.sendAfterEntry(t, codeMessage(code))
			if err := r.wait(); !errors.Is(err, errTestDone) {
				t.Fatalf("run %d: %v", i, err)
			}
		}()
	}
	if len(codes) < 2 {
		t.Fatalf("three QRs showed the same code: %v", codes)
	}
}
