// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

// Acceptance tests for the mac-host track of "Pairing survives leaving the iPhone app + faster
// pairing" (items 5 and 6 of the spec).
//
// APIs required in Host/ (package main):
//
//	trimTURN(servers []webrtc.ICEServer) []webrtc.ICEServer
//	    From the servers the pairing service returned, keep at most one
//	    "turn:turn.cloudflare.com:3478?transport=udp" and one
//	    "turns:turn.cloudflare.com:443?transport=tcp" URL (first one wins across all servers).
//	    Every other turn/turns URL is dropped. Username and Credential stay with the kept URL.
//	    A server left with no URL is dropped. It never invents a URL. It does not run the allowlist:
//	    negotiate still checks every URL of the service reply against cloudflareICE BEFORE trimming,
//	    so a bad URL in a URL that would have been trimmed away still fails the pairing.
//	usableInterface(name string) bool
//	    The pion SetInterfaceFilter decision. false for bridge* and vmnet* (VM and bridge host
//	    candidates only add pairs); true for en*, lo*, and anything else not named here.
//	    utun (Tailscale) is the builder's call, justify it in a comment; it is not tested.
//	var gatherMaxWait = 1500 * time.Millisecond
//	    The longest negotiate waits for ICE gathering before it sends the offer (was a hard 4 s).
//	gatherEnough(counts map[string]int, wantRelay bool) bool
//	    counts is the candidate type tally of the gathered candidates (keys host, srflx, relay, prflx).
//	    true once there is at least one host and one srflx and, when wantRelay, at least one relay.
//	waitForGather(ctx context.Context, complete, enough <-chan struct{}, max time.Duration) (string, error)
//	    Returns "complete" when `complete` closes, "enough" when `enough` closes, "timeout" after
//	    max, whichever first. ctx cancelled returns ctx.Err().
//	negotiate traces exactly one line  gather wait <complete|enough|timeout> after <N>ms
//	    (replaces "gather wait done after" and "gather wait timed out after").

func TestTrimTURNKeepsOneUDPAndOneTLSURL(t *testing.T) {
	const (
		stun   = "stun:stun.cloudflare.com:3478"
		udp    = "turn:turn.cloudflare.com:3478?transport=udp"
		tls443 = "turns:turn.cloudflare.com:443?transport=tcp"
	)
	// The shape of the real reply: 2 servers, 8 URLs, all of them on the allowlist.
	servers := []webrtc.ICEServer{
		{URLs: []string{stun}},
		{URLs: []string{
			"turn:turn.cloudflare.com:3478?transport=tcp",
			"turn:turn.cloudflare.com:80?transport=tcp",
			udp,
			"turn:turn.cloudflare.com:80?transport=udp",
			"turns:turn.cloudflare.com:5349?transport=tcp",
			tls443,
			"turn:turn.cloudflare.com:5349?transport=udp",
		}, Username: "user-a", Credential: "cred-a"},
	}
	total := 0
	for _, s := range servers {
		for _, u := range s.URLs {
			total++
			if !cloudflareICE.MatchString(u) {
				t.Fatalf("test fixture url is not on the allowlist: %s", u)
			}
		}
	}
	if total != 8 {
		t.Fatalf("fixture has %d urls", total)
	}

	got := trimTURN(servers)
	var relays []string
	for _, s := range got {
		if len(s.URLs) == 0 {
			t.Errorf("a server with no URL was kept: %+v", s)
		}
		for _, u := range s.URLs {
			if strings.HasPrefix(u, "turn:") || strings.HasPrefix(u, "turns:") {
				relays = append(relays, u)
				if s.Username != "user-a" || s.Credential != "cred-a" {
					t.Errorf("credentials lost for %s: %+v", u, s)
				}
			}
		}
	}
	if len(relays) != 2 {
		t.Fatalf("want exactly two relay urls, got %v", relays)
	}
	if !contains(relays, udp) || !contains(relays, tls443) {
		t.Fatalf("want %s and %s, got %v", udp, tls443, relays)
	}
}

