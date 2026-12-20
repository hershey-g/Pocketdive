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
	// Errors (offline, 429) double, up to a minute, and stay doubled until a poll works.
	r = &pocketRecovery{began: time.Now()}
	var last time.Duration
	for i, want := range []time.Duration{1600 * time.Millisecond, 3200 * time.Millisecond, 6400 * time.Millisecond} {
		if last = r.nextPause(true); last != want {
			t.Fatalf("error %d: %v want %v", i, last, want)
		}
	}
	for i := 0; i < 10; i++ {
		last = r.nextPause(true)
	}
	if last != time.Minute {
		t.Fatalf("not capped: %v", last)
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
