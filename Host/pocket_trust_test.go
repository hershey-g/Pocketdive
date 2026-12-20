// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// Acceptance tests for "Trusted iPhone pairing" (mac-host track).
//
// APIs these tests require in package main (Host/):
//
//	parseTrustLine(line string) (string, bool)
//	welcomeTrust(qr, trust string) string
//	welcomeInfo(count int, driver, sync, canDetail bool, resume, trust string) []byte
//	sessionEvent(trusted bool) string
//	watchPanelTrust(parent io.Reader, voice *pocketVoice, approvals chan<- string,
//	    trusts chan<- string) (context.Context, context.CancelFunc, <-chan struct{})
//	awaitTrust(ctx context.Context, trusts <-chan string, timeout time.Duration) (string, bool)
//	trustedRecovery(origin, trust string) *pocketRecovery
//	var errTrustRevoked error

func trustKeyBytes() []byte {
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 1)
	}
	return key
}

func TestParseTrustLine(t *testing.T) {
	good := b64.EncodeToString(trustKeyBytes())
	if len(good) != 43 {
		t.Fatal("test key must be 43 chars")
	}
	if got, ok := parseTrustLine("trust " + good); !ok || got != good {
		t.Fatalf("valid trust line rejected: %q %v", got, ok)
	}
	// All base64url alphabet members, including - and _.
	alphabet := "AZaz09-_" + strings.Repeat("A", 35)
	if got, ok := parseTrustLine("trust " + alphabet); !ok || got != alphabet {
		t.Fatal("url-safe alphabet rejected")
	}
	for name, line := range map[string]string{
		"empty":            "",
		"no value":         "trust",
		"no value space":   "trust ",
		"too short":        "trust " + good[:42],
		"too long":         "trust " + good + "A",
		"padded":           "trust " + good[:42] + "=",
		"double padded":    "trust " + good[:41] + "==",
		"plus":             "trust " + good[:42] + "+",
		"slash":            "trust " + good[:42] + "/",
		"std alphabet":     "trust " + strings.Repeat("+/", 21) + "A",
		"space inside":     "trust " + good[:20] + " " + good[21:],
		"newline inside":   "trust " + good[:20] + "\n" + good[21:],
		"two spaces":       "trust  " + good,
		"trailing space":   "trust " + good + " ",
		"wrong verb":       "allow " + good,
		"upper verb":       "Trust " + good,
		"no space":         "trust" + good,
		"key only":         good,
		"extra token":      "trust " + good + " extra",
		"non ascii letter": "trust " + good[:42] + "é",
	} {
		if got, ok := parseTrustLine(line); ok || got != "" {
			t.Errorf("%s: accepted %q", name, line)
		}
	}
}

func TestWelcomeTrustOnlyOnCodeApprovedConnection(t *testing.T) {
	trust := b64.EncodeToString(trustKeyBytes())
	for name, tc := range map[string]struct{ qr, trust, want string }{
		"code approved with T":       {"https://pocketdive.ai/#pocket=abc", trust, trust},
		"trusted or recovery with T": {"", trust, ""},
		"code approved without T":    {"https://pocketdive.ai/#pocket=abc", "", ""},
		"no qr no T":                 {"", "", ""},
		"malformed short T":          {"https://pocketdive.ai/#pocket=abc", trust[:42], ""},
		"malformed padded T":         {"https://pocketdive.ai/#pocket=abc", trust[:42] + "=", ""},
		"malformed plus T":           {"https://pocketdive.ai/#pocket=abc", trust[:42] + "+", ""},
	} {
		if got := welcomeTrust(tc.qr, tc.trust); got != tc.want {
			t.Errorf("%s: got %q want %q", name, got, tc.want)
		}
	}
}

func TestWelcomeCarriesTrustOnlyWhenGiven(t *testing.T) {
	trust := b64.EncodeToString(trustKeyBytes())
	var with map[string]any
	if err := json.Unmarshal(welcomeInfo(2, true, true, true, "RESUMEKEY", trust), &with); err != nil {
		t.Fatal(err)
	}
	if with["type"] != "welcome" || with["count"] != float64(2) || with["resume"] != "RESUMEKEY" ||
		with["rejoin"] != true || with["voice"] != true || with["micMeter"] != true ||
		with["sync"] != true || with["zoomDetail"] != true || with["trust"] != trust {
		t.Fatalf("unexpected welcome with trust: %v", with)
	}
	var without map[string]any
	if err := json.Unmarshal(welcomeInfo(1, false, false, false, "RESUMEKEY", ""), &without); err != nil {
		t.Fatal(err)
	}
	if _, present := without["trust"]; present {
		t.Fatal("welcome must not carry a trust field when none was approved")
	}
	if without["type"] != "welcome" || without["count"] != float64(1) || without["resume"] != "RESUMEKEY" ||
		without["rejoin"] != true || without["voice"] != false || without["micMeter"] != false ||
		without["sync"] != false || without["zoomDetail"] != false {
		t.Fatalf("existing welcome fields changed: %v", without)
	}
	if strings.Contains(string(welcomeInfo(1, true, true, true, "RESUMEKEY", "")), "trust") {
		t.Fatal("welcome JSON mentions trust without a key")
	}
}

