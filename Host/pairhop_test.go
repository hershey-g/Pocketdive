// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"fmt"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestPairhopStrictPointerParsing(t *testing.T) {
	for _, text := range []string{
		"tap 0 0 10000", "drag 1 1 2 3 4", "scroll 15 0 0 -10", "scroll 0 999 990 10",
	} {
		if _, ok := parsePairhopPointer(fieldsPairhop(text)); !ok {
			t.Errorf("rejected %q", text)
		}
	}
	for _, text := range []string{
		"tap 0 10001 1", "tap -1 0 0", "tap 0 0001 1", "tap 0 1.5 1", "tap 0 1 1 ${not-data}",
		"tap 0 1 1\nrequest control", "tap 0 1\t1", "tap  0 1 1", "tap 16 1 1",
		"drag 0 1 2 3", "scroll 0 1 2 +1", "scroll 0 1 2 -11", "scroll 0 1 2 0", "click 0 1 2",
	} {
		if _, ok := parsePairhopPointer(fieldsPairhop(text)); ok {
			t.Errorf("accepted %q", text)
		}
	}
}

func TestPairhopOptInConsentAndDisplayScope(t *testing.T) {
	now := time.Now()
	var replies, events []string
	p := newPairhop(true, false, func(s string) { replies = append(replies, s) })
	p.event = func(event string, value any) { events = append(events, fmt.Sprintf("%s %v", event, value)) }
	p.activeDisplay = func(id uint32) bool { return id == 10 || id == 20 }
	defer p.end()
	p.command("request control", now)
	if len(replies)+len(events) != 0 {
		t.Fatal("legacy session got a reply")
	}
	p.hello()
	p.hello()
	if !slices.Equal(replies, []string{"PH1:ready", "PH1:skydive:idle"}) || len(events) != 1 {
		t.Fatal("hello should run once")
	}
	oldID := p.id
	p.command("tap 0 1 2", now)
	if len(events) != 1 {
		t.Fatal("pointer without grant")
	}
	p.command("request control", now)
	if !acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", p.id)) || replies[len(replies)-1] != "PH1:control:on" {
		t.Fatal("active local grant was not delivered")
	}
	p.command("tap 0 1 2", now)
	if len(events) != 2 {
		t.Fatal("pointer before a displayed frame")
	}
	p.setPrivateShared(false, 0, 10, 0)
	p.command("tap 1 1 2", now)
	p.command("tap 0 1 2", now)
	p.command("tap 0 1 2", now.Add(time.Millisecond))
	if len(events) != 3 || events[2] != fmt.Sprintf("ph-pointer %d tap 10 1 2", p.id) {
		t.Fatal(events)
	}

	p.command("request virtual", now.Add(time.Second))
	if p.control || p.pending != "virtual" || replies[len(replies)-1] != "PH1:control:off" ||
		!strings.HasPrefix(events[len(events)-2], "ph-release") || !strings.HasSuffix(events[len(events)-1], " virtual") {
		t.Fatal("virtual prompt received before revoking control")
	}
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d virtual 1 20", p.id))
	target, _ := p.target()
	if target != 20 || replies[len(replies)-1] != "PH1:virtual:on" {
		t.Fatal("grant picked wrong secondary")
	}

	p.command("request control", now.Add(2*time.Second))
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", p.id))
	// A superseded frame, a fallback without any actual secondary, and Both
	// must never be treated as a displayed solo monitor.
	for _, stub := range []struct {
		both   bool
		actual uint32
		target uint64
	}{
		{false, 10, 0}, {false, 0, 20}, {true, 20, 20},
	} {
		before := len(events)
		p.setPrivateShared(stub.both, 1, stub.actual, stub.target)
		p.command("tap 1 1 2", now.Add(3*time.Second))
		if len(events) != before {
			t.Fatal("inactive or combined display accepted a pointer")
		}
	}
	p.setPrivateShared(false, 1, 20, 20)
	p.command("scroll 1 1 2 -5", now.Add(4*time.Second))
	if events[len(events)-1] != fmt.Sprintf("ph-pointer %d scroll 20 1 2 -5", p.id) {
		t.Fatal(events)
	}
	p.end()
	p.hello()
	if target, _ := p.target(); target != 0 || len(p.shared) != 0 {
		t.Fatal("old display scope crossed sessions")
	}
	p.command("request control", now.Add(5*time.Second))
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", oldID))
	if oldID == p.id || p.control {
		t.Fatal("stale grant crossed sessions")
	}
}

