// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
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
	if len(replies) != 3 || replies[0] != "PH1:ready" || replies[1] != "PH1:skydive:idle" ||
		!strings.HasPrefix(replies[2], "PH1:challenge:") || len(events) != 1 {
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
	p.setPrivateShared(mainDisplay, 10, 0, true)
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
	target, revision, _ := p.target()
	if target != 20 || replies[len(replies)-1] != "PH1:virtual:on" {
		t.Fatal("grant picked wrong secondary")
	}

	p.command("request control", now.Add(2*time.Second))
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", p.id))
	// A superseded frame, a fallback without any actual secondary, and Both
	// must never be treated as a displayed solo monitor.
	for _, stub := range []struct {
		mode   displayMode
		actual uint32
		target uint64
	}{
		{secondDisplay, 10, 0}, {secondDisplay, 0, revision}, {bothDisplays, 20, revision},
	} {
		before := len(events)
		p.setPrivateShared(stub.mode, stub.actual, stub.target, true)
		p.command("tap 1 1 2", now.Add(3*time.Second))
		if len(events) != before {
			t.Fatal("inactive or combined display accepted a pointer")
		}
	}
	p.setPrivateShared(secondDisplay, 20, revision, true)
	p.command("scroll 1 1 2 -5", now.Add(4*time.Second))
	if events[len(events)-1] != fmt.Sprintf("ph-pointer %d scroll 20 1 2 -5", p.id) {
		t.Fatal(events)
	}
	p.end()
	p.hello()
	if target, revision, _ := p.target(); target != 0 || revision != 0 || len(p.shared) != 0 {
		t.Fatal("old display scope crossed sessions")
	}
	p.command("request control", now.Add(5*time.Second))
	acceptPairhopDecision(fmt.Sprintf("ph-decision %d control 1", oldID))
	if oldID == p.id || p.control {
		t.Fatal("stale grant crossed sessions")
	}
}

