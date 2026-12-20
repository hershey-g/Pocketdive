// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

// Second round of acceptance tests for trusted iPhone pairing (decisions 1 to 4
// of the spec). Shares the fake pairing service in pocket_trust_test.go.
//
// Additional APIs these tests require in package main (Host/):
//
//	type trustedAttempt func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error
//	func trustedLoop(ctx context.Context, rec *pocketRecovery, attempt trustedAttempt,
//	    out func(event string, value any)) error
//	func runTrusted(ctx context.Context, origin string, trusts, seens <-chan string,
//	    timeout time.Duration, out func(event string, value any), attempt trustedAttempt) error
//	func trustedFlagsOK(pocket, trusted bool) bool
//	func wakeDigest(box string) string                 // hex sha256 of the sealed wake string
//	func parseSeenLine(line string) (string, bool)      // "seen " + 64 lowercase hex
//	func watchPanelTrusted(parent io.Reader, voice *pocketVoice, approvals chan<- string,
//	    trusts, seens chan<- string) (context.Context, context.CancelFunc, <-chan struct{})
//	pocketRecovery gains: trust *pocketRoom (the T mailbox, kept for the whole helper),
//	    onSeen func(hex string) (called when a wake is accepted), and
//	    func (r *pocketRecovery) setSeen(hex string)

func keyFrom(seed byte) []byte {
	k := make([]byte, 32)
	for i := range k {
		k[i] = seed + byte(i)
	}
	return k
}

func sealWake(room *pocketRoom, fresh []byte) string {
	box, err := room.seal("wake", b64.EncodeToString(fresh))
	if err != nil {
		panic(err)
	}
	return box
}

func TestTrustedEndNeverWritesCloseToTrustMailbox(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	trustID := mailboxID(key)
	// Before any session: nothing at all may be sealed.
	idle := trustedRecovery(srv.URL, b64.EncodeToString(key))
	idle.end()
	if n := mailbox.closeWrites(trustID); n != 0 {
		t.Fatalf("idle trusted helper wrote %d close notices to the T mailbox", n)
	}
	// After a session started, recovery rotates. End signals only the rotating mailboxes.
	rec := trustedRecovery(srv.URL, b64.EncodeToString(key))
	rotating := roomForKey(srv.URL, keyFrom(40))
	previous := roomForKey(srv.URL, keyFrom(80))
	rec.room, rec.previous = rotating, previous
	rec.end()
	if n := mailbox.closeWrites(trustID); n != 0 {
		t.Fatalf("End wrote %d close notices to the T mailbox: that would forget the phone", n)
	}
	if mailbox.closeWrites(rotating.id) < 1 {
		t.Fatal("End must still tell the phone through the rotating mailbox")
	}
	// Even if a rotating pointer is the T mailbox itself (before the first rotation).
	again := trustedRecovery(srv.URL, b64.EncodeToString(key))
	again.previous = again.room
	again.end()
	if n := mailbox.closeWrites(trustID); n != 0 {
		t.Fatal("end() wrote to the T mailbox through room or previous")
	}
}

