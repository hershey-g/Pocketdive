// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// Trusted iPhone. T is a long-lived 32 byte key that only the Mac Keychain and
// the phone Keychain hold. It reaches this helper on stdin as "trust <T>" and
// is never put in argv, the environment, a file or any emitted line. The
// pairing service only ever sees sha256(T) and ciphertext.

var trustKeyPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
var seenPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

func validTrust(key string) bool { return trustKeyPattern.MatchString(key) }

func parseTrustLine(line string) (string, bool) {
	key, ok := strings.CutPrefix(line, "trust ")
	if !ok || !validTrust(key) {
		return "", false
	}
	return key, true
}

func parseSeenLine(line string) (string, bool) {
	digest, ok := strings.CutPrefix(line, "seen ")
	if !ok || !seenPattern.MatchString(digest) {
		return "", false
	}
	return digest, true
}

// The trust key goes into the welcome only on the connection that was approved
// with the six digits, and only when the Mac supplied a well-formed key.
func welcomeTrust(qr, trust string) string {
	if qr == "" || !validTrust(trust) {
		return ""
	}
	return trust
}

func welcomeInfo(count int, driver, sync, canDetail bool, resume, trust string) []byte {
	return welcomeInfoNamed(count, driver, sync, canDetail, resume, trust, "")
}

// welcomeInfoNamed adds this Mac's display name (only when asked to, see servePocket). The name
// is never read back for any decision.
func welcomeInfoNamed(count int, driver, sync, canDetail bool, resume, trust, name string, pairhop ...bool) []byte {
	info := map[string]any{"type": "welcome", "count": count, "voice": driver, "micMeter": driver, "resume": resume, "rejoin": true, "sync": sync, "zoomDetail": canDetail}
	if len(pairhop) == 1 && pairhop[0] {
		info["pairhop"] = 1
	}
	if trust != "" {
		info["trust"] = trust
	}
	if name = cleanName(name); name != "" {
		info["name"] = name
	}
	data, _ := json.Marshal(info)
	return data
}

func sessionEvent(trusted bool) string {
	if trusted {
		return "trusted"
	}
	return "pocket"
}

func trustedFlagsOK(pocket, trusted bool) bool { return pocket || !trusted }

// The digest of a sealed wake. Not a key, so the parent may keep it in memory
// and hand it back after a relaunch to stop a stale wake from replaying.
func wakeDigest(box string) string {
	sum := sha256.Sum256([]byte(box))
	return hex.EncodeToString(sum[:])
}

func trustedRecovery(origin, trust string) *pocketRecovery {
	key, err := b64.DecodeString(trust)
	if err != nil || len(key) != 32 || b64.EncodeToString(key) != trust {
		return nil
	}
	room := roomForKey(origin, key)
	return &pocketRecovery{room: room, trust: room}
}

// While a phone is connected nothing waits on the mailboxes, yet the phone's
// Forget is sealed into the T mailbox and lives there for five minutes. A slow
// poll (5 a minute, far under the resume limit) catches it during a session.
const trustWatchEvery = 12 * time.Second

// watchTrustMailbox polls the T mailbox until ctx ends. It only looks for a
// close of end (the phone forgot this Mac) or forgot (the Mac forgot the
// phone): it never accepts a wake and never writes anything.
func watchTrustMailbox(ctx context.Context, room func() *pocketRoom, every time.Duration, onRevoke func()) {
	watchTrustClose(ctx, room, every, func(string) { onRevoke() })
}

func watchTrustClose(ctx context.Context, room func() *pocketRoom, every time.Duration, onClose func(value string)) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(every):
		}
		mailbox := room()
		if mailbox == nil {
			continue
		}
		reply, err := mailbox.api(ctx, "resume", "", "")
		if err != nil || reply.Closed == "" {
			continue
		}
		var value string
		if mailbox.open("close", reply.Closed, &value) == nil && (value == "end" || value == "forgot") {
			onClose(value)
			return
		}
	}
}

// withTrustWatch runs one live connection and ends it with errTrustRevoked if
// the phone forgets this Mac meanwhile.
func withTrustWatch(ctx context.Context, room func() *pocketRoom, every time.Duration, run func(context.Context) error) error {
	sctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var closed atomic.Value
	done := make(chan struct{})
	go func() {
		defer close(done)
		watchTrustClose(sctx, room, every, func(value string) { closed.Store(value); cancel() })
	}()
	err := run(sctx)
	cancel()
	<-done
	switch closed.Load() {
	case "end":
		return errTrustRevoked
	case "forgot":
		// Intentionally no `trust revoked`: the Mac itself deleted T when it
		// chose Forget, so there is nothing left for the app to delete.
		return errTrustForgot
	}
	return err
}