func TestSessionEventForTrustedConnection(t *testing.T) {
	if sessionEvent(false) != "pocket" || sessionEvent(true) != "trusted" {
		t.Fatal("trusted connections must emit session trusted, code-approved ones session pocket")
	}
}

func TestPanelDeliversTrustLine(t *testing.T) {
	trust := b64.EncodeToString(trustKeyBytes())
	input, panel := io.Pipe()
	defer input.Close()
	defer panel.Close()
	trusts := make(chan string, 1)
	ctx, cancel, armed := watchPanelTrust(input, &pocketVoice{}, make(chan string), trusts)
	defer cancel()
	_, _ = io.WriteString(panel, "trust "+trust+"\nvisible\n")
	select {
	case got := <-trusts:
		if got != trust {
			t.Fatal("wrong trust key delivered")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("trust line never delivered")
	}
	select {
	case <-armed:
	case <-time.After(2 * time.Second):
		t.Fatal("visible after trust line was lost")
	}
	if ctx.Err() != nil {
		t.Fatal("a trust line must not end the session")
	}
}

func TestPanelIgnoresMalformedTrustLine(t *testing.T) {
	good := b64.EncodeToString(trustKeyBytes())
	for _, bad := range []string{"trust short", "trust " + good + "=", "trust " + good[:42] + "+", "trust "} {
		input, panel := io.Pipe()
		trusts := make(chan string, 1)
		ctx, cancel, armed := watchPanelTrust(input, &pocketVoice{}, make(chan string), trusts)
		_, _ = io.WriteString(panel, bad+"\nvisible\n")
		select {
		case <-armed:
		case <-time.After(2 * time.Second):
			t.Fatalf("%q: later lines were lost", bad)
		}
		select {
		case got := <-trusts:
			t.Fatalf("%q: delivered %q", bad, got)
		default:
		}
		if ctx.Err() != nil {
			t.Fatalf("%q: malformed trust must be ignored, not end the session", bad)
		}
		cancel()
		input.Close()
		panel.Close()
	}
}

func TestPanelExitStillRevokesWithTrustChannel(t *testing.T) {
	input, panel := io.Pipe()
	defer input.Close()
	ctx, cancel, _ := watchPanelTrust(input, &pocketVoice{}, make(chan string), make(chan string, 1))
	defer cancel()
	panel.Close()
	select {
	case <-ctx.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("closing the parent pipe did not cancel the session")
	}
}

func TestAwaitTrust(t *testing.T) {
	trust := b64.EncodeToString(trustKeyBytes())
	ready := make(chan string, 1)
	ready <- trust
	if got, ok := awaitTrust(context.Background(), ready, 5*time.Second); !ok || got != trust {
		t.Fatal("did not return a supplied trust key")
	}
	start := time.Now()
	if got, ok := awaitTrust(context.Background(), make(chan string), 80*time.Millisecond); ok || got != "" {
		t.Fatal("returned a key that never arrived")
	}
	if d := time.Since(start); d < 70*time.Millisecond || d > 2*time.Second {
		t.Fatalf("timeout not honored: %v", d)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	start = time.Now()
	if _, ok := awaitTrust(ctx, make(chan string), 5*time.Second); ok || time.Since(start) > time.Second {
		t.Fatal("a canceled session must stop waiting for the key")
	}
}

// A fake pairing service. It answers resume polls per mailbox id (sha256 of the
// key), stores close notices like the real service, and records every poll and
// every close write so tests can assert what the helper did and did not send.
type trustMailbox struct {
	mu      sync.Mutex
	id      string
	replies map[string]pocketReply
	polled  map[string]int
	closes  map[string]int
}

func mailboxID(key []byte) string {
	digest := sha256.Sum256(key)
	return hex.EncodeToString(digest[:])
}

func newTrustMailbox(t *testing.T, key []byte) (*httptest.Server, *trustMailbox) {
	m := &trustMailbox{id: mailboxID(key), replies: map[string]pocketReply{}, polled: map[string]int{}, closes: map[string]int{}}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req map[string]string
		if json.NewDecoder(r.Body).Decode(&req) != nil || r.URL.Path != "/api/pair" {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		m.mu.Lock()
		defer m.mu.Unlock()
		reply := pocketReply{}
		if req["action"] == "resume" {
			if req["slot"] == "close" {
				m.closes[req["id"]]++
				stored := m.replies[req["id"]]
				stored.Closed = req["box"]
				m.replies[req["id"]] = stored
			} else {
				m.polled[req["id"]]++
				reply = m.replies[req["id"]]
			}
		}
		_ = json.NewEncoder(w).Encode(reply)
	}))
	t.Cleanup(srv.Close)
	return srv, m
}

// set replaces the reply for the primary (T) mailbox.
func (m *trustMailbox) set(reply pocketReply) { m.setFor(m.id, reply) }
func (m *trustMailbox) setFor(id string, reply pocketReply) {
	m.mu.Lock()
	m.replies[id] = reply
	m.mu.Unlock()
}
func (m *trustMailbox) polls(id string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.polled[id]
}
func (m *trustMailbox) closeWrites(id string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.closes[id]
}