func TestTrustMailboxStaysLiveDuringSession(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	trustID := mailboxID(key)
	phoneT := roomForKey(srv.URL, key)
	rotKey := keyFrom(40)
	rotating := roomForKey(srv.URL, rotKey)
	newRec := func() *pocketRecovery {
		rec := trustedRecovery(srv.URL, trust)
		rec.room, rec.previous = rotating, nil // what a started session does
		return rec
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. A wake in the T mailbox still starts an attempt (the phone lost the rotating key).
	fresh := keyFrom(120)
	mailbox.set(pocketReply{Box: sealWake(phoneT, fresh)})
	rec := newRec()
	attempt, err := rec.wait(ctx)
	if err != nil || attempt == nil || attempt.id != mailboxID(fresh) {
		t.Fatalf("wake in the T mailbox ignored during a session: %v", err)
	}
	if mailbox.polls(trustID) < 1 {
		t.Fatal("the T mailbox was not polled during a session")
	}
	// Accepting a T wake must not replace the rotating mailbox.
	mailbox.set(pocketReply{})
	closed, _ := rotating.seal("close", "end")
	mailbox.setFor(rotating.id, pocketReply{Closed: closed})
	if _, err := rec.wait(ctx); !errors.Is(err, errPhoneClosed) || errors.Is(err, errTrustRevoked) {
		t.Fatalf("rotating mailbox lost after a T wake: %v", err)
	}

	// Idle: both mailboxes are polled while waiting.
	mailbox.set(pocketReply{})
	mailbox.setFor(rotating.id, pocketReply{})
	beforeT, beforeR := mailbox.polls(trustID), mailbox.polls(rotating.id)
	quiet, stopQuiet := context.WithTimeout(context.Background(), 200*time.Millisecond)
	if next, err := newRec().wait(quiet); next != nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("idle wait returned early")
	}
	stopQuiet()
	if mailbox.polls(trustID) <= beforeT || mailbox.polls(rotating.id) <= beforeR {
		t.Fatal("must wait on both the T mailbox and the rotating mailbox")
	}

	// 2. A wake sealed with the rotating key still works (normal resume).
	mailbox.setFor(rotating.id, pocketReply{Box: sealWake(rotating, keyFrom(150))})
	if next, err := newRec().wait(ctx); err != nil || next == nil || next.id != mailboxID(keyFrom(150)) {
		t.Fatalf("rotating wake ignored: %v", err)
	}
	mailbox.setFor(rotating.id, pocketReply{})

	// 3. close=end in the T mailbox during a session is a revoke.
	forget, _ := phoneT.seal("close", "end")
	mailbox.set(pocketReply{Closed: forget})
	if next, err := newRec().wait(ctx); next != nil || !errors.Is(err, errTrustRevoked) {
		t.Fatalf("Forget during a session was not a revoke: %v", err)
	}
	// 4. close=end in a rotating mailbox is the phone's End, never a revoke.
	mailbox.set(pocketReply{})
	mailbox.setFor(rotating.id, pocketReply{Closed: closed})
	if _, err := newRec().wait(ctx); !errors.Is(err, errPhoneClosed) || errors.Is(err, errTrustRevoked) {
		t.Fatalf("phone End must stay errPhoneClosed: %v", err)
	}
}

func TestTrustedLoopGoesBackToWaitingAfterFailedAttempts(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	failures := []error{errRejoin, pairingFailed, transportLost, errors.New("anything else"), context.DeadlineExceeded}
	var rooms []string
	attempts := 0
	var events []string
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(10))})
	rec := trustedRecovery(srv.URL, b64.EncodeToString(key))
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	err := trustedLoop(ctx, rec, func(ctx context.Context, r *pocketRecovery, room *pocketRoom) error {
		rooms = append(rooms, room.id)
		attempts++
		if attempts <= len(failures) {
			// The phone retries with a fresh wake.
			mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(byte(10+attempts)))})
			return failures[attempts-1]
		}
		return nil // End from the phone or the Mac
	}, func(e string, v any) { events = append(events, fmt.Sprintf("%s %v", e, v)) })
	if err != nil {
		t.Fatalf("clean end returned %v", err)
	}
	if attempts != len(failures)+1 {
		t.Fatalf("a failed attempt ended the helper: %d attempts", attempts)
	}
	for i, id := range rooms {
		if id != mailboxID(keyFrom(byte(10+i))) {
			t.Fatalf("attempt %d used the wrong room", i)
		}
	}
	for _, e := range events {
		if strings.HasPrefix(e, "trust revoked") {
			t.Fatal("failed attempts must never look like a revoke")
		}
	}
}

