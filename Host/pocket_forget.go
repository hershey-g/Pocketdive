// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"
)

// Pairing trace. Every line starts with "trace " and goes to stderr, where the
// Mac app forwards it to its own log. Only fixed words, counts and durations
// ever go in: never T, keys, links, mailbox ids, digests or digits.
var traceOut io.Writer = os.Stderr
var traceMu sync.Mutex

func trace(format string, args ...any) {
	traceMu.Lock()
	defer traceMu.Unlock()
	fmt.Fprintf(traceOut, "trace "+format+"\n", args...)
}

// errKind names an error without printing its text, which could carry a URL.
func errKind(err error) string {
	switch {
	case err == nil:
		return "none"
	case errors.Is(err, context.DeadlineExceeded):
		return "deadline"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, transportLost):
		return "transport-lost"
	case errors.Is(err, errRejoin):
		return "rejoin"
	case errors.Is(err, pairingFailed):
		return "pairing-failed"
	case errors.Is(err, signalUnavailable):
		return "service-unavailable"
	case errors.Is(err, errTurnWait):
		return "turn-throttled"
	case errors.Is(err, errTrustRevoked):
		return "revoked"
	case errors.Is(err, errTrustForgot):
		return "forgot"
	case errors.Is(err, errPhoneClosed):
		return "phone-closed"
	}
	return "other"
}

var errBadTrust = errors.New("forget needs a valid trust key")

// forgetTrusted tells the phone the Mac forgot it: close=forgot, sealed with T,
// in the T mailbox. Best effort for the caller, which deletes T locally anyway.
func forgetTrusted(ctx context.Context, origin, trust string) error {
	rec := trustedRecovery(origin, trust)
	if rec == nil || !validTrust(trust) {
		return errBadTrust
	}
	box, err := rec.trust.seal("close", "forgot")
	if err != nil {
		return err
	}
	_, err = rec.trust.api(ctx, "resume", "close", box)
	if errors.Is(err, signalUnavailable) && ctx.Err() == nil {
		_, err = rec.trust.api(ctx, "resume", "close", box)
	}
	if err != nil {
		trace("forget write failed: %s", errKind(err))
		return err
	}
	trace("forget sealed")
	return nil
}

// runForget is the one-shot -forget mode: one "trust <T>" line on stdin, then
// the close notice, then exit. T never touches argv, the environment or a log.
func runForget(ctx context.Context, in io.Reader, origin string) error {
	lines := make(chan string, 1)
	go func() {
		scanner := bufio.NewScanner(in)
		if scanner.Scan() {
			lines <- scanner.Text()
		}
		close(lines)
	}()
	var line string
	select {
	case l, ok := <-lines:
		if !ok {
			return errBadTrust
		}
		line = l
	case <-ctx.Done():
		return ctx.Err()
	}
	trust, ok := parseTrustLine(line)
	if !ok {
		return errBadTrust
	}
	return forgetTrusted(ctx, origin, trust)
}
