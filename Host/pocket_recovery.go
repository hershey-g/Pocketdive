// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"errors"
	"time"
)

// A recovery key comes from an authenticated WebRTC channel. It can only
// request a fresh encrypted handshake or revoke the existing session. No
// signaling room, ICE allocation or capture is needed while the phone sleeps.
//
// A trusted helper also keeps the long-lived trust mailbox (trust), derived
// from T. It is polled for the whole helper lifetime. The helper never writes
// to it (see end); only the one-shot -forget mode does.
type pocketRecovery struct {
	room, previous *pocketRoom
	trust          *pocketRoom
	last           string
	seen           string
	onSeen         func(string)
	// Back-off survives failed attempts in one helper. See nextPause.
	began    time.Time
	errPause time.Duration
	// An accepted authenticated wake, trusted or rotating, arms one short
	// fast-poll burst for the next wait, to catch the phone's followup if the attempt fails.
	burst      bool
	burstUntil time.Time
}

const (
	burstWindow = 6 * time.Second
	// Longest pause while only the trust mailbox is waited on. 15 empty reads
	// a minute, far under the service's per-IP limit.
	idleTrustPause = 4 * time.Second
)

// A connection that really came up means the phone is around: start the poll
// schedule over. Failed attempts never call this.
func (r *pocketRecovery) connected() {
	r.began = time.Time{}
	r.errPause = 0
	r.burst, r.burstUntil = false, time.Time{}
}

// nextPause is the wait before the next poll. The schedule (0.8 s, 3 s after
// 15 s, 12 s after 2 min) runs from the first wait and is not reset by a failed
// attempt. When every poll in a round failed (offline, 429, 5xx) the pause
// doubles, up to 30 s (under the phone's 40 s trusted wake window), and stays
// doubled until a poll succeeds. Successful polls are faster during a burst,
// and never slower than 4 s while the trust mailbox is the only one.
func (r *pocketRecovery) nextPause(failed bool) time.Duration {
	if r.began.IsZero() {
		r.began = time.Now()
	}
	pause := 800 * time.Millisecond
	if time.Since(r.began) > 15*time.Second {
		pause = 3 * time.Second
	}
	if time.Since(r.began) > 2*time.Minute {
		pause = 12 * time.Second
	}
	if failed {
		r.errPause = max(2*r.errPause, 2*pause)
		r.errPause = min(r.errPause, maxErrorPause)
		return max(pause, r.errPause)
	}
	r.errPause = 0
	switch {
	case time.Now().Before(r.burstUntil):
		return 800 * time.Millisecond
	case r.trustOnly():
		return min(pause, idleTrustPause)
	}
	return pause
}

// trustOnly means no session has left a rotating mailbox to poll as well.
func (r *pocketRecovery) trustOnly() bool {
	return r.trust != nil && r.room != nil && r.isTrust(r.room) &&
		(r.previous == nil || r.isTrust(r.previous))
}

// The cap sits under the phone's 40 s trusted wake window, so a wake written
// while the Mac was offline is still seen in time once the network is back.
const maxErrorPause = 30 * time.Second

var errPhoneClosed = errors.New("phone closed")

// The phone chose "Forget this Mac": sealed close=end in the trust mailbox.
var errTrustRevoked = errors.New("trust revoked")

// The Mac chose "Forget this iPhone": sealed close=forgot in the trust mailbox.
// The Mac already knows, so this never produces a `trust revoked` line. That
// is intentional: the Mac deletes T itself on its own Forget.
var errTrustForgot = errors.New("trust forgotten by the mac")

func (r *pocketRecovery) isTrust(mailbox *pocketRoom) bool {
	return r.trust != nil && mailbox.id == r.trust.id
}

// setSeen records the digest of the last wake an earlier helper accepted, so a
// wake still sitting in the mailbox is not replayed after a relaunch.
func (r *pocketRecovery) setSeen(digest string) { r.seen = digest }

func (r *pocketRecovery) request(mailbox *pocketRoom, reply pocketReply) (*pocketRoom, error) {
	var value string
	trust := r.isTrust(mailbox)
	if reply.Closed != "" && mailbox.open("close", reply.Closed, &value) == nil {
		switch {
		case value == "end" && trust:
			return nil, errTrustRevoked
		case value == "end":
			return nil, errPhoneClosed
		case value == "forgot" && trust:
			return nil, errTrustForgot
		}
	}
	if reply.Box == "" || mailbox.open("wake", reply.Box, &value) != nil || value == r.last {
		return nil, nil
	}
	digest := ""
	if trust {
		if digest = wakeDigest(reply.Box); digest == r.seen {
			return nil, nil
		}
	}
	key, err := b64.DecodeString(value)
	if err != nil || len(key) != 32 || b64.EncodeToString(key) != value {
		return nil, nil
	}
	attempt := roomForKey(mailbox.origin, key)
	if attempt.id == mailbox.id {
		return nil, nil
	}
	r.last = value
	r.burst = true
	trace("wake accepted trusted=%t", trust)
	if trust {
		// The trust mailbox never replaces the rotating one.
		r.seen = digest
		if r.onSeen != nil {
			r.onSeen(digest)
		}
		return attempt, nil
	}
	// If the last welcome was lost, keep the phone's actual key as the
	// fallback until it acknowledges a new one.
	r.room, r.previous = mailbox, nil
	return attempt, nil
}

func (r *pocketRecovery) wait(ctx context.Context) (*pocketRoom, error) {
	// The burst clock starts here, not at the wake: the attempt in between may
	// take longer than the whole window.
	r.burstUntil = time.Time{}
	if r.burst {
		r.burst, r.burstUntil = false, time.Now().Add(burstWindow)
	}
	for {
		polled := map[string]bool{}
		failed, answered := false, false
		for _, mailbox := range []*pocketRoom{r.room, r.previous, r.trust} {
			if mailbox == nil || polled[mailbox.id] {
				continue
			}
			polled[mailbox.id] = true
			reply, err := mailbox.api(ctx, "resume", "", "")
			if err != nil {
				failed = true
				continue
			}
			answered = true
			if next, err := r.request(mailbox, reply); err != nil || next != nil {
				return next, err
			}
		}
		pause := r.nextPause(failed && !answered)
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(pause):
		}
	}
}

// Best effort if a sleeping phone cannot receive "ended". The parent pipe
// always revokes the actual grant locally, whether or not the signal arrives.
func (r *pocketRecovery) end() {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for _, m := range []*pocketRoom{r.room, r.previous} {
		// Ending a session never forgets the phone: the trust mailbox is
		// only ever closed by the phone's own Forget.
		if m == nil || r.isTrust(m) {
			continue
		}
		box, _ := m.seal("close", "end")
		_, err := m.api(ctx, "resume", "close", box)
		if errors.Is(err, signalUnavailable) && ctx.Err() == nil {
			_, _ = m.api(ctx, "resume", "close", box)
		}
	}
}
