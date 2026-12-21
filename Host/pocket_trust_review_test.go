// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

// Review fixes for trusted iPhone pairing (decisions 9, 10, 13, 14).

func TestAnswerDeclaresNativeOnlyWhenSealed(t *testing.T) {
	room, _ := newPocketRoom(true)
	for name, tc := range map[string]struct {
		extra map[string]any
		want  bool
	}{
		"native app":         {map[string]any{"native": true}, true},
		"browser (no field)": {nil, false},
		"native false":       {map[string]any{"native": false}, false},
		"wrong type":         {map[string]any{"native": "yes"}, false},
	} {
		value := map[string]any{"nonce": "n", "answer": map[string]any{"type": "answer", "sdp": "v=0"}}
		for k, v := range tc.extra {
			value[k] = v
		}
		box, err := room.seal("answer", value)
		if err != nil {
			t.Fatal(err)
		}
		var got pocketAnswer
		err = room.open("answer", box, &got)
		if name == "wrong type" {
			if err == nil && got.Native {
				t.Errorf("%s: declared native", name)
			}
			continue
		}
		if err != nil || got.Native != tc.want || got.Nonce != "n" {
			t.Errorf("%s: err=%v native=%v", name, err, got.Native)
		}
	}
}

func TestAnswerDeclaresRepeatsOnlyWhenSealed(t *testing.T) {
	room, _ := newPocketRoom(true)
	for name, tc := range map[string]struct {
		extra map[string]any
		want  bool
	}{
		"repeats true":       {map[string]any{"native": true, "repeats": true}, true},
		"absent (build 8)":   {map[string]any{"native": true}, false},
		"repeats false":      {map[string]any{"native": true, "repeats": false}, false},
		"browser (no field)": {nil, false},
	} {
		value := map[string]any{"nonce": "n", "answer": map[string]any{"type": "answer", "sdp": "v=0"}}
		for k, v := range tc.extra {
			value[k] = v
		}
		box, err := room.seal("answer", value)
		if err != nil {
			t.Fatal(err)
		}
		var got pocketAnswer
		if err := room.open("answer", box, &got); err != nil || got.Repeats != tc.want || got.Nonce != "n" {
			t.Errorf("%s: err=%v repeats=%v want %v", name, err, got.Repeats, tc.want)
		}
		// The same decode feeds room.repeats in negotiate (r.repeats = answer.Repeats).
		room.repeats = got.Repeats
		if room.repeats != tc.want {
			t.Errorf("%s: room.repeats=%v want %v", name, room.repeats, tc.want)
		}
	}
}

func TestTrustedConfirmationMessage(t *testing.T) {
	if !isTrustedMessage(`{"type":"trusted"}`) || !isTrustedMessage(`{ "type" : "trusted" }`) {
		t.Fatal("confirmation rejected")
	}
	for _, bad := range []string{"", "trusted", `{"type":"trusted","x":1}`, `{"type":"Trusted"}`, `{"type":"ready"}`,
		`{"type":1}`, `[{"type":"trusted"}]`, `{"type":"trusted"`, "ready"} {
		if isTrustedMessage(bad) {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestStartedSessionEndsOnlyOnNonRecoverableErrors(t *testing.T) {
	for err, want := range map[error]bool{
		pairingFailed: true, errors.New("x"): true, context.DeadlineExceeded: true,
		transportLost: false, errRejoin: false, nil: false,
	} {
		if endsStartedSession(true, err) != want {
			t.Errorf("started %v: want %v", err, want)
		}
		if endsStartedSession(false, err) {
			t.Errorf("not started %v: must not end", err)
		}
	}
}

// A helper that began from a code pairing still polls sha256(T) once T is known.
func TestCodePairedHelperPollsTrustMailboxAfterStored(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	rotating := roomForKey(srv.URL, keyFrom(40))
	rec := &pocketRecovery{room: rotating}
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(90))})
	short, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	if next, _ := rec.wait(short); next != nil {
		t.Fatal("a wake in the T mailbox was accepted before T was stored")
	}
	cancel()
	attachTrust(rec, srv.URL, b64.EncodeToString(key))
	ctx, stop := context.WithTimeout(context.Background(), 5*time.Second)
	defer stop()
	next, err := rec.wait(ctx)
	if err != nil || next == nil || next.id != mailboxID(keyFrom(90)) {
		t.Fatalf("T wake ignored after store: %v", err)
	}
	if rec.room != rotating {
		t.Fatal("T wake replaced the rotating mailbox")
	}
	rec.previous = rec.trust
	rec.end()
	if mailbox.closeWrites(mailboxID(key)) != 0 {
		t.Fatal("ending wrote to the T mailbox")
	}
	// Forget in the T mailbox still revokes.
	mailbox.setFor(rotating.id, pocketReply{}) // end() above left its own notice there
	closed, _ := phone.seal("close", "end")
	mailbox.set(pocketReply{Closed: closed})
	if _, err := rec.wait(ctx); !errors.Is(err, errTrustRevoked) {
		t.Fatalf("forget not seen: %v", err)
	}
	attachTrust(nil, srv.URL, "x")
	attachTrust(rec, srv.URL, "not a key")
}

