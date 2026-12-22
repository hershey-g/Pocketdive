// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/pion/webrtc/v4"
)

// Acceptance tests for the "trusted iPhone follow-ups" spec (mac-host track,
// items 2, 6, 7, 9 and 12). They share the fake pairing service in
// pocket_trust_test.go.
//
// APIs these tests require in package main (Host/):
//
//	forgetTrusted(ctx context.Context, origin, trust string) error
//	    // seals "forgot" into slot "close" of the T mailbox with the existing resume API.
//	    // Invalid T: error and no write. Honors ctx. Never prints T.
//	runForget(ctx context.Context, in io.Reader, origin string) error
//	    // the one-shot `-forget` mode: reads a "trust <T>" line, then forgetTrusted.
//	var traceOut io.Writer = os.Stderr
//	    // every trace line the helper writes starts with "trace " and carries no secret.
//	var pairingBudget = 2 * time.Minute     // wait for a scan + WebRTC handshake (qr != "")
//	var verifyWindow = 90 * time.Second     // the six-digit check, starts at `verify phone`
//	var trustResendEvery = 3 * time.Second  // welcome trust resend interval (at most 3 resends)
//
// Behavior changes: a close of "forgot" in the T mailbox ends a trusted helper like "end"
// (request/wait return an error, trustedLoop exits, watchTrustMailbox calls onRevoke);
// verifyPhone emits "verify failed wrong|timeout|left" (no digits) before it returns an error.

// ---- item 6: back-off cap ----

func TestBackoffCapsBelowPhoneWindow(t *testing.T) {
	const cap = 30 * time.Second
	r := &pocketRecovery{began: time.Now()}
	var last time.Duration
	want := []time.Duration{1600 * time.Millisecond, 3200 * time.Millisecond, 6400 * time.Millisecond,
		12800 * time.Millisecond, 25600 * time.Millisecond, cap}
	for i, w := range want {
		if last = r.nextPause(true); last != w {
			t.Fatalf("error %d: %v want %v", i, last, w)
		}
	}
	for i := 0; i < 10; i++ {
		if last = r.nextPause(true); last != cap {
			t.Fatalf("pause must stay at the %v cap, got %v", cap, last)
		}
	}
	// Still persists and doubles from the long schedule too: 12 s polls double to 24 s, then cap.
	long := &pocketRecovery{began: time.Now().Add(-3 * time.Minute)}
	if p := long.nextPause(true); p != 24*time.Second {
		t.Fatalf("long schedule error pause %v", p)
	}
	if p := long.nextPause(true); p != cap {
		t.Fatalf("long schedule not capped at %v: %v", cap, p)
	}
	// A good poll still recovers to the normal schedule.
	if p := r.nextPause(false); p != 800*time.Millisecond {
		t.Fatalf("did not recover after a good poll: %v", p)
	}
}

// ---- item 2: Forget reaches the phone ----

func closedValue(m *trustMailbox, id string) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.replies[id].Closed
}

func TestForgetSealsForgotIntoTrustMailbox(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	sink := captureTrace(t)
	var forgetErr error
	printed := captureEmitted(t, func() { forgetErr = forgetTrusted(ctx, srv.URL, trust) })
	if forgetErr != nil {
		t.Fatalf("forget failed: %v", forgetErr)
	}
	assertNoSecrets(t, "forgetTrusted output", sink.String()+"\n"+strings.Join(printed, "\n"),
		map[string]string{"T": trust, "T mailbox id": mailbox.id})
	if n := mailbox.closeWrites(mailbox.id); n != 1 {
		t.Fatalf("expected exactly one close write to the T mailbox, got %d", n)
	}
	var value string
	phone := roomForKey(srv.URL, key)
	if err := phone.open("close", closedValue(mailbox, mailbox.id), &value); err != nil || value != "forgot" {
		t.Fatalf("the sealed close must open with T in slot close and say forgot: %q %v", value, err)
	}
	// What the phone reads is what the helper treats as a Forget.
	rec := trustedRecovery(srv.URL, trust)
	if next, err := rec.wait(ctx); next != nil || err == nil || errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("a trusted helper must stop on forgot: %v", err)
	}
}

