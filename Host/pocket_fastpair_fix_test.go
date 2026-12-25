// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

func TestGatherEnoughRelayOnly(t *testing.T) {
	cases := []struct {
		name string
		have map[string]int
		want bool
	}{
		{"nothing", nil, false},
		{"host and srflx only", map[string]int{"host": 1, "srflx": 1}, false},
		{"one relay is enough", map[string]int{"relay": 1}, true},
	}
	for _, c := range cases {
		if got := gatherEnoughFor(c.have, true, true); got != c.want {
			t.Errorf("relay-only %s: got %v want %v", c.name, got, c.want)
		}
	}
	// The normal policy is unchanged.
	if gatherEnoughFor(map[string]int{"relay": 1}, true, false) {
		t.Error("a lone relay candidate is not enough under the normal policy")
	}
	if !gatherEnoughFor(map[string]int{"host": 1, "srflx": 1}, false, false) {
		t.Error("host and srflx are enough without TURN")
	}
}

func TestGatherTallySignalsOnceUnderConcurrency(t *testing.T) {
	tally := newGatherTally(true, false)
	select {
	case <-tally.enough:
		t.Fatal("enough before any candidate")
	default:
	}
	var wg sync.WaitGroup
	for i := 0; i < 64; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			// A second close of the channel would panic.
			tally.add([]string{"host", "srflx", "relay"}[i%3])
		}(i)
	}
	wg.Wait()
	select {
	case <-tally.enough:
	default:
		t.Fatal("enough never signalled")
	}
	tally.add("relay") // already signalled: must not panic

	relayOnly := newGatherTally(true, true)
	relayOnly.add("host")
	relayOnly.add("srflx")
	select {
	case <-relayOnly.enough:
		t.Fatal("relay-only tally signalled without a relay candidate")
	default:
	}
	relayOnly.add("relay")
	select {
	case <-relayOnly.enough:
	default:
		t.Fatal("relay-only tally did not signal on a relay candidate")
	}
}

func TestAwaitGatherTracesEnough(t *testing.T) {
	sink := captureTrace(t)
	tally := newGatherTally(false, false)
	tally.add("host")
	tally.add("srflx")
	if err := awaitGather(context.Background(), make(chan struct{}), tally, 5*time.Second); err != nil {
		t.Fatal(err)
	}
	line := regexp.MustCompile(`(?m)^trace gather wait enough after [0-9]+ms$`)
	if got := line.FindAllString(sink.String(), -1); len(got) != 1 {
		t.Fatalf("want one `gather wait enough` line, got:\n%s", sink.String())
	}
	assertTraceSafe(t, sink.String())

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := awaitGather(ctx, make(chan struct{}), newGatherTally(false, false), 5*time.Second); !errors.Is(err, context.Canceled) {
		t.Errorf("cancelled: %v", err)
	}
}

func TestValidateTURNReply(t *testing.T) {
	ok := webrtc.ICEServer{URLs: []string{"turn:turn.cloudflare.com:3478?transport=udp"}, Username: "u", Credential: "c"}
	sink := captureTrace(t)
	n, err := validateTURNReply([]webrtc.ICEServer{ok})
	if err != nil || n != 1 {
		t.Fatalf("good reply: %d %v", n, err)
	}
	bad := webrtc.ICEServer{URLs: []string{"turn:evil.example:3478"}, Username: "u", Credential: "c"}
	if _, err := validateTURNReply([]webrtc.ICEServer{ok, bad}); !errors.Is(err, pairingFailed) {
		t.Fatalf("one bad url must fail the reply, got %v", err)
	}
	if !strings.Contains(sink.String(), "trace turn rejected") {
		t.Errorf("rejection not traced:\n%s", sink.String())
	}
	assertTraceSafe(t, sink.String())
}

// negotiate end to end: one allowed URL plus one on another host fails the pairing.
func TestNegotiateRejectsReplyWithOneBadURL(t *testing.T) {
	key := keyFrom(41)
	outer, _ := newTurnSignal(t, []webrtc.ICEServer{
		{URLs: []string{"turn:turn.cloudflare.com:3478?transport=udp"}, Username: "u", Credential: "c"},
		{URLs: []string{"turn:evil.example:3478"}, Username: "u", Credential: "c"},
	})
	sink := captureTrace(t)
	room := roomForKey(outer.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	startFakePhone(t, ctx, outer.URL, key, time.Now())
	_, err := room.negotiate(ctx, "", func(*webrtc.PeerConnection) error { return nil }, false)
	if !errors.Is(err, pairingFailed) {
		t.Fatalf("want pairingFailed, got %v", err)
	}
	if !strings.Contains(sink.String(), "trace turn rejected") {
		t.Errorf("rejection not traced:\n%s", sink.String())
	}
}

// A relay-only attempt needs a relay URL. A reply with only STUN servers fails cleanly.
func TestForceTURNNeedsARelayURL(t *testing.T) {
	key := keyFrom(42)
	outer, f := newTurnSignal(t, []webrtc.ICEServer{{URLs: []string{"stun:stun.cloudflare.com:3478"}}})
	captureTrace(t)
	room := roomForKey(outer.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	startFakePhone(t, ctx, outer.URL, key, time.Now())
	_, err := room.negotiate(ctx, "", func(*webrtc.PeerConnection) error { return nil }, true)
	if !errors.Is(err, pairingFailed) {
		t.Fatalf("a STUN-only reply under force-TURN must fail with pairingFailed, got %v", err)
	}
	// It must fail at the guard, before any offer reaches the phone.
	f.mu.Lock()
	offer := f.slots[room.id]["offer"]
	f.mu.Unlock()
	if offer != "" {
		t.Error("an offer was sent although no relay URL was available")
	}
}

func TestAbandonedWakeLeavesTimeForNextPhone(t *testing.T) {
	server, _ := newFakeSignal(t)
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	room := roomForKey(server.URL, keyFrom(43))
	start := time.Now()
	_, err := room.negotiate(ctx, "", func(*webrtc.PeerConnection) error {
		t.Fatal("no phone sent hello")
		return nil
	}, false)
	if elapsed := time.Since(start); !errors.Is(err, pairingFailed) || elapsed < 8*time.Second || elapsed > 13*time.Second {
		t.Fatalf("empty reconnect room took %v, error %v", elapsed, err)
	}
	if out := pairOnce(t, server.URL, keyFrom(44)); !strings.Contains(out, "trace negotiated after") {
		t.Fatal("subsequent phone did not negotiate")
	}
}