func TestPairhopDemoAndWebRTCUseScopedCommands(t *testing.T) {
	var events []string
	p := newPairhop(false, true, func(string) {})
	p.event = func(event string, _ any) { events = append(events, event) }
	p.hello()
	defer p.end()
	now := time.Now()
	p.command("request second", now)
	p.command("request virtual", now)
	if len(events) != 1 {
		t.Fatal("WebRTC exposed private display grants")
	}
	p.command("request control", now)
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", p.id))
	p.markShared(0, 1)
	p.command("tap 0 0 0", now)
	if !p.control || slices.Contains(events, "ph-pointer") {
		t.Fatal("demo did not negotiate safely")
	}
	plain := string(welcomeInfo(1, false, false, false, "", ""))
	updated := string(welcomeInfoNamed(1, false, false, false, "", "", "", true))
	if strings.Contains(plain, "pairhop") || !strings.Contains(updated, `"pairhop":1`) || runtime.GOOS == "windows" && pairhopSupported() {
		t.Fatal("bad capability advertisement")
	}
}

func TestPairhopExplicitReleaseAcknowledgesBothTransports(t *testing.T) {
	for _, transport := range []struct {
		name    string
		private bool
	}{{"R1", true}, {"WebRTC", false}} {
		t.Run(transport.name, func(t *testing.T) {
			var replies, events []string
			p := newPairhop(transport.private, true, func(s string) { replies = append(replies, s) })
			p.event = func(event string, _ any) { events = append(events, event) }
			now := time.Now()
			p.command("release control", now)
			if len(replies)+len(events) != 0 {
				t.Fatal("release acknowledged without an opted-in session")
			}
			p.hello()
			defer p.end()
			if transport.private {
				replies = append(replies[:1], replies[2:]...)
			}
			p.command("release control", now)
			p.command("request control", now)
			p.command("release control", now)
			p.decision(p.id, "control", true, 0)
			p.command("request control", now.Add(time.Second))
			p.decision(p.id, "control", false, 0)
			p.command("release control", now.Add(time.Second))
			p.command("request control", now.Add(2*time.Second))
			p.decision(p.id, "control", true, 0)
			p.command("release control", now.Add(2*time.Second))
			if p.control || p.pending != "" {
				t.Fatal("release left control active or pending")
			}
			wantReplies := []string{
				"PH1:ready", "PH1:control:off", "PH1:control:off", "PH1:control:off",
				"PH1:control:off", "PH1:control:on", "PH1:control:off",
			}
			wantEvents := []string{"ph-start", "ph-request", "ph-release", "ph-request", "ph-request", "ph-release"}
			if !slices.Equal(replies, wantReplies) || !slices.Equal(events, wantEvents) {
				t.Fatalf("replies %q, events %q", replies, events)
			}
		})
	}
}

func TestPairhopRejectsBusyAndThrottledRequests(t *testing.T) {
	now := time.Now()
	var replies, requests []string
	p := newPairhop(true, true, func(s string) { replies = append(replies, s) })
	p.event = func(event string, value any) {
		if event == "ph-request" {
			requests = append(requests, value.(string))
		}
	}
	p.hello()
	defer p.end()
	replies = append(replies[:1], replies[2:]...)
	p.command("request control", now)
	p.command("request control", now.Add(100*time.Millisecond))
	p.command("request virtual", now.Add(200*time.Millisecond))
	p.command("release control", now.Add(300*time.Millisecond))
	p.command("request control", now.Add(400*time.Millisecond))
	p.command("request second", now.Add(500*time.Millisecond))
	p.command("request second", now.Add(time.Second))
	want := []string{"PH1:ready", "PH1:virtual:off", "PH1:control:off", "PH1:control:off", "PH1:second:off"}
	if !slices.Equal(replies, want) {
		t.Errorf("replies = %q, want %q", replies, want)
	}
	if len(requests) != 2 || !strings.HasSuffix(requests[0], " control") ||
		!strings.HasSuffix(requests[1], " second") || p.pending != "second" {
		t.Fatalf("requests = %q, pending = %q", requests, p.pending)
	}
}