// attachTrust keeps the trust mailbox live for a helper that started from a
// code pairing. Ending still never writes to it (see end).
func attachTrust(rec *pocketRecovery, origin, trust string) {
	if rec == nil {
		return
	}
	if again := trustedRecovery(origin, trust); again != nil {
		rec.trust = again.trust
	}
}

// nextRecovery is the recovery after a reconnect: the rotating key moves on,
// and everything about T (mailbox, last wake digest, reporter) carries over.
func nextRecovery(old *pocketRecovery, next *pocketRoom) *pocketRecovery {
	return &pocketRecovery{room: next, previous: old.room, last: old.last, trust: old.trust, seen: old.seen, onSeen: old.onSeen}
}

// trustHolder hands the goroutine that watches for Forget the current T mailbox.
type trustHolder struct{ room atomic.Pointer[pocketRoom] }

// isTrustedMessage is the phone's one-time confirmation that it saved T in its
// Keychain. Anything else, including extra fields, does not count.
func isTrustedMessage(msg string) bool {
	var m map[string]any
	if len(msg) > 64 || json.Unmarshal([]byte(msg), &m) != nil || len(m) != 1 {
		return false
	}
	kind, _ := m["type"].(string)
	return kind == "trusted"
}

// A started trusted session that ends with anything but a lost connection or
// an expired rejoin is over: tell the Mac so it clears the session.
func endsStartedSession(started bool, err error) bool {
	return started && err != nil && !errors.Is(err, transportLost) && !errors.Is(err, errRejoin)
}

// out wrapper for the real helper: a revoke is flushed before the process may
// exit, so the Mac sees the line.
func revokeFlush(out func(string, any)) func(string, any) {
	return func(event string, value any) {
		out(event, value)
		if event == "trust" && value == "revoked" {
			_ = os.Stdout.Sync()
			time.Sleep(200 * time.Millisecond)
		}
	}
}

var errTrustMissing = errors.New("trusted mode needs a valid trust key")

func awaitTrust(ctx context.Context, trusts <-chan string, timeout time.Duration) (string, bool) {
	select {
	case trust := <-trusts:
		return trust, true
	case <-ctx.Done():
	case <-time.After(timeout):
	}
	return "", false
}

type trustedAttempt func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error

// A failed attempt is not fatal: the helper goes back to waiting on the trust
// mailbox. It only ends on stop, an End from either side, or Forget.
func trustedLoop(ctx context.Context, rec *pocketRecovery, attempt trustedAttempt, out func(string, any)) error {
	for {
		room, err := rec.wait(ctx)
		if errors.Is(err, errTrustRevoked) {
			out("trust", "revoked")
			return nil
		}
		if err != nil {
			return nil
		}
		err = attempt(ctx, rec, room)
		trace("trusted attempt ended: %s", errKind(err))
		if errors.Is(err, errTrustRevoked) {
			out("trust", "revoked")
			return nil
		}
		if errors.Is(err, errTrustForgot) {
			return nil
		}
		if err == nil || ctx.Err() != nil || errors.Is(err, errPhoneClosed) {
			return nil
		}
	}
}

// The Mac writes "seen <digest>" right after "trust <T>". Give it a moment so
// a stale wake is never accepted before the digest arrives.
const seenGrace = 250 * time.Millisecond

func runTrusted(ctx context.Context, origin string, trusts, seens <-chan string, timeout time.Duration, out func(string, any), attempt trustedAttempt) error {
	trust, ok := awaitTrust(ctx, trusts, timeout)
	if !ok || !validTrust(trust) {
		return errTrustMissing
	}
	rec := trustedRecovery(origin, trust)
	if rec == nil {
		return errTrustMissing
	}
	rec.onSeen = func(digest string) { out("trust", "seen "+digest) }
	select {
	case digest := <-seens:
		rec.setSeen(digest)
	case <-time.After(seenGrace):
	case <-ctx.Done():
		return nil
	}
	out("listening", "trusted")
	trace("listening trusted")
	return trustedLoop(ctx, rec, attempt, out)
}