func TestTrimTURNEdges(t *testing.T) {
	const udp = "turn:turn.cloudflare.com:3478?transport=udp"
	const tls443 = "turns:turn.cloudflare.com:443?transport=tcp"
	relayURLs := func(servers []webrtc.ICEServer) []string {
		var out []string
		for _, s := range servers {
			for _, u := range s.URLs {
				if strings.HasPrefix(u, "turn:") || strings.HasPrefix(u, "turns:") {
					out = append(out, u)
				}
			}
		}
		return out
	}

	if got := trimTURN(nil); len(relayURLs(got)) != 0 {
		t.Errorf("nil input gave %v", got)
	}
	if got := trimTURN([]webrtc.ICEServer{}); len(relayURLs(got)) != 0 {
		t.Errorf("empty input gave %v", got)
	}

	// Duplicates across servers: still one of each, and the first server's credentials win.
	dup := []webrtc.ICEServer{
		{URLs: []string{udp, tls443}, Username: "first", Credential: "one"},
		{URLs: []string{udp, tls443}, Username: "second", Credential: "two"},
	}
	got := trimTURN(dup)
	if r := relayURLs(got); len(r) != 2 {
		t.Fatalf("duplicates not collapsed: %v", r)
	}
	for _, s := range got {
		if s.Username == "second" {
			t.Errorf("duplicate server kept: %+v", s)
		}
	}

	// Only the other transports: nothing is invented.
	other := []webrtc.ICEServer{{URLs: []string{
		"turn:turn.cloudflare.com:80?transport=tcp", "turns:turn.cloudflare.com:5349?transport=tcp"},
		Username: "u", Credential: "c"}}
	if r := relayURLs(trimTURN(other)); len(r) != 0 {
		t.Errorf("kept urls that are not udp 3478 or tls 443: %v", r)
	}

	// Only the UDP one present: only it is returned.
	onlyUDP := []webrtc.ICEServer{{URLs: []string{"turn:turn.cloudflare.com:80?transport=tcp", udp}, Username: "u", Credential: "c"}}
	if r := relayURLs(trimTURN(onlyUDP)); len(r) != 1 || r[0] != udp {
		t.Errorf("want only %s, got %v", udp, r)
	}

	// The input is not rewritten under the caller.
	in := []webrtc.ICEServer{{URLs: []string{udp, "turn:turn.cloudflare.com:80?transport=tcp", tls443}, Username: "u", Credential: "c"}}
	_ = trimTURN(in)
	if len(in[0].URLs) != 3 {
		t.Errorf("input was modified: %v", in[0].URLs)
	}
}

func contains(list []string, want string) bool {
	for _, s := range list {
		if s == want {
			return true
		}
	}
	return false
}

func TestUsableInterfaceSkipsBridgesAndVMs(t *testing.T) {
	for _, name := range []string{"bridge0", "bridge100", "bridge101", "vmnet1", "vmnet8", "vmnet16"} {
		if usableInterface(name) {
			t.Errorf("%s must be skipped", name)
		}
	}
	for _, name := range []string{"en0", "en1", "en5", "lo0", "lo"} {
		if !usableInterface(name) {
			t.Errorf("%s must stay usable", name)
		}
	}
}

func TestGatherEnough(t *testing.T) {
	cases := []struct {
		name  string
		have  map[string]int
		relay bool
		want  bool
	}{
		{"nothing", map[string]int{}, true, false},
		{"nil map", nil, false, false},
		{"host only", map[string]int{"host": 3}, false, false},
		{"host and srflx, relay wanted but missing", map[string]int{"host": 1, "srflx": 1}, true, false},
		{"host srflx relay, relay wanted", map[string]int{"host": 1, "srflx": 1, "relay": 1}, true, true},
		{"host and srflx, no relay wanted", map[string]int{"host": 2, "srflx": 1}, false, true},
		{"srflx and relay but no host", map[string]int{"srflx": 1, "relay": 1}, true, false},
		{"host and relay but no srflx", map[string]int{"host": 1, "relay": 2}, true, false},
		{"prflx never counts", map[string]int{"host": 1, "prflx": 4}, false, false},
	}
	for _, c := range cases {
		if got := gatherEnough(c.have, c.relay); got != c.want {
			t.Errorf("%s: got %v want %v", c.name, got, c.want)
		}
	}
}

func TestGatherWaitIsShort(t *testing.T) {
	if gatherMaxWait > 1500*time.Millisecond {
		t.Fatalf("gather wait %v is over 1.5 s", gatherMaxWait)
	}
	if gatherMaxWait < 500*time.Millisecond {
		t.Fatalf("gather wait %v is too short to see a srflx candidate", gatherMaxWait)
	}
}

func TestWaitForGather(t *testing.T) {
	never := make(chan struct{})
	closed := func() chan struct{} { c := make(chan struct{}); close(c); return c }
	ctx := context.Background()

	start := time.Now()
	if got, err := waitForGather(ctx, closed(), never, 5*time.Second); err != nil || got != "complete" {
		t.Errorf("complete: %q %v", got, err)
	}
	if got, err := waitForGather(ctx, never, closed(), 5*time.Second); err != nil || got != "enough" {
		t.Errorf("enough: %q %v", got, err)
	}
	if time.Since(start) > time.Second {
		t.Errorf("a ready gather waited %v", time.Since(start))
	}

	start = time.Now()
	got, err := waitForGather(ctx, never, never, 120*time.Millisecond)
	elapsed := time.Since(start)
	if err != nil || got != "timeout" {
		t.Errorf("timeout: %q %v", got, err)
	}
	if elapsed < 100*time.Millisecond || elapsed > time.Second {
		t.Errorf("timeout took %v, want about 120ms", elapsed)
	}

	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := waitForGather(cancelled, never, never, 5*time.Second); !errors.Is(err, context.Canceled) {
		t.Errorf("cancelled context: %v", err)
	}
}

var gatherLine = regexp.MustCompile(`(?m)^trace gather wait (complete|enough|timeout) after ([0-9]+)ms$`)