func TestForgetRejectsBadKeyAndSurvivesOffline(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	good := b64.EncodeToString(key)
	for _, bad := range []string{"", "short", good[:42], good + "A", good[:42] + "=", good[:42] + "+"} {
		if err := forgetTrusted(ctx, srv.URL, bad); err == nil {
			t.Errorf("accepted bad key %q", bad)
		}
	}
	if mailbox.closeWrites(mailbox.id) != 0 {
		t.Fatal("wrote a close notice for a bad key")
	}
	// Offline: an error comes back, in time. The Mac deletes T anyway.
	offline := httptest.NewServer(http.NotFoundHandler())
	url := offline.URL
	offline.Close()
	short, stop := context.WithTimeout(context.Background(), 3*time.Second)
	defer stop()
	start := time.Now()
	if err := forgetTrusted(short, url, good); err == nil {
		t.Fatal("an unreachable service must be reported as an error")
	}
	if time.Since(start) > 4*time.Second {
		t.Fatal("forget ignored its deadline")
	}
}

func TestRunForgetReadsTrustFromStdinOnly(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	sink := captureTrace(t)
	var forgetErr error
	printed := captureEmitted(t, func() { forgetErr = runForget(ctx, strings.NewReader("trust "+trust+"\n"), srv.URL) })
	if forgetErr != nil {
		t.Fatalf("runForget: %v", forgetErr)
	}
	assertNoSecrets(t, "runForget output", sink.String()+"\n"+strings.Join(printed, "\n"),
		map[string]string{"T": trust, "T mailbox id": mailbox.id})
	if mailbox.closeWrites(mailbox.id) != 1 {
		t.Fatal("runForget did not seal the close notice")
	}
	// No key, a malformed key or the wrong verb: error, nothing written.
	for _, in := range []string{"", "\n", "trust short\n", "allow " + trust + "\n", trust + "\n"} {
		before := mailbox.closeWrites(mailbox.id)
		short, stop := context.WithTimeout(context.Background(), 500*time.Millisecond)
		if err := runForget(short, strings.NewReader(in), srv.URL); err == nil {
			t.Errorf("accepted %q", in)
		}
		stop()
		if mailbox.closeWrites(mailbox.id) != before {
			t.Errorf("%q wrote a close notice", in)
		}
	}
}

func sealClose(room *pocketRoom, value string) string {
	box, err := room.seal("close", value)
	if err != nil {
		panic(err)
	}
	return box
}

func TestForgotEndsTrustedHelperLikeEnd(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	phoneT := roomForKey(srv.URL, key)
	forgot := sealClose(phoneT, "forgot")

	// request: a forgot in the T mailbox is an error, never an attempt.
	rec := trustedRecovery(srv.URL, trust)
	fresh := sealWake(phoneT, keyFrom(90))
	if next, err := rec.request(rec.trust, pocketReply{Closed: forgot, Box: fresh}); next != nil || err == nil {
		t.Fatalf("forgot must end the helper, got attempt=%v err=%v", next, err)
	} else if errors.Is(err, errTrustRevoked) {
		t.Fatal("forgot is the Mac's own Forget: it must not look like the phone revoking (trust revoked)")
	}
	// A different close value or a stale close from another room is not a forget.
	if next, err := rec.request(rec.trust, pocketReply{Closed: sealClose(phoneT, "later")}); next != nil || err != nil {
		t.Fatalf("unknown close value must be ignored: %v", err)
	}
	other := roomForKey(srv.URL, keyFrom(5))
	if next, err := rec.request(rec.trust, pocketReply{Closed: sealClose(other, "forgot")}); next != nil || err != nil {
		t.Fatalf("forgot sealed with another key must be ignored: %v", err)
	}

	// The loop exits quickly, cleanly, without a connection attempt and without relaunch noise.
	mailbox.set(pocketReply{Closed: forgot})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	start := time.Now()
	attempts := 0
	var log lineLog
	err := trustedLoop(ctx, trustedRecovery(srv.URL, trust), func(context.Context, *pocketRecovery, *pocketRoom) error {
		attempts++
		return nil
	}, log.add)
	if err != nil || attempts != 0 || ctx.Err() != nil || time.Since(start) > 2*time.Second {
		t.Fatalf("trusted loop did not exit on forgot: err=%v attempts=%d elapsed=%v", err, attempts, time.Since(start))
	}
	// The Mac already handled its own Forget: the helper exits without telling it `trust revoked`.
	for _, line := range log.all() {
		if strings.HasPrefix(line, "trust") {
			t.Fatalf("forgot made the helper emit %q", line)
		}
	}
}