// The helper side of -trusted. The first connection skips the six digits (the
// phone proved T) and reports "session trusted"; the parent must still answer
// with "visible" before the first frame can be requested.
func runPocketTrusted(demo, local bool, displays string, viewOnly, syncVoice bool) error {
	if !panel || local && !demo {
		return pairingFailed
	}
	ids, ok := parseDisplays(displays, demo)
	if !ok {
		return pairingFailed
	}
	voice := &pocketVoice{enabled: syncVoice && !viewOnly, updates: make(chan string, 8)}
	approvals := make(chan string)
	trusts, seens := make(chan string, 1), make(chan string, 1)
	ctx, cancel, armed := watchPanelTrusted(os.Stdin, voice, approvals, trusts, seens)
	defer cancel()
	started := false
	var active *pocketRecovery
	defer func() {
		if started {
			emit("session", "-")
			if active != nil {
				active.end()
			}
		}
	}()
	attempt := func(ctx context.Context, rec *pocketRecovery, room *pocketRoom) error {
		active = rec
		next, link := newPocketRoom(local)
		_, secret, _ := strings.Cut(link, "#pocket=")
		onReady := func(ctx context.Context) error {
			rec.connected()
			if started {
				emit("recovering", "0")
				if !rec.isTrust(rec.room) {
					rec.previous = rec.room
				}
				rec.room = next
				return nil
			}
			started = true
			emit("session", sessionEvent(true))
			select {
			case <-armed:
				rec.room, rec.previous = next, nil
				return nil
			case <-time.After(6 * time.Second):
			case <-ctx.Done():
			}
			started = false
			emit("session", "-")
			return pairingFailed
		}
		confirmed := func() { rec.previous = nil }
		err := withTrustWatch(ctx, func() *pocketRoom { return rec.trust }, trustWatchEvery, func(sctx context.Context) error {
			return connectPocket(sctx, room, "", secret, approvals, onReady, confirmed, demo, viewOnly, ids, voice, nil, nil)
		})
		if errors.Is(err, errTrustRevoked) || errors.Is(err, errTrustForgot) {
			return err
		}
		if ctx.Err() != nil {
			return nil
		}
		if started && errors.Is(err, transportLost) {
			emit("photo", "-")
			emit("recovering", "1")
		}
		if endsStartedSession(started, err) {
			// Say so, so the Mac clears the session and brings the listener back.
			// The deferred session - and close notice run when the loop ends.
			return errPhoneClosed
		}
		return err
	}
	return runTrusted(ctx, pocketOrigin(local), trusts, seens, 5*time.Second, revokeFlush(emit), attempt)
}

func parseDisplays(displays string, demo bool) ([]uint32, bool) {
	ids := []uint32{}
	for _, raw := range strings.Split(displays, ",") {
		id, e := strconv.ParseUint(raw, 10, 32)
		if e != nil || len(ids) >= 16 {
			return nil, false
		}
		ids = append(ids, uint32(id))
	}
	if demo {
		ids = []uint32{1, 2}
	}
	return ids, true
}

// The Mac app owns this helper through its stdin. "allow" carries the six
// digits, "trust" the long-lived key and "seen" the last accepted wake digest.
func watchPanelTrusted(parent io.Reader, voice *pocketVoice, approvals chan<- string, trusts, seens chan<- string) (context.Context, context.CancelFunc, <-chan struct{}) {
	ctx, cancel := context.WithCancel(context.Background())
	armed := make(chan struct{}, 1)
	go func() {
		in := bufio.NewScanner(parent)
		for in.Scan() {
			line := in.Text()
			if acceptPairhopDecision(line) {
				continue
			}
			if digits, ok := strings.CutPrefix(line, "allow "); ok {
				// Never retain an approval for a future attempt.
				select {
				case approvals <- digits:
					continue
				default:
					cancel()
					return
				}
			}
			if line == "trust" || strings.HasPrefix(line, "trust ") {
				if key, ok := parseTrustLine(line); ok && trusts != nil {
					select {
					case trusts <- key:
					default:
					}
				}
				continue
			}
			if line == "seen" || strings.HasPrefix(line, "seen ") {
				if digest, ok := parseSeenLine(line); ok && seens != nil {
					select {
					case seens <- digest:
					default:
					}
				}
				continue
			}
			if line != "visible" {
				if voice.accept(line) {
					continue
				}
				break
			}
			select {
			case armed <- struct{}{}:
			default:
			}
		}
		cancel()
	}()
	return ctx, cancel, armed
}

func watchPanelTrust(parent io.Reader, voice *pocketVoice, approvals chan<- string, trusts chan<- string) (context.Context, context.CancelFunc, <-chan struct{}) {
	return watchPanelTrusted(parent, voice, approvals, trusts, nil)
}
