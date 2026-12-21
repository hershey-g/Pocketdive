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
	"strings"
	"testing"
	"time"
)

func TestCandidateCounts(t *testing.T) {
	sdp := "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n" +
		"a=candidate:1 1 udp 2130706431 192.0.2.10 50000 typ host\r\n" +
		"a=candidate:2 1 udp 2130706431 2001:db8::5 50001 typ host\r\n" +
		"a=candidate:3 1 udp 1694498815 198.51.100.7 50002 typ srflx raddr 0.0.0.0 rport 0\r\n" +
		"a=candidate:4 1 udp 41885439 203.0.113.9 50003 typ relay raddr 0.0.0.0 rport 0\r\n" +
		"a=candidate:5 1 udp 1 203.0.113.10 50004 typ prflx\r\n" +
		"a=candidate:6 1 udp 1 203.0.113.10 50004 typ weird\r\n" +
		"a=ice-ufrag:abcd\r\n"
	got := candidateCounts(sdp)
	if got["host"] != 2 || got["srflx"] != 1 || got["relay"] != 1 || got["prflx"] != 1 || len(got) != 4 {
		t.Fatalf("counts %v", got)
	}
}

var (
	traceIPv4  = regexp.MustCompile(`[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}`)
	traceIPv6  = regexp.MustCompile(`(?i)[0-9a-f]{0,4}:[0-9a-f]{0,4}:[0-9a-f:]*`)
	traceDigit = regexp.MustCompile(`(?:^|[^0-9])[0-9]{6,}`)
)

// assertTraceSafe: every line is short, carries no address and no long digit run.
func assertTraceSafe(t *testing.T, out string) {
	t.Helper()
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		if len(line) > 200 {
			t.Errorf("trace line over 200 bytes: %q", line)
		}
		if traceIPv4.MatchString(line) || traceIPv6.MatchString(line) {
			t.Errorf("trace line has an address: %q", line)
		}
		if traceDigit.MatchString(line) {
			t.Errorf("trace line has a 6+ digit run: %q", line)
		}
		for _, bad := range []string{"ufrag", "pwd", "a=candidate", "credential", "username", "password"} {
			if strings.Contains(strings.ToLower(line), bad) {
				t.Errorf("trace line mentions %s: %q", bad, line)
			}
		}
	}
}

// pairOnce runs one full pairing against a fake phone and returns the trace.
func pairOnce(t *testing.T, srvURL string, key []byte) string {
	setDurations(t, 20*time.Second, 10*time.Second, 3*time.Second)
	sink := captureTrace(t)
	room := roomForKey(srvURL, key)
	qr := srvURL + "/#pocket=" + b64.EncodeToString(key)
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	phone := startFakePhone(t, ctx, srvURL, key, time.Now())
	approvals := make(chan string)
	result := make(chan error, 1)
	go func() {
		result <- connectPocket(ctx, room, qr, "resume", approvals, func(context.Context) error { return errTestDone },
			func() {}, false, true, []uint32{1}, &pocketVoice{}, nil, nil)
	}()
	code := phone.verifyCode(t, ctx)
	select {
	case approvals <- code:
	case <-time.After(5 * time.Second):
		t.Fatal("verify step never took the digits")
	}
	select {
	case err := <-result:
		if !errors.Is(err, errTestDone) {
			t.Fatalf("pairing: %v", err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("connectPocket never returned")
	}
	return sink.String()
}

func TestNegotiateTracesCandidatesAndICE(t *testing.T) {
	key := keyFrom(21)
	srv, _ := newFakeSignal(t)
	out := pairOnce(t, srv.URL, key)
	for _, want := range []string{
		"trace turn not granted\n",
		"trace candidates local host=",
		" remote host=",
		"trace ice gathering gathering\n",
		"trace gather wait ",
		"trace ice checking\n",
		"trace ice connected\n",
		"trace pc connected\n",
		"trace selected local=host remote=host proto=udp\n",
		"trace dtls connected\n",
		"trace channel open pocketdive\n",
		"trace channel open pictures\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("trace is missing %q in:\n%s", want, out)
		}
	}
	// The loopback candidates must have been counted, not just printed as zero.
	if strings.Contains(out, "candidates local host=0") {
		t.Errorf("no local host candidates counted:\n%s", out)
	}
	assertTraceSafe(t, out)
}

// A pairing service that grants TURN but fails the turn request: the reason is traced.
func TestNegotiateTracesTurnFailure(t *testing.T) {
	key := keyFrom(22)
	inner, _ := newFakeSignal(t)
	outer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var req map[string]string
		_ = json.Unmarshal(body, &req)
		switch req["action"] {
		case "create":
			_ = json.NewEncoder(w).Encode(pocketReply{Turn: true})
			return
		case "turn":
			http.Error(w, "down", http.StatusBadGateway)
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
		inner.Config.Handler.ServeHTTP(w, r)
	}))
	t.Cleanup(outer.Close)
	out := pairOnce(t, outer.URL, key)
	if !strings.Contains(out, "trace turn unavailable: service-unavailable\n") {
		t.Errorf("turn failure not traced:\n%s", out)
	}
	assertTraceSafe(t, out)
}