// A Forget that arrives while a session is connected ends it the same way: no `trust revoked`, no relaunch.
func TestForgotDuringConnectedSessionExitsWithoutRevokedLine(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	phoneT := roomForKey(srv.URL, key)
	mailbox.set(pocketReply{Box: sealWake(phoneT, keyFrom(70))})
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	rec := trustedRecovery(srv.URL, trust)
	attempts := 0
	var log lineLog
	start := time.Now()
	err := trustedLoop(ctx, rec, func(ctx context.Context, r *pocketRecovery, room *pocketRoom) error {
		attempts++
		// The session is up; the Mac's Forget lands in the T mailbox.
		mailbox.set(pocketReply{Closed: sealClose(phoneT, "forgot")})
		return withTrustWatch(ctx, func() *pocketRoom { return r.trust }, 20*time.Millisecond, func(sctx context.Context) error {
			<-sctx.Done()
			return transportLost
		})
	}, log.add)
	if err != nil || attempts != 1 || ctx.Err() != nil || time.Since(start) > 4*time.Second {
		t.Fatalf("helper did not exit on forgot during a session: err=%v attempts=%d elapsed=%v", err, attempts, time.Since(start))
	}
	for _, line := range log.all() {
		if strings.HasPrefix(line, "trust") {
			t.Fatalf("forgot during a session made the helper emit %q", line)
		}
	}
}

func TestForgotDuringSessionEndsIt(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phoneT := roomForKey(srv.URL, key)
	mailbox.set(pocketReply{Closed: sealClose(phoneT, "forgot")})
	room := roomForKey(srv.URL, key)
	var revoked atomic.Bool
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	done := make(chan struct{})
	go func() {
		watchTrustMailbox(ctx, func() *pocketRoom { return room }, 20*time.Millisecond, func() { revoked.Store(true) })
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("the session watcher ignored forgot")
	}
	if !revoked.Load() {
		t.Fatal("forgot during a session did not end it")
	}
}

// ---- item 9: the helper traces nothing secret ----

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}
func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// captureTrace routes the helper's trace lines into a buffer for the rest of the test.
func captureTrace(t *testing.T) *syncBuffer {
	sink := &syncBuffer{}
	traceMu.Lock()
	saved := traceOut
	traceOut = sink
	traceMu.Unlock()
	t.Cleanup(func() {
		traceMu.Lock()
		traceOut = saved
		traceMu.Unlock()
	})
	return sink
}

// assertNoSecrets fails if any line of output contains one of the secrets. Empty secrets are skipped.
func assertNoSecrets(t *testing.T, what, output string, secrets map[string]string) {
	t.Helper()
	for _, line := range strings.Split(output, "\n") {
		for name, secret := range secrets {
			if secret != "" && strings.Contains(line, secret) {
				t.Errorf("%s leaks %s: %q", what, name, line)
			}
		}
	}
}

func TestHelperTraceCarriesNoSecret(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	wake1, wake2 := sealWake(phone, keyFrom(60)), sealWake(phone, keyFrom(61))
	sink := captureTrace(t)

	mailbox.set(pocketReply{Box: wake1})
	trusts := make(chan string, 1)
	trusts <- trust
	attempts := 0
	var log lineLog
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	err := runTrusted(ctx, srv.URL, trusts, make(chan string), 5*time.Second, log.add,
		func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error {
			attempts++
			if attempts == 1 {
				mailbox.set(pocketReply{Box: wake2})
				return errRejoin
			}
			return nil
		})
	if err != nil {
		t.Fatalf("runTrusted: %v", err)
	}
	out := strings.TrimSpace(sink.String())
	var lines []string
	if out != "" {
		lines = strings.Split(out, "\n")
	}
	if len(lines) == 0 {
		t.Fatal("no trace lines were captured: the no-secret check would pass on nothing")
	}
	if !strings.Contains(out, "trace wake accepted trusted=true") {
		t.Fatalf("expected the wake-accepted trace line, got %q", out)
	}
	secrets := map[string]string{
		"T": trust, "wake room key 1": b64.EncodeToString(keyFrom(60)), "wake room key 2": b64.EncodeToString(keyFrom(61)),
		"sealed wake 1": wake1, "sealed wake 2": wake2,
		"digest 1": wakeDigest(wake1), "digest 2": wakeDigest(wake2),
		"T mailbox id": mailbox.id, "room id": roomForKey(srv.URL, keyFrom(60)).id,
	}
	for _, line := range lines {
		if !strings.HasPrefix(line, "trace ") {
			t.Errorf("trace line without the trace prefix: %q", line)
		}
		for name, secret := range secrets {
			if strings.Contains(line, secret) {
				t.Errorf("trace line leaks %s: %q", name, line)
			}
		}
	}
}