func TestTrustedLoopExitsOnlyOnStopEndOrRevoke(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	trust := b64.EncodeToString(key)

	// Stop: canceled context ends a wait quietly.
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- trustedLoop(ctx, trustedRecovery(srv.URL, trust), func(context.Context, *pocketRecovery, *pocketRoom) error {
			t.Error("attempt without a wake")
			return nil
		}, func(string, any) {})
	}()
	time.Sleep(100 * time.Millisecond)
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("stop returned %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("stop did not end the wait")
	}

	// Revoke: emits trust revoked exactly once and returns nil (exit 0).
	forget, _ := phone.seal("close", "end")
	mailbox.set(pocketReply{Closed: forget})
	var events []string
	err := trustedLoop(context.Background(), trustedRecovery(srv.URL, trust), func(context.Context, *pocketRecovery, *pocketRoom) error {
		t.Error("attempt after revoke")
		return nil
	}, func(e string, v any) { events = append(events, fmt.Sprintf("%s %v", e, v)) })
	if err != nil || len(events) != 1 || events[0] != "trust revoked" {
		t.Fatalf("revoke: err=%v events=%v", err, events)
	}
	if mailbox.closeWrites(mailboxID(key)) != 0 {
		t.Fatal("the loop wrote a close notice to the T mailbox")
	}

	// A revoke seen right after a failed attempt still wins.
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(20))})
	events = nil
	calls := 0
	err = trustedLoop(context.Background(), trustedRecovery(srv.URL, trust), func(context.Context, *pocketRecovery, *pocketRoom) error {
		calls++
		mailbox.set(pocketReply{Closed: forget})
		return errRejoin
	}, func(e string, v any) { events = append(events, fmt.Sprintf("%s %v", e, v)) })
	if err != nil || calls != 1 || len(events) != 1 || events[0] != "trust revoked" {
		t.Fatalf("revoke after failure: err=%v calls=%d events=%v", err, calls, events)
	}
}

func TestWakeDigestAndSeenReplayProtection(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	trust := b64.EncodeToString(key)
	wake := sealWake(phone, keyFrom(30))
	digest := wakeDigest(wake)
	if len(digest) != 64 || strings.Trim(digest, "0123456789abcdef") != "" {
		t.Fatalf("digest must be 64 lowercase hex chars: %q", digest)
	}
	if digest == wakeDigest(sealWake(phone, keyFrom(30))) {
		t.Fatal("digest must depend on the sealed value, not only the key")
	}
	if strings.Contains(digest, trust) || strings.Contains(digest, b64.EncodeToString(keyFrom(30))) {
		t.Fatal("digest leaks a key")
	}
	mailbox.set(pocketReply{Box: wake})

	// Accepting a wake reports exactly its digest.
	var seen []string
	rec := trustedRecovery(srv.URL, trust)
	rec.onSeen = func(h string) { seen = append(seen, h) }
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if next, err := rec.wait(ctx); err != nil || next == nil {
		t.Fatalf("wake not accepted: %v", err)
	}
	if len(seen) != 1 || seen[0] != digest {
		t.Fatalf("seen callback: %v", seen)
	}

	// A fresh helper that is told the digest ignores the stale replay.
	stale := trustedRecovery(srv.URL, trust)
	stale.setSeen(digest)
	short, cancelShort := context.WithTimeout(context.Background(), 300*time.Millisecond)
	next, err := stale.wait(short)
	cancelShort()
	if next != nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("replayed wake accepted: %v", err)
	}
	// A different seen value does not block it, and a new wake always gets through.
	other := trustedRecovery(srv.URL, trust)
	other.setSeen(strings.Repeat("0", 64))
	if next, err := other.wait(ctx); err != nil || next == nil {
		t.Fatalf("unrelated seen blocked a wake: %v", err)
	}
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(30))}) // same key, new sealed box
	fresh := trustedRecovery(srv.URL, trust)
	fresh.setSeen(digest)
	if next, err := fresh.wait(ctx); err != nil || next == nil {
		t.Fatalf("a new wake was blocked by an old digest: %v", err)
	}
}