func TestPairhopSkydiveStatusIsPrivateAndSessionScoped(t *testing.T) {
	var replies []string
	p := newPairhop(true, false, func(s string) { replies = append(replies, s) })
	p.event = func(string, any) {}
	p.hello()
	oldID := p.id
	p.command(fmt.Sprintf("ph-skydive %d listening", oldID), time.Now())
	if len(replies) != 2 || replies[1] != "PH1:skydive:idle" {
		t.Fatalf("viewer status injection or missing initial status: %v", replies)
	}
	for _, state := range []string{"starting", "starting", "bogus", "listening", "unconfirmed", "idle"} {
		acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive %d %s", oldID, state))
	}
	expected := []string{"PH1:skydive:starting", "PH1:skydive:listening", "PH1:skydive:unconfirmed", "PH1:skydive:idle"}
	if !slices.Equal(replies[2:], expected) {
		t.Fatalf("unexpected statuses: %v", replies)
	}
	p.end()
	p.hello()
	defer p.end()
	newCount := len(replies)
	acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive %d listening", oldID))
	acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive 0%d listening", p.id))
	if len(replies) != newCount || replies[newCount-1] != "PH1:skydive:idle" {
		t.Fatalf("new session got old or invalid status: %v", replies)
	}

	viewer := newPairhop(false, false, func(s string) { replies = append(replies, s) })
	viewer.event = func(string, any) {}
	viewer.hello()
	defer viewer.end()
	acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive %d listening", viewer.id))
	if len(replies) != newCount+1 || replies[newCount] != "PH1:ready" {
		t.Fatalf("non-private session got Skydive status: %v", replies)
	}
}

func TestPairhopMoveScopeAndIndependentLimit(t *testing.T) {
	for _, text := range []string{"move 0 0 10000", "move 15 10000 0"} {
		if _, ok := parsePairhopPointer(fieldsPairhop(text)); !ok {
			t.Errorf("rejected %q", text)
		}
	}
	for _, text := range []string{
		"move 0 1", "move 0 1 2 3", "move 16 1 1", "move 0 10001 1", "move 0 1 -1", "move 0 01 1",
	} {
		if _, ok := parsePairhopPointer(fieldsPairhop(text)); ok {
			t.Errorf("accepted %q", text)
		}
	}

	var events []string
	active := true
	p := newPairhop(false, false, func(string) {})
	p.event = func(event string, value any) {
		if event == "ph-pointer" {
			events = append(events, value.(string))
		}
	}
	p.activeDisplay = func(uint32) bool { return active }
	p.hello()
	defer p.end()
	now := time.Now()
	none := func(label, command string) {
		t.Helper()
		now = now.Add(time.Second)
		before := len(events)
		p.command(command, now)
		if len(events) != before {
			t.Fatal("move accepted " + label)
		}
	}
	grant := func() {
		now = now.Add(time.Second)
		p.command("request control", now)
		p.decision(p.id, "control", true, 0)
	}

	p.markShared(0, 10)
	none("without a grant", "move 0 1 2")
	grant()
	none("on an unshared display", "move 1 1 2")
	active = false
	none("on an inactive display", "move 0 1 2")
	active = true
	p.demo = true
	none("in demo", "move 0 1 2")
	p.demo = false

	now = now.Add(time.Second)
	for range 100 {
		now = now.Add(time.Millisecond)
		p.command("move 0 1 2", now)
	}
	if len(events) != 3 || events[0] != fmt.Sprintf("%d move 10 1 2", p.id) {
		t.Fatalf("moves not limited: %q", events)
	}
	events = nil
	p.command("tap 0 3 4", now)
	p.command("tap 0 3 4", now.Add(time.Millisecond))
	now = now.Add(50 * time.Millisecond)
	p.command("tap 0 5 6", now)
	p.command("move 0 7 8", now)
	want := []string{
		fmt.Sprintf("%d tap 10 3 4", p.id), fmt.Sprintf("%d tap 10 5 6", p.id), fmt.Sprintf("%d move 10 7 8", p.id),
	}
	if !slices.Equal(events, want) {
		t.Fatalf("limits are not independent: %q", events)
	}

	p.command("release control", now)
	none("after release", "move 0 1 2")
	grant()
	p.end()
	none("after the session ended", "move 0 1 2")
	p.hello()
	p.markShared(0, 10)
	none("in a new session without a grant", "move 0 1 2")

	// A granted private R1 session can tap but never move.
	p.end()
	p.private = true
	p.hello()
	p.markShared(0, 10)
	grant()
	none("on private R1", "move 0 1 2")
	events = nil
	p.command("tap 0 3 4", now)
	if len(events) != 1 {
		t.Fatalf("private tap lost: %q", events)
	}
}