// ---- items 7 and 12: end to end with a fake phone ----

// A fake pairing service: create/send/read/end/turn/resume, one box per slot.
type fakeSignal struct {
	mu    sync.Mutex
	slots map[string]map[string]string
}

func newFakeSignal(t *testing.T) (*httptest.Server, *fakeSignal) {
	f := &fakeSignal{slots: map[string]map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req map[string]string
		if json.NewDecoder(r.Body).Decode(&req) != nil {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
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

// The `device` the fake phone sends in its sealed answer. Tests set it and restore it.
var fakePhoneDevice string

type fakePhone struct {
	messages chan string // every text message from the Mac on the control channel
	send     func(string)
}

// startFakePhone plays the native iPhone app: scans (writes hello), answers the offer, opens the
// data channels, and sends "ready" no earlier than readyAt.
func startFakePhone(t *testing.T, ctx context.Context, origin string, key []byte, readyAt time.Time, repeats ...bool) *fakePhone {
	phone := &fakePhone{messages: make(chan string, 64)}
	device := fakePhoneDevice
	room := roomForKey(origin, key)
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	opened := make(chan struct{}, 2)
	var control *webrtc.DataChannel
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		dc.OnOpen(func() { opened <- struct{}{} })
		if dc.Label() == "pocketdive" {
			control = dc
			dc.OnMessage(func(m webrtc.DataChannelMessage) {
				if m.IsString {
					select {
					case phone.messages <- string(m.Data):
					default:
					}
				}
			})
		}
	})
	phone.send = func(s string) {
		if control != nil {
			_ = control.SendText(s)
		}
	}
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
		sealed, _ := room.seal("answer", pocketAnswer{Nonce: hex.EncodeToString(nonce), Answer: *pc.LocalDescription(), Native: true, Repeats: len(repeats) > 0 && repeats[0], Device: device})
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
		if wait := time.Until(readyAt); wait > 0 {
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				return
			}
		}
		phone.send("ready")
	}()
	return phone
}

// verifyCode waits for the Mac's verify challenge and returns the six digits.
func (p *fakePhone) verifyCode(t *testing.T, ctx context.Context) string {
	for {
		select {
		case msg := <-p.messages:
			var m struct{ Type, Code string }
			if json.Unmarshal([]byte(msg), &m) == nil && m.Type == "verify" && len(m.Code) == 6 {
				return m.Code
			}
		case <-ctx.Done():
			t.Fatal("the phone never received a verify challenge")
		}
	}
}

func setDurations(t *testing.T, budget, window, resend time.Duration) {
	oldBudget, oldWindow, oldResend := pairingBudget, verifyWindow, trustResendEvery
	pairingBudget, verifyWindow, trustResendEvery = budget, window, resend
	t.Cleanup(func() { pairingBudget, verifyWindow, trustResendEvery = oldBudget, oldWindow, oldResend })
}

func TestDefaultDurations(t *testing.T) {
	if pairingBudget != 2*time.Minute {
		t.Fatalf("pairing budget %v", pairingBudget)
	}
	if verifyWindow != 90*time.Second {
		t.Fatalf("verify window %v", verifyWindow)
	}
	if trustResendEvery != 3*time.Second {
		t.Fatalf("trust resend interval %v", trustResendEvery)
	}
}

var errTestDone = errors.New("test done")