func TestParseSeenLine(t *testing.T) {
	good := strings.Repeat("ab12", 16)
	if got, ok := parseSeenLine("seen " + good); !ok || got != good {
		t.Fatal("valid seen line rejected")
	}
	for name, line := range map[string]string{
		"empty":        "",
		"no value":     "seen",
		"short":        "seen " + good[:63],
		"long":         "seen " + good + "0",
		"uppercase":    "seen " + strings.ToUpper(good),
		"non hex":      "seen " + good[:63] + "g",
		"two spaces":   "seen  " + good,
		"trailing":     "seen " + good + " ",
		"wrong verb":   "trust " + good,
		"a trust key":  "seen " + b64.EncodeToString(trustKeyBytes()),
		"no space":     "seen" + good,
		"base64 value": "seen " + strings.Repeat("A", 64),
	} {
		if got, ok := parseSeenLine(line); ok || got != "" {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestPanelDeliversSeenLineAndIgnoresMalformed(t *testing.T) {
	trust := b64.EncodeToString(trustKeyBytes())
	good := strings.Repeat("0f", 32)
	input, panel := io.Pipe()
	defer input.Close()
	defer panel.Close()
	trusts, seens := make(chan string, 1), make(chan string, 1)
	ctx, cancel, armed := watchPanelTrusted(input, &pocketVoice{}, make(chan string), trusts, seens)
	defer cancel()
	_, _ = io.WriteString(panel, "trust "+trust+"\nseen nonsense\nseen "+strings.ToUpper(good)+"\nseen "+good+"\nvisible\n")
	select {
	case got := <-seens:
		if got != good {
			t.Fatalf("wrong seen: %q", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("seen never delivered")
	}
	select {
	case got := <-trusts:
		if got != trust {
			t.Fatal("trust lost")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("trust never delivered")
	}
	select {
	case <-armed:
	case <-time.After(2 * time.Second):
		t.Fatal("visible lost after seen lines")
	}
	if ctx.Err() != nil {
		t.Fatal("malformed seen lines must be ignored, not end the session")
	}
	select {
	case got := <-seens:
		t.Fatalf("malformed seen delivered: %q", got)
	default:
	}
}

func TestPanelSeenWithoutChannelIsHarmless(t *testing.T) {
	input, panel := io.Pipe()
	defer input.Close()
	defer panel.Close()
	ctx, cancel, armed := watchPanelTrust(input, &pocketVoice{}, make(chan string), make(chan string, 1))
	defer cancel()
	_, _ = io.WriteString(panel, "seen "+strings.Repeat("0", 64)+"\nvisible\n")
	select {
	case <-armed:
	case <-time.After(2 * time.Second):
		t.Fatal("lost visible")
	}
	if ctx.Err() != nil {
		t.Fatal("seen line ended the session")
	}
}

func TestTrustedFlagsRequirePocket(t *testing.T) {
	for _, tc := range []struct{ pocket, trusted, ok bool }{
		{true, true, true}, {true, false, true}, {false, false, true}, {false, true, false},
	} {
		if trustedFlagsOK(tc.pocket, tc.trusted) != tc.ok {
			t.Errorf("pocket=%v trusted=%v", tc.pocket, tc.trusted)
		}
	}
}

type lineLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *lineLog) add(e string, v any) {
	l.mu.Lock()
	l.lines = append(l.lines, fmt.Sprintf("%s %v", e, v))
	l.mu.Unlock()
}
func (l *lineLog) all() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]string(nil), l.lines...)
}
func (l *lineLog) count(line string) int {
	n := 0
	for _, x := range l.all() {
		if x == line {
			n++
		}
	}
	return n
}

func TestRunTrustedMissingOrMalformedTrustIsFatalAndSilent(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	good := b64.EncodeToString(key)
	for name, send := range map[string]string{
		"missing":   "",
		"short":     good[:42],
		"padded":    good[:42] + "=",
		"plus":      good[:42] + "+",
		"too long":  good + "A",
		"not a key": "hello world",
	} {
		trusts := make(chan string, 1)
		if send != "" {
			trusts <- send
		}
		var log lineLog
		err := runTrusted(context.Background(), srv.URL, trusts, make(chan string), 100*time.Millisecond, log.add,
			func(context.Context, *pocketRecovery, *pocketRoom) error {
				t.Errorf("%s: attempted a connection", name)
				return nil
			})
		if err == nil {
			t.Errorf("%s: must be fatal", name)
		}
		for _, line := range log.all() {
			if strings.HasPrefix(line, "listening") || strings.HasPrefix(line, "pocket ") {
				t.Errorf("%s: emitted %q without a valid T", name, line)
			}
		}
	}
	if len(mailbox.polled) != 0 {
		t.Fatal("polled a mailbox without a valid T")
	}
}

func TestRunTrustedEndToEndLoop(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	wake1 := sealWake(phone, keyFrom(60))
	wake2 := sealWake(phone, keyFrom(61))
	mailbox.set(pocketReply{Box: wake1})
	trusts := make(chan string, 1)
	trusts <- trust
	var log lineLog
	attempts := 0
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	err := runTrusted(ctx, srv.URL, trusts, make(chan string), 5*time.Second, log.add,
		func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error {
			attempts++
			if attempts == 1 {
				if room.id != mailboxID(keyFrom(60)) {
					t.Error("first attempt in the wrong room")
				}
				mailbox.set(pocketReply{Box: wake2})
				return errRejoin
			}
			if room.id != mailboxID(keyFrom(61)) {
				t.Error("second attempt in the wrong room")
			}
			return nil
		})
	if err != nil || attempts != 2 {
		t.Fatalf("err=%v attempts=%d", err, attempts)
	}
	if n := log.count("listening trusted"); n != 1 {
		t.Fatalf("listening trusted emitted %d times", n)
	}
	for _, want := range []string{"trust seen " + wakeDigest(wake1), "trust seen " + wakeDigest(wake2)} {
		if log.count(want) != 1 {
			t.Fatalf("missing %q in %v", want, log.all())
		}
	}
	secrets := []string{trust, b64.EncodeToString(keyFrom(60)), b64.EncodeToString(keyFrom(61)), "#pocket="}
	for _, line := range log.all() {
		if strings.HasPrefix(line, "pocket ") || strings.HasPrefix(line, "ready ") {
			t.Fatalf("trusted mode showed a QR link: %q", line)
		}
		for _, secret := range secrets {
			if strings.Contains(line, secret) {
				t.Fatalf("a key leaked into an emitted line: %q", line)
			}
		}
	}
	if mailbox.closeWrites(mailboxID(key)) != 0 {
		t.Fatal("the helper wrote a close notice into the T mailbox")
	}
}

func TestRunTrustedHonorsSeenAndWaitsQuietly(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	wake := sealWake(phone, keyFrom(70))
	mailbox.set(pocketReply{Box: wake})
	trusts, seens := make(chan string, 1), make(chan string, 1)
	trusts <- trust
	seens <- wakeDigest(wake)
	var log lineLog
	ctx, cancel := context.WithTimeout(context.Background(), 600*time.Millisecond)
	defer cancel()
	err := runTrusted(ctx, srv.URL, trusts, seens, 5*time.Second, log.add,
		func(context.Context, *pocketRecovery, *pocketRoom) error {
			t.Error("a replayed wake started an attempt")
			return nil
		})
	if err != nil {
		t.Fatalf("stop must be a clean exit: %v", err)
	}
	if log.count("listening trusted") != 1 {
		t.Fatalf("listening trusted: %v", log.all())
	}
	if mailbox.polls(mailboxID(key)) < 1 {
		t.Fatal("never polled the T mailbox")
	}
}

func TestRunTrustedRevokeEmitsOnceAndExitsCleanly(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	forget, _ := phone.seal("close", "end")
	mailbox.set(pocketReply{Closed: forget})
	trusts := make(chan string, 1)
	trusts <- b64.EncodeToString(key)
	var log lineLog
	err := runTrusted(context.Background(), srv.URL, trusts, make(chan string), 5*time.Second, log.add,
		func(context.Context, *pocketRecovery, *pocketRoom) error {
			t.Error("attempt after forget")
			return nil
		})
	if err != nil {
		t.Fatalf("revoke must exit 0, got %v", err)
	}
	if log.count("trust revoked") != 1 {
		t.Fatalf("expected one trust revoked: %v", log.all())
	}
}