func TestBackoffPersistsAndDoublesOnErrors(t *testing.T) {
	r := &pocketRecovery{}
	if p := r.nextPause(false); p != 800*time.Millisecond {
		t.Fatalf("first pause %v", p)
	}
	// A failed attempt (a new wait on the same recovery) does not start over.
	r.began = time.Now().Add(-20 * time.Second)
	if p := r.nextPause(false); p != 3*time.Second {
		t.Fatalf("schedule restarted: %v", p)
	}
	r.began = time.Now().Add(-3 * time.Minute)
	if p := r.nextPause(false); p != 12*time.Second {
		t.Fatalf("long schedule lost: %v", p)
	}
	// Errors (offline, 429) double, up to 30 s (under the phone's 40 s trusted wake window), and stay doubled until a poll works.
	r = &pocketRecovery{began: time.Now()}
	var last time.Duration
	for i, want := range []time.Duration{1600 * time.Millisecond, 3200 * time.Millisecond, 6400 * time.Millisecond, 12800 * time.Millisecond, 25600 * time.Millisecond} {
		if last = r.nextPause(true); last != want {
			t.Fatalf("error %d: %v want %v", i, last, want)
		}
	}
	for i := 0; i < 10; i++ {
		last = r.nextPause(true)
	}
	if last != 30*time.Second {
		t.Fatalf("not capped at 30 s: %v", last)
	}
	if p := r.nextPause(false); p != 800*time.Millisecond {
		t.Fatalf("did not recover after a good poll: %v", p)
	}
	r.nextPause(true)
	r.connected()
	if !r.began.IsZero() || r.errPause != 0 {
		t.Fatal("a real connection must reset the schedule")
	}
}

func TestRevokeIsFlushedBeforeExit(t *testing.T) {
	var lines []string
	out := revokeFlush(func(e string, v any) { lines = append(lines, fmt.Sprintf("%s %v", e, v)) })
	start := time.Now()
	out("trust", "seen "+wakeDigest("x"))
	if time.Since(start) > 100*time.Millisecond {
		t.Fatal("ordinary lines must not wait")
	}
	start = time.Now()
	out("trust", "revoked")
	if time.Since(start) < 150*time.Millisecond || len(lines) != 2 || lines[1] != "trust revoked" {
		t.Fatalf("revoke not held: %v %v", time.Since(start), lines)
	}
}