// Root cause of "expired on the Mac after the phone showed the code": the digits used to share the
// 2 minute pairing budget that starts when the QR is minted. A phone that scans at 1:55 now still
// gets the whole verify window, and typing after the budget has run out works.
func TestVerifyWindowStartsWhenThePhoneJoins(t *testing.T) {
	setDurations(t, 5*time.Second, 5*time.Second, 3*time.Second)
	sink := captureTrace(t)
	key := keyFrom(7)
	srv, _ := newFakeSignal(t)
	room := roomForKey(srv.URL, key)
	qr := srv.URL + "/#pocket=" + b64.EncodeToString(key)
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	start := time.Now()
	phone := startFakePhone(t, ctx, srv.URL, key, start.Add(4*time.Second)) // "1:55" of a 2:00 budget
	approvals := make(chan string)
	var readyAt atomic.Int64
	result := make(chan error, 1)
	go func() {
		result <- connectPocket(ctx, room, qr, "resume", approvals, func(context.Context) error {
			readyAt.Store(int64(time.Since(start)))
			return errTestDone
		}, func() {}, false, true, []uint32{1}, &pocketVoice{}, nil, nil)
	}()
	code := phone.verifyCode(t, ctx)
	joined := time.Now()
	// The person types at the very end of the verify window: join + verifyWindow - 1 s. That is well
	// after the QR's own budget ran out, and it exercises the whole window.
	if wait := time.Until(joined.Add(verifyWindow - time.Second)); wait > 0 {
		time.Sleep(wait)
	}
	if time.Since(start) <= pairingBudget {
		t.Fatalf("the digits must arrive after the pairing budget (%v in)", time.Since(start))
	}
	select {
	case approvals <- code:
	case <-time.After(3 * time.Second):
		t.Fatalf("the verify step gave up before the digits were typed (%v in)", time.Since(start))
	}
	select {
	case err := <-result:
		if !errors.Is(err, errTestDone) || time.Duration(readyAt.Load()) < pairingBudget {
			t.Fatalf("pairing did not complete after a late join: %v at %v", err, time.Duration(readyAt.Load()))
		}
	case <-time.After(10 * time.Second):
		t.Fatal("connectPocket never returned")
	}
	assertNoSecrets(t, "connectPocket trace", sink.String(), map[string]string{
		"digits": code, "pairing key": b64.EncodeToString(key), "pairing link": qr})
}

