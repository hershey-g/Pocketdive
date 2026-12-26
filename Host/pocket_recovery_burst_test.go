// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// pollLog serves one mailbox and records when it was read, relative to start.
type pollLog struct {
	start  time.Time
	at     []time.Duration
	status int
	reply  func(since time.Duration) pocketReply
}

func (l *pollLog) serve(room *pocketRoom) {
	room.client.Transport = simulatedCache(func(*http.Request) (*http.Response, error) {
		since := time.Since(l.start)
		l.at = append(l.at, since)
		body := pocketReply{}
		if l.reply != nil {
			body = l.reply(since)
		}
		status := l.status
		if status == 0 {
			status = http.StatusOK
		}
		data, _ := json.Marshal(body)
		return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(string(data)))}, nil
	})
}

// pollsFor runs one wait for d and returns the poll times.
func pollsFor(r *pocketRecovery, l *pollLog, d time.Duration) []time.Duration {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	l.start, l.at = time.Now(), nil
	_, _ = r.wait(ctx)
	return l.at
}

func gaps(at []time.Duration) (out []time.Duration) {
	for i := 1; i < len(at); i++ {
		out = append(out, at[i]-at[i-1])
	}
	return out
}

const fast = 800 * time.Millisecond

// An idle trusted helper that has been waiting for a long time.
func idleTrusted(l *pollLog) *pocketRecovery {
	r := trustedRecovery("https://pair.invalid", b64.EncodeToString(keyFrom(1)))
	l.serve(r.trust)
	r.began = time.Now().Add(-time.Hour)
	return r
}

func acceptWake(t *testing.T, r *pocketRecovery, seed byte) string {
	t.Helper()
	box := sealWake(r.trust, keyFrom(seed))
	if next, err := r.request(r.trust, pocketReply{Box: box}); next == nil || err != nil {
		t.Fatalf("wake refused: %v", err)
	}
	return box
}

func wantGaps(t *testing.T, at []time.Duration, want ...time.Duration) {
	t.Helper()
	if got := gaps(at); !slices.Equal(got, want) {
		t.Fatalf("poll gaps %v, want %v", got, want)
	}
}

var burstGaps = []time.Duration{fast, fast, fast, fast, fast, fast, fast, fast}

func TestIdleTrustOnlyPollsEveryFourSeconds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		l := &pollLog{}
		r := idleTrusted(l)
		wantGaps(t, pollsFor(r, l, 13*time.Second), 4*time.Second, 4*time.Second, 4*time.Second)

		// With a rotating mailbox too, or without trust, the schedule is unchanged.
		other := roomForKey(r.trust.origin, keyFrom(40))
		(&pollLog{}).serve(other)
		r.room = other
		wantGaps(t, pollsFor(r, l, 25*time.Second), 12*time.Second, 12*time.Second)
		r.room, r.previous = r.trust, other
		if p := r.nextPause(false); p != 12*time.Second {
			t.Fatalf("with a previous mailbox: %v", p)
		}
		plain := &pocketRecovery{room: r.trust, began: r.began}
		wantGaps(t, pollsFor(plain, l, 25*time.Second), 12*time.Second, 12*time.Second)
	})
}

func TestTrustedWakeBurstsTheNextWaitOnly(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		l := &pollLog{}
		r := idleTrusted(l)
		began := r.began
		acceptWake(t, r, 10)
		time.Sleep(30 * time.Second) // a failed attempt longer than the window

		followup := sealWake(r.trust, keyFrom(11))
		l.reply = func(since time.Duration) pocketReply {
			if since >= 2*time.Second {
				return pocketReply{Box: followup}
			}
			return pocketReply{}
		}
		l.start, l.at = time.Now(), nil
		next, err := r.wait(context.Background())
		if err != nil || next == nil || time.Since(l.start) > 2*time.Second+fast {
			t.Fatalf("followup missed: %v after %v", err, time.Since(l.start))
		}
		if !r.began.Equal(began) {
			t.Fatal("failed attempt reset the schedule")
		}

		// The followup armed one more burst; its own redelivery and junk must
		// neither extend it nor arm another.
		junk := []pocketReply{{Box: followup}, {Box: "!"}, {Box: sealWake(r.trust, []byte("short"))}}
		n := 0
		l.reply = func(time.Duration) pocketReply { n++; return junk[n%len(junk)] }
		wantGaps(t, pollsFor(r, l, 15*time.Second), append(slices.Clone(burstGaps), 4*time.Second, 4*time.Second)...)
		wantGaps(t, pollsFor(r, l, 9*time.Second), 4*time.Second, 4*time.Second)
	})
}

func TestRotatingWakeBurstsAndConnectedClears(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		l := &pollLog{}
		r := idleTrusted(l)
		acceptWake(t, r, 10)
		r.connected()
		r.began = time.Now().Add(-time.Hour)
		wantGaps(t, pollsFor(r, l, 9*time.Second), 4*time.Second, 4*time.Second)

		rotating := roomForKey(r.trust.origin, keyFrom(40))
		(&pollLog{}).serve(rotating)
		acceptRotating := func(seed byte) {
			t.Helper()
			if next, err := r.request(rotating, pocketReply{Box: sealWake(rotating, keyFrom(seed))}); next == nil || err != nil {
				t.Fatalf("rotating wake refused: %v", err)
			}
		}
		acceptRotating(41)
		r.began = time.Now().Add(-time.Hour)
		wantGaps(t, pollsFor(r, l, 25*time.Second), append(slices.Clone(burstGaps), 12*time.Second)...)

		acceptRotating(42)
		r.connected()
		r.began = time.Now().Add(-time.Hour)
		wantGaps(t, pollsFor(r, l, 25*time.Second), 12*time.Second, 12*time.Second)
	})
}

func TestBurstNeverShortensErrorBackoff(t *testing.T) {
	for _, status := range []int{http.StatusTooManyRequests, http.StatusServiceUnavailable} {
		synctest.Test(t, func(t *testing.T) {
			l := &pollLog{status: status}
			r := idleTrusted(l)
			acceptWake(t, r, 10)
			wantGaps(t, pollsFor(r, l, 55*time.Second), 24*time.Second, 30*time.Second)
		})
	}
}