// A connected session must still notice the phone's Forget.
func TestForgetEndsALiveSession(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	trust := trustedRecovery(srv.URL, b64.EncodeToString(key)).trust
	forget, _ := phone.seal("close", "end")
	var got error
	go func() {
		time.Sleep(120 * time.Millisecond)
		mailbox.set(pocketReply{Closed: forget})
	}()
	start := time.Now()
	got = withTrustWatch(context.Background(), func() *pocketRoom { return trust }, 40*time.Millisecond, func(ctx context.Context) error {
		select {
		case <-ctx.Done(): // the session is cut off
			return transportLost
		case <-time.After(5 * time.Second):
			t.Error("session was not ended")
			return nil
		}
	})
	if !errors.Is(got, errTrustRevoked) || time.Since(start) > 3*time.Second {
		t.Fatalf("live session survived Forget: %v", got)
	}
	if mailbox.closeWrites(mailboxID(key)) != 0 {
		t.Fatal("the watcher wrote to the T mailbox")
	}
	// Without Forget the session's own result passes through; wakes are left alone.
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(5))})
	err := withTrustWatch(context.Background(), func() *pocketRoom { return trust }, 20*time.Millisecond, func(ctx context.Context) error {
		time.Sleep(100 * time.Millisecond)
		return transportLost
	})
	if !errors.Is(err, transportLost) {
		t.Fatalf("got %v", err)
	}
	// No T yet (a code pairing before trust stored): nothing is polled.
	before := mailbox.polls(mailboxID(key))
	_ = withTrustWatch(context.Background(), func() *pocketRoom { return nil }, 10*time.Millisecond, func(ctx context.Context) error {
		time.Sleep(60 * time.Millisecond)
		return nil
	})
	if mailbox.polls(mailboxID(key)) != before {
		t.Fatal("polled without a T")
	}
}

// The helper loop turns a Forget found during a session into one `trust revoked`.
func TestRunTrustedForgetDuringSession(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(60))})
	forget, _ := phone.seal("close", "end")
	trusts := make(chan string, 1)
	trusts <- b64.EncodeToString(key)
	var log lineLog
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	err := runTrusted(ctx, srv.URL, trusts, make(chan string), 5*time.Second, log.add,
		func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error {
			go func() { time.Sleep(80 * time.Millisecond); mailbox.set(pocketReply{Closed: forget}) }()
			return withTrustWatch(ctx, func() *pocketRoom { return rec.trust }, 30*time.Millisecond, func(c context.Context) error {
				<-c.Done()
				return transportLost
			})
		})
	if err != nil || log.count("trust revoked") != 1 {
		t.Fatalf("err=%v lines=%v", err, log.all())
	}
}

func TestReconnectKeepsTrustStateInCodePairedHelper(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	var seen []string
	old := &pocketRecovery{room: roomForKey(srv.URL, keyFrom(1)), last: "x", onSeen: func(h string) { seen = append(seen, h) }}
	attachTrust(old, srv.URL, b64.EncodeToString(key))
	wake := sealWake(phone, keyFrom(70))
	mailbox.set(pocketReply{Box: wake})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if next, err := old.wait(ctx); err != nil || next == nil {
		t.Fatalf("wake: %v", err)
	}
	rebuilt := nextRecovery(old, roomForKey(srv.URL, keyFrom(2)))
	if rebuilt.trust == nil || rebuilt.seen != wakeDigest(wake) || rebuilt.onSeen == nil || rebuilt.previous != old.room {
		t.Fatal("trust state lost across a reconnect")
	}
	// The same wake is not taken again, and a new one is still reported.
	short, stop := context.WithTimeout(context.Background(), 250*time.Millisecond)
	if next, _ := rebuilt.wait(short); next != nil {
		t.Fatal("replayed wake accepted after a reconnect")
	}
	stop()
	mailbox.set(pocketReply{Box: sealWake(phone, keyFrom(71))})
	if next, err := rebuilt.wait(ctx); err != nil || next == nil {
		t.Fatalf("new wake: %v", err)
	}
	if len(seen) != 2 {
		t.Fatalf("seen reported %d times", len(seen))
	}
}