// The budget still covers the wait for a scan and the handshake.
func TestPairingBudgetStillLimitsTheWaitForAScan(t *testing.T) {
	setDurations(t, 1*time.Second, 6*time.Second, 3*time.Second)
	key := keyFrom(9)
	srv, _ := newFakeSignal(t)
	room := roomForKey(srv.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	start := time.Now()
	err := connectPocket(ctx, room, srv.URL+"/#pocket="+b64.EncodeToString(key), "resume", make(chan string),
		func(context.Context) error { return nil }, func() {}, false, true, []uint32{1}, &pocketVoice{}, nil, nil)
	if !errors.Is(err, pairingFailed) {
		t.Fatalf("an unscanned code must fail pairing, got %v", err)
	}
	if elapsed := time.Since(start); elapsed < 900*time.Millisecond || elapsed > 6*time.Second {
		t.Fatalf("the scan wait is bound by pairingBudget, took %v", elapsed)
	}
}

// Item 7: the welcome that carries T is resent every trustResendEvery, at most 3 times, until the
// phone confirms; the Mac side reports "trust stored" (the stored callback) only once.
func TestTrustWelcomeResentUntilPhoneConfirms(t *testing.T) {
	for name, tc := range map[string]struct{ confirmAfter, welcomes, stored int }{
		"never confirmed":         {0, 4, 0},
		"confirmed on the first":  {1, 1, 1},
		"confirmed on the second": {2, 2, 1},
	} {
		tc := tc
		t.Run(name, func(t *testing.T) {
			setDurations(t, 20*time.Second, 20*time.Second, 400*time.Millisecond)
			sink := captureTrace(t)
			key := keyFrom(11)
			trust := b64.EncodeToString(keyFrom(77))
			srv, _ := newFakeSignal(t)
			room := roomForKey(srv.URL, key)
			ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
			defer cancel()
			phone := startFakePhone(t, ctx, srv.URL, key, time.Now(), true)
			approvals := make(chan string)
			var stored atomic.Int32
			go func() {
				_ = connectPocket(ctx, room, srv.URL+"/#pocket="+b64.EncodeToString(key), "resume", approvals,
					func(context.Context) error { return nil }, func() {}, false, true, []uint32{1}, &pocketVoice{},
					func() string { return trust }, func() { stored.Add(1) })
			}()
			code := phone.verifyCode(t, ctx)
			select {
			case approvals <- code:
			case <-time.After(5 * time.Second):
				t.Fatal("digits not accepted")
			}
			welcomes := 0
			deadline := time.After(4*400*time.Millisecond + 1500*time.Millisecond)
		collect:
			for {
				select {
				case msg := <-phone.messages:
					var m map[string]any
					if json.Unmarshal([]byte(msg), &m) != nil || m["type"] != "welcome" {
						continue
					}
					if m["trust"] != trust {
						t.Fatalf("a welcome without the trust key: %v", m)
					}
					welcomes++
					if tc.confirmAfter > 0 && welcomes >= tc.confirmAfter {
						// Confirm, then repeat it: duplicates are harmless.
						for i := 0; i < 3; i++ {
							phone.send(`{"type":"trusted"}`)
						}
					}
				case <-deadline:
					break collect
				}
			}
			if welcomes != tc.welcomes {
				t.Fatalf("got %d welcomes with trust, want %d", welcomes, tc.welcomes)
			}
			if int(stored.Load()) != tc.stored {
				t.Fatalf("stored fired %d times, want %d", stored.Load(), tc.stored)
			}
			assertNoSecrets(t, "connectPocket trace", sink.String(), map[string]string{
				"T": trust, "digits": code, "pairing key": b64.EncodeToString(key)})
		})
	}
}

// A phone that does not declare "repeats" (TestFlight build 8) ends the session with `protocol` on
// a second welcome, so it gets the welcome that carries T exactly once, however long it waits.
func TestTrustWelcomeSentOnceWithoutRepeats(t *testing.T) {
	setDurations(t, 20*time.Second, 20*time.Second, 400*time.Millisecond)
	sink := captureTrace(t)
	key := keyFrom(12)
	trust := b64.EncodeToString(keyFrom(78))
	srv, _ := newFakeSignal(t)
	room := roomForKey(srv.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	phone := startFakePhone(t, ctx, srv.URL, key, time.Now()) // no repeats
	approvals := make(chan string)
	go func() {
		_ = connectPocket(ctx, room, srv.URL+"/#pocket="+b64.EncodeToString(key), "resume", approvals,
			func(context.Context) error { return nil }, func() {}, false, true, []uint32{1}, &pocketVoice{},
			func() string { return trust }, func() {})
	}()
	code := phone.verifyCode(t, ctx)
	select {
	case approvals <- code:
	case <-time.After(5 * time.Second):
		t.Fatal("digits not accepted")
	}
	welcomes, withTrust := 0, 0
	// Longer than 3 resend intervals (3 x 400 ms): a repeating helper would have sent 4.
	deadline := time.After(5*400*time.Millisecond + 1500*time.Millisecond)
collect:
	for {
		select {
		case msg := <-phone.messages:
			var m map[string]any
			if json.Unmarshal([]byte(msg), &m) != nil || m["type"] != "welcome" {
				continue
			}
			welcomes++
			if m["trust"] == trust {
				withTrust++
			}
		case <-deadline:
			break collect
		}
	}
	if welcomes != 1 || withTrust != 1 {
		t.Fatalf("got %d welcomes, %d with trust, want exactly 1 and 1", welcomes, withTrust)
	}
	assertNoSecrets(t, "connectPocket trace", sink.String(), map[string]string{
		"T": trust, "digits": code, "pairing key": b64.EncodeToString(key)})
}

// ---- item 12: why verification failed ----

func captureEmitted(t *testing.T, fn func()) []string {
	t.Helper()
	old, oldPanel := os.Stdout, panel
	f, err := os.CreateTemp(t.TempDir(), "emit")
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout, panel = f, true
	defer func() {
		os.Stdout, panel = old, oldPanel
		_ = f.Close()
	}()
	fn()
	data, _ := os.ReadFile(f.Name())
	var lines []string
	for _, line := range strings.Split(string(data), "\n") {
		if line != "" {
			lines = append(lines, line)
		}
	}
	return lines
}

func TestVerifyFailureReasons(t *testing.T) {
	for _, kind := range []string{"wrong", "timeout", "left packet", "left photo", "left closed"} {
		t.Run(kind, func(t *testing.T) {
			var lines []string
			var typed string
			var challenge string
			var result error
			sink := captureTrace(t)
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				approvals := make(chan string, 1)
				packets := make(chan webrtc.DataChannelMessage, 1)
				photos := make(chan []byte, 1)
				lines = captureEmitted(t, func() {
					result = verifyPhone(ctx, func(message string) error {
						var data struct{ Type, Code string }
						_ = json.Unmarshal([]byte(message), &data)
						challenge = data.Code
						switch kind {
						case "wrong":
							typed = "0" + data.Code[1:]
							if typed == data.Code {
								typed = "1" + data.Code[1:]
							}
							approvals <- typed
						case "left packet":
							packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte("bye")}
						case "left photo":
							photos <- []byte{1, 2}
						case "left closed":
							cancel()
						}
						return nil
					}, approvals, packets, photos)
				})
			})
			if result == nil {
				t.Fatal("a failed check must return an error")
			}
			reason := strings.Fields(kind)[0]
			failed := 0
			for _, line := range lines {
				if strings.HasPrefix(line, "verify failed") {
					failed++
					if line != "verify failed "+reason {
						t.Errorf("got %q want %q", line, "verify failed "+reason)
					}
				}
				if challenge != "" && strings.Contains(line, challenge) || typed != "" && strings.Contains(line, typed) {
					t.Errorf("digits in output: %q", line)
				}
			}
			if failed != 1 {
				t.Fatalf("expected exactly one verify failed line, got %v", lines)
			}
			assertNoSecrets(t, "verifyPhone trace", sink.String(), map[string]string{"challenge digits": challenge, "typed digits": typed})
			// The reason is emitted before the helper can exit: after verify phone, before anything else.
			if len(lines) < 2 || lines[0] != "verify phone" {
				t.Fatalf("unexpected output order: %v", lines)
			}
		})
	}
}