// pairOnce is the existing helper: a full pairing against a fake phone.
func TestNegotiateGatherIsBoundedAndTraced(t *testing.T) {
	old := gatherMaxWait
	gatherMaxWait = 300 * time.Millisecond
	t.Cleanup(func() { gatherMaxWait = old })
	srv, _ := newFakeSignal(t)
	out := pairOnce(t, srv.URL, keyFrom(31))
	m := gatherLine.FindAllStringSubmatch(out, -1)
	if len(m) != 1 {
		t.Fatalf("want exactly one gather wait line, got %d in:\n%s", len(m), out)
	}
	ms, _ := strconv.Atoi(m[0][2])
	if ms > 300+500 {
		t.Errorf("gather wait took %dms with a 300ms cap:\n%s", ms, out)
	}
	if strings.Contains(out, "timed out after") || strings.Contains(out, "wait done after") {
		t.Errorf("old trace wording is still there:\n%s", out)
	}
	assertTraceSafe(t, out)
}

// A signalling service that grants TURN and answers the turn request with `servers`, and
// otherwise behaves like the fake one.
func newTurnSignal(t *testing.T, servers []webrtc.ICEServer) (*httptest.Server, *fakeSignal) {
	inner, f := newFakeSignal(t)
	outer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var req map[string]string
		_ = json.Unmarshal(body, &req)
		switch req["action"] {
		case "create":
			_ = json.NewEncoder(w).Encode(pocketReply{Turn: true})
			return
		case "turn":
			_ = json.NewEncoder(w).Encode(pocketReply{ICEServers: servers})
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
		inner.Config.Handler.ServeHTTP(w, r)
	}))
	t.Cleanup(outer.Close)
	return outer, f
}

// The offer the phone reads carries the trimmed list, not the 8 URLs the service returned.
func TestOfferCarriesTrimmedTURN(t *testing.T) {
	const udp = "turn:turn.cloudflare.com:3478?transport=udp"
	const tls443 = "turns:turn.cloudflare.com:443?transport=tcp"
	servers := []webrtc.ICEServer{
		{URLs: []string{"stun:stun.cloudflare.com:3478"}},
		{URLs: []string{
			"turn:turn.cloudflare.com:3478?transport=tcp", "turn:turn.cloudflare.com:80?transport=tcp",
			udp, "turn:turn.cloudflare.com:80?transport=udp", "turns:turn.cloudflare.com:5349?transport=tcp",
			tls443, "turn:turn.cloudflare.com:5349?transport=udp",
		}, Username: "user-a", Credential: "cred-a"},
	}
	key := keyFrom(32)
	outer, f := newTurnSignal(t, servers)
	out := pairOnce(t, outer.URL, key)
	if !strings.Contains(out, "trace turn servers=") {
		t.Errorf("turn summary not traced:\n%s", out)
	}
	room := roomForKey(outer.URL, key)
	f.mu.Lock()
	box := f.slots[room.id]["offer"]
	f.mu.Unlock()
	if box == "" {
		t.Fatal("no offer was sent")
	}
	var offer struct {
		IceServers []webrtc.ICEServer `json:"iceServers"`
	}
	if err := room.open("offer", box, &offer); err != nil {
		t.Fatal(err)
	}
	var relays []string
	for _, s := range offer.IceServers {
		for _, u := range s.URLs {
			if strings.HasPrefix(u, "turn:") || strings.HasPrefix(u, "turns:") {
				relays = append(relays, u)
			}
		}
	}
	if len(relays) != 2 || !contains(relays, udp) || !contains(relays, tls443) {
		t.Fatalf("offer relay urls %v, want [%s %s]", relays, udp, tls443)
	}
	assertTraceSafe(t, out)
}

// The allowlist still runs on the whole reply, including URLs the trim would have dropped.
func TestTURNAllowlistStillEnforcedWhenTrimming(t *testing.T) {
	for name, url := range map[string]string{
		"other host, would be trimmed":   "turn:evil.example.com:3478?transport=tcp",
		"other port, would be trimmed":   "turn:turn.cloudflare.com:9999?transport=udp",
		"wrong scheme, would be trimmed": "http://turn.cloudflare.com:3478",
	} {
		t.Run(name, func(t *testing.T) {
			key := keyFrom(33)
			outer, _ := newTurnSignal(t, []webrtc.ICEServer{
				{URLs: []string{"turn:turn.cloudflare.com:3478?transport=udp", "turns:turn.cloudflare.com:443?transport=tcp", url},
					Username: "u", Credential: "c"},
			})
			sink := captureTrace(t)
			room := roomForKey(outer.URL, key)
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			startFakePhone(t, ctx, outer.URL, key, time.Now())
			_, err := room.negotiate(ctx, "", func(*webrtc.PeerConnection) error { return nil }, false)
			if !errors.Is(err, pairingFailed) {
				t.Fatalf("a URL outside the allowlist must fail the pairing, got %v", err)
			}
			if !strings.Contains(sink.String(), "trace turn rejected") {
				t.Errorf("rejection not traced:\n%s", sink.String())
			}
		})
	}
}