func TestTrustedModeTurnsSealedWakeIntoAttemptRoom(t *testing.T) {
	key := trustKeyBytes()
	trust := b64.EncodeToString(key)
	srv, mailbox := newTrustMailbox(t, key)
	// The phone seals a fresh room key with T, exactly like a recovery wake.
	phone := roomForKey(srv.URL, key)
	fresh := make([]byte, 32)
	for i := range fresh {
		fresh[i] = byte(200 - i)
	}
	wake, err := phone.seal("wake", b64.EncodeToString(fresh))
	if err != nil {
		t.Fatal(err)
	}
	mailbox.set(pocketReply{Box: wake})
	recovery := trustedRecovery(srv.URL, trust)
	if recovery == nil || recovery.room == nil {
		t.Fatal("no recovery mailbox")
	}
	if recovery.room.id != phone.id || recovery.room.origin != srv.URL {
		t.Fatal("trusted mailbox must be roomForKey(origin, T)")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	attempt, err := recovery.wait(ctx)
	if err != nil || attempt == nil {
		t.Fatalf("wake was not accepted: %v", err)
	}
	if want := roomForKey(srv.URL, fresh); attempt.id != want.id || attempt.origin != srv.URL {
		t.Fatal("attempt room is not derived from the freshly sealed key")
	}
	if attempt.id == recovery.room.id {
		t.Fatal("attempt room must differ from the trust mailbox")
	}
	if mailbox.polls(phone.id) < 1 {
		t.Fatal("the helper never polled the sha256(T) mailbox")
	}
	for id := range mailbox.polled {
		if id != phone.id {
			t.Fatalf("polled an unexpected mailbox %s", id)
		}
	}
}

func TestTrustedModeIgnoresForeignWakeAndClose(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	other := make([]byte, 32)
	other[0] = 9
	stranger := roomForKey(srv.URL, other)
	fresh := b64.EncodeToString(make([]byte, 32))
	foreignWake, _ := stranger.seal("wake", fresh)
	foreignClose, _ := stranger.seal("close", "end")
	real := roomForKey(srv.URL, key)
	wrongSlot, _ := real.seal("offer", fresh)
	notEnd, _ := real.seal("close", "later")
	badKey, _ := real.seal("wake", "not-a-key")
	for name, reply := range map[string]pocketReply{
		"wake sealed with another key":  {Box: foreignWake},
		"close sealed with another key": {Closed: foreignClose},
		"wrong slot":                    {Box: wrongSlot},
		"close that is not end":         {Closed: notEnd},
		"malformed fresh key":           {Box: badKey},
		"garbage":                       {Box: "!!", Closed: "!!"},
	} {
		mailbox.set(reply)
		recovery := trustedRecovery(srv.URL, b64.EncodeToString(key))
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		attempt, err := recovery.wait(ctx)
		cancel()
		if attempt != nil {
			t.Errorf("%s: produced an attempt room", name)
		}
		if errors.Is(err, errTrustRevoked) || errors.Is(err, errPhoneClosed) {
			t.Errorf("%s: treated as a revoke", name)
		}
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("%s: expected to keep waiting, got %v", name, err)
		}
	}
}

func TestTrustedCloseEndIsDistinctRevoke(t *testing.T) {
	key := trustKeyBytes()
	srv, mailbox := newTrustMailbox(t, key)
	phone := roomForKey(srv.URL, key)
	closed, _ := phone.seal("close", "end")
	mailbox.set(pocketReply{Closed: closed})
	recovery := trustedRecovery(srv.URL, b64.EncodeToString(key))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	attempt, err := recovery.wait(ctx)
	if attempt != nil || !errors.Is(err, errTrustRevoked) {
		t.Fatalf("forget did not revoke: %v", err)
	}
	if errors.Is(err, errPhoneClosed) || errors.Is(errTrustRevoked, errPhoneClosed) {
		t.Fatal("trust revoke must be distinguishable from an ordinary phone close")
	}
	// Close wins even when a wake is also waiting in the mailbox.
	wake, _ := phone.seal("wake", b64.EncodeToString(make([]byte, 32)))
	mailbox.set(pocketReply{Closed: closed, Box: wake})
	recovery = trustedRecovery(srv.URL, b64.EncodeToString(key))
	if attempt, err = recovery.wait(ctx); attempt != nil || !errors.Is(err, errTrustRevoked) {
		t.Fatal("close was ignored because a wake was present")
	}
}

func TestOrdinaryRecoveryCloseIsNotATrustRevoke(t *testing.T) {
	room, _ := newPocketRoom(true)
	closed, _ := room.seal("close", "end")
	r := &pocketRecovery{room: room}
	_, err := r.request(room, pocketReply{Closed: closed})
	if !errors.Is(err, errPhoneClosed) || errors.Is(err, errTrustRevoked) {
		t.Fatal("an ordinary recovery close must stay errPhoneClosed and never delete the trust key")
	}
}