func TestVerifySuccessSaysNothingFailed(t *testing.T) {
	var lines []string
	var result error
	synctest.Test(t, func(t *testing.T) {
		approvals := make(chan string, 1)
		lines = captureEmitted(t, func() {
			result = verifyPhone(context.Background(), func(message string) error {
				var data struct{ Type, Code string }
				_ = json.Unmarshal([]byte(message), &data)
				approvals <- data.Code
				return nil
			}, approvals, make(chan webrtc.DataChannelMessage), make(chan []byte))
		})
	})
	if result != nil {
		t.Fatal(result)
	}
	for _, line := range lines {
		if strings.Contains(line, "failed") {
			t.Fatalf("success emitted %q", line)
		}
	}
}

// The verify window is 90 s from `verify phone` with nothing else bounding it.
func TestVerifyWindowIsNinetySeconds(t *testing.T) {
	var lines []string
	synctest.Test(t, func(t *testing.T) {
		done := make(chan error, 1)
		started := time.Now()
		lines = captureEmitted(t, func() {
			go func() {
				done <- verifyPhone(context.Background(), func(string) error { return nil },
					make(chan string), make(chan webrtc.DataChannelMessage), make(chan []byte))
			}()
			time.Sleep(89 * time.Second)
			select {
			case <-done:
				t.Error("gave up before 90 s")
				return
			default:
			}
			time.Sleep(2 * time.Second)
			if err := <-done; err == nil {
				t.Error("timeout must be an error")
			}
		})
		if elapsed := time.Since(started); elapsed < 90*time.Second || elapsed > 92*time.Second {
			t.Errorf("verify lasted %v", elapsed)
		}
	})
	found := false
	for _, line := range lines {
		found = found || line == "verify failed timeout"
	}
	if !found {
		t.Fatalf("no verify failed timeout in %v", lines)
	}
}