func TestPairhopAlternatingSoloFramesRetainBothControlTargets(t *testing.T) {
	p := newPairhop(true, false, func(string) {})
	var pointer string
	p.event = func(name string, value any) {
		if name == "ph-pointer" {
			pointer = value.(string)
		}
	}
	activeSecond := true
	p.activeDisplay = func(id uint32) bool { return id == 10 || (id == 20 && activeSecond) }
	p.hello()
	defer p.end()
	now := time.Now()
	checkTap := func(index int, id uint32) {
		t.Helper()
		pointer = ""
		now = now.Add(time.Second)
		p.command(fmt.Sprintf("tap %d 1 2", index), now)
		want := ""
		if id != 0 {
			want = fmt.Sprintf("%d tap %d 1 2", p.id, id)
		}
		if pointer != want {
			t.Fatalf("tap on %d emitted %q, want %q", index, pointer, want)
		}
	}
	p.command("request second", now)
	p.decision(p.id, "second", true, 20)
	_, revision, _ := p.target()
	now = now.Add(time.Second)
	p.command("request control", now)
	p.decision(p.id, "control", true, 0)

	p.setPrivateShared(secondDisplay, 20, revision, true)
	checkTap(0, 0) // A secondary frame never creates a main target.
	p.setPrivateShared(mainDisplay, 10, revision, true)
	checkTap(1, 20)
	p.setPrivateShared(secondDisplay, 20, revision, true)
	checkTap(0, 10)
	checkTap(1, 20)
	activeSecond = false
	p.setPrivateShared(mainDisplay, 10, revision, true)
	activeSecond = true
	checkTap(1, 0) // An inactive display must be fetched again after it returns.
	checkTap(0, 10)
	for _, frame := range []struct {
		mode     displayMode
		actual   uint32
		revision uint64
	}{
		{secondDisplay, 0, revision},  // Fallback.
		{secondDisplay, 20, 0},        // Superseded grant.
		{secondDisplay, 10, revision}, // Capture differs from the approved display.
		{bothDisplays, 20, revision},  // Combined comparison view.
	} {
		p.setPrivateShared(mainDisplay, 10, revision, true)
		p.setPrivateShared(frame.mode, frame.actual, frame.revision, true)
		checkTap(0, 0)
		checkTap(1, 0)
	}
	p.decision(p.id, "second", false, 0)
	_, legacyRevision, _ := p.target()
	legacySecond := uint32(20)
	p.legacySecondDisplay = func() uint32 { return legacySecond }
	p.setPrivateShared(secondDisplay, 20, legacyRevision, true)
	checkTap(1, 20)
	p.setPrivateShared(mainDisplay, 10, legacyRevision, true)
	checkTap(1, 20)
	checkTap(0, 10)
	legacySecond = 30
	checkTap(1, 0) // The old display can still be active if it is no longer selected.
	legacySecond = 20
	checkTap(1, 0) // A fresh solo frame is required after the change.
	checkTap(0, 10)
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
				replies = append(replies[:1], replies[3:]...)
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
	replies = append(replies[:1], replies[3:]...)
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

func TestPairhopDeviceProofIsPrivateFreshAndSeparateFromConsent(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	public, err := key.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	fingerprint := sha256.Sum256(public)
	var replies, devices []string
	reply := func(s string) { replies = append(replies, s) }
	event := func(name string, value any) {
		if name == "ph-device" {
			devices = append(devices, value.(string))
		}
	}
	p := newPairhop(true, true, reply)
	p.event = event
	defer p.end()
	challenge := func() string {
		t.Helper()
		p.hello()
		got, ok := strings.CutPrefix(replies[len(replies)-1], "PH1:challenge:")
		bytes, err := b64.DecodeString(got)
		if !ok || err != nil || len(bytes) != 32 {
			t.Fatal("missing or invalid challenge")
		}
		return got
	}
	proof := func(challenge string) string {
		t.Helper()
		digest := sha256.Sum256([]byte("Pairhop control v1:" + challenge))
		signature, err := ecdsa.SignASN1(rand.Reader, key, digest[:])
		if err != nil {
			t.Fatal(err)
		}
		line := "proof " + b64.EncodeToString(public) + " " + b64.EncodeToString(signature)
		if !valid(Event{Op: "pairhop", Text: line}) || valid(Event{Op: "pairhop", Text: strings.Repeat("x", len(line))}) {
			t.Fatal("incorrect proof command limit")
		}
		return line
	}
	now := time.Now()
	first := challenge()
	firstProof := proof(first)
	p.command(firstProof, now)
	p.command(firstProof, now)
	want := fmt.Sprintf("%d %x", p.id, fingerprint)
	if !slices.Equal(devices, []string{want}) || p.pending != "" || p.control {
		t.Fatal("proof must report the fingerprint once without granting control")
	}
	p.command("request control", now)
	if p.pending != "control" || p.control {
		t.Fatal("proof did not keep consent mechanism")
	}
	p.end()
	second := challenge()
	if second == first {
		t.Fatal("challenge repeated across sessions")
	}
	p.command(firstProof, now)
	p.command(proof(second), now)
	if len(devices) != 1 {
		t.Fatal("replayed proof authenticated or a failed verification was reusable")
	}
	p.end()
	p.command(proof(second), now)
	p.command(proof(challenge()), now)
	if len(devices) != 2 || devices[1] != fmt.Sprintf("%d %x", p.id, fingerprint) {
		t.Fatal("same device did not authenticate against a new challenge")
	}
	publicSession := newPairhop(false, true, reply)
	publicSession.event = event
	publicSession.hello()
	defer publicSession.end()
	publicSession.command(firstProof, now)
	if replies[len(replies)-1] != "PH1:ready" || len(devices) != 2 {
		t.Fatal("WebRTC exposed private device proof")
	}
}

func TestPairhopSkydiveStatusIsPrivateAndSessionScoped(t *testing.T) {
	var replies []string
	p := newPairhop(true, false, func(s string) { replies = append(replies, s) })
	p.event = func(string, any) {}
	p.hello()
	oldID := p.id
	p.command(fmt.Sprintf("ph-skydive %d listening", oldID), time.Now())
	if len(replies) != 3 || replies[1] != "PH1:skydive:idle" {
		t.Fatalf("viewer status injection or missing initial status: %v", replies)
	}
	for _, state := range []string{"starting", "starting", "bogus", "listening", "unconfirmed", "idle"} {
		acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive %d %s", oldID, state))
	}
	expected := []string{"PH1:skydive:starting", "PH1:skydive:listening", "PH1:skydive:unconfirmed", "PH1:skydive:idle"}
	if !slices.Equal(replies[3:], expected) {
		t.Fatalf("unexpected statuses: %v", replies)
	}
	p.end()
	p.hello()
	defer p.end()
	newCount := len(replies)
	acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive %d listening", oldID))
	acceptPairhopSkydiveStatus(fmt.Sprintf("ph-skydive 0%d listening", p.id))
	if len(replies) != newCount || replies[newCount-2] != "PH1:skydive:idle" {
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
