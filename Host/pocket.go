// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image/jpeg"
	"io"
	"math/big"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/pion/webrtc/v4"
)

// pairingBudget covers waiting for a scan and the WebRTC handshake (the QR's
// life). verifyWindow is a separate, fresh window for the six digits: it
// starts when the phone joins (`verify phone`), however long the QR was shown.
// trustResendEvery is how often the welcome that carries T is repeated until
// the phone confirms it saved T (at most trustResendMax times).
var pairingBudget = 2 * time.Minute
var verifyWindow = 90 * time.Second
var trustResendEvery = 3 * time.Second

const trustResendMax = 3

// fastRetryWait is how long after negotiation an agreed saved reconnect may sit
// with ICE still new or checking before the attempt is dropped for a new one.
var fastRetryWait = 6 * time.Second

const pictureChunk = 12 * 1024
const maxDisplayJPEG = 2 * 1024 * 1024

type displayRequest struct {
	index  int
	detail bool
}

func parseDisplayRequest(value string, count int, canDetail bool) (displayRequest, bool) {
	raw, quality, extra := strings.Cut(value, " ")
	index, err := strconv.Atoi(raw)
	if err != nil || index < 0 || index >= count || extra && (!canDetail || quality != "detail") {
		return displayRequest{}, false
	}
	return displayRequest{index, extra}, true
}

// One-use Safari session. The menu owns the process via stdin. Closing the
// pipe revokes access. Only display indexes from the Mac's list are accepted.
func runPocket(demo, local bool, displays string, viewOnly, syncVoice bool) error {
	if !panel || local && !demo {
		return pairingFailed
	}
	ids, ok := parseDisplays(displays, demo)
	if !ok {
		return pairingFailed
	}
	voice := &pocketVoice{enabled: syncVoice && !viewOnly, updates: make(chan string, 8)}
	approvals := make(chan string)
	// The Mac sends "trust <T>" right after launch. It is handed to the phone
	// only in the welcome of the connection approved with the six digits.
	trusts := make(chan string, 1)
	ctx, cancel, armed := watchPanelTrust(os.Stdin, voice, approvals, trusts)
	defer cancel()
	var trust string
	trustNow := func() string {
		if trust == "" {
			select {
			case trust = <-trusts:
			default:
			}
		}
		return trust
	}
	room, qr := newPocketRoom(local)
	// The first handshake is still short-lived. After approval the parent
	// pipe owns the lifetime, including while a phone tab is suspended.
	var recovery *pocketRecovery
	var holder trustHolder
	started := false
	defer func() {
		if started {
			emit("session", "-")
			if recovery != nil {
				recovery.end()
			}
		}
	}()
	for {
		if recovery != nil {
			var err error
			room, err = recovery.wait(ctx)
			if errors.Is(err, errTrustRevoked) {
				revokeFlush(emit)("trust", "revoked")
				return nil
			}
			if err != nil {
				trace("recovery ended: %s", errKind(err))
				return nil
			}
		}
		next, link := newPocketRoom(local)
		_, secret, _ := strings.Cut(link, "#pocket=")
		onReady := func(ctx context.Context) error {
			if started {
				emit("recovering", "0")
				recovery = nextRecovery(recovery, next)
				recovery.connected()
				return nil
			}
			started = true
			emit("session", sessionEvent(false))
			select {
			case <-armed:
				recovery = &pocketRecovery{room: next}
				return nil
			case <-time.After(6 * time.Second):
				return pairingFailed
			case <-ctx.Done():
				return ctx.Err()
			}
		}
		// Until the first control packet acknowledges the new welcome, a
		// disconnect may leave the phone holding the previous recovery key.
		confirmed := func() { recovery.previous = nil }
		// Once the phone says it saved T, the T mailbox stays live for this
		// helper too, so a phone that lost the rotating key can still reconnect.
		stored := func() {
			emit("trust", "stored")
			trace("trust stored")
			if recovery != nil {
				attachTrust(recovery, pocketOrigin(local), trustNow())
				recovery.onSeen = func(digest string) { emit("trust", "seen "+digest) }
				holder.room.Store(recovery.trust)
			}
		}
		err := withTrustWatch(ctx, holder.room.Load, trustWatchEvery, func(sctx context.Context) error {
			return connectPocket(sctx, room, qr, secret, approvals, onReady, confirmed, demo, viewOnly, ids, voice, trustNow, stored)
		})
		if errors.Is(err, errTrustRevoked) {
			revokeFlush(emit)("trust", "revoked")
			return nil
		}
		if errors.Is(err, errTrustForgot) {
			return nil
		}
		if ctx.Err() != nil {
			return nil
		}
		trace("attempt ended: %s", errKind(err))
		if started && errors.Is(err, errRejoin) {
			// This attempt's room expired or ICE failed. A fresh phone
			// request uses an independent key, never the original QR.
			continue
		}
		if !started || !errors.Is(err, transportLost) {
			return err
		}
		emit("photo", "-")
		emit("recovering", "1")
		qr = ""
	}
}

// The lifetime belongs to the parent process. The visible acknowledgment
// must still come from that process before the first frame can be requested.
func watchPanel(parent io.Reader, voice *pocketVoice, approvals chan<- string) (context.Context, context.CancelFunc, <-chan struct{}) {
	return watchPanelTrusted(parent, voice, approvals, nil, nil)
}

var transportLost = errors.New("connection interrupted")
var errRejoin = errors.New("rejoin interrupted")

func connectPocket(parent context.Context, room *pocketRoom, qr, secret string, approvals <-chan string, onReady func(context.Context) error, confirmed func(), demo, viewOnly bool, ids []uint32, voice *pocketVoice, trust func() string, stored func()) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	var channel, pictures *webrtc.DataChannel
	ready := make(chan struct{}, 2)
	packets := make(chan webrtc.DataChannelMessage, 64)
	photos := make(chan []byte, 32)
	bind := func(pc *webrtc.PeerConnection) error {
		var err error
		channel, err = pc.CreateDataChannel("pocketdive", nil)
		if err != nil {
			return err
		}
		pictures, err = pc.CreateDataChannel("pictures", nil)
		if err != nil {
			return err
		}
		pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
			trace("ice %s", state.String())
			if state == webrtc.ICEConnectionStateConnected {
				traceSelectedPair(pc)
			}
			if demo {
				emit("ice", state.String())
			}
		})
		pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
			trace("pc %s", state.String())
			if demo {
				emit("transport", state.String())
			}
			if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed || state == webrtc.PeerConnectionStateDisconnected {
				cancel()
			}
		})
		for _, dc := range []*webrtc.DataChannel{channel, pictures} {
			label := dc.Label()
			dc.OnOpen(func() {
				trace("channel open %s", label)
				select {
				case ready <- struct{}{}:
				case <-ctx.Done():
				}
			})
			dc.OnClose(cancel)
		}
		channel.OnMessage(func(m webrtc.DataChannelMessage) {
			if len(m.Data) > 1024 {
				cancel()
				return
			}
			select {
			case packets <- m:
			default:
				cancel()
			}
		})
		pictures.OnMessage(func(m webrtc.DataChannelMessage) {
			if m.IsString || len(m.Data) < 2 || len(m.Data) > pictureChunk+1 {
				cancel()
				return
			}
			select {
			case photos <- m.Data:
			default:
				cancel()
			}
		})
		return nil
	}
	timeout, failed := pairingBudget, pairingFailed
	if qr == "" {
		timeout, failed = 25*time.Second, errRejoin
	}
	began := time.Now()
	pairing, expire := context.WithTimeout(ctx, timeout)
	defer expire()
	trace("pairing begin fresh=%t", qr != "")
	pc, err := room.negotiate(pairing, qr, bind, demo && os.Getenv("POCKETDIVE_TEST_TURN_ONLY") == "1")
	if err != nil {
		trace("negotiate failed after %dms: %s", time.Since(began).Milliseconds(), errKind(err))
		go room.end()
		return failed
	}
	trace("negotiated after %dms", time.Since(began).Milliseconds())
	defer pc.Close()
	go room.end()
	var early <-chan time.Time
	if room.fastRetry {
		timer := time.NewTimer(fastRetryWait)
		defer timer.Stop()
		early = timer.C
	}
	if !awaitChannels(pairing, ready, early, pc.ICEConnectionState) {
		trace("channels not open after %dms ice=%s pc=%s dtls=%s", time.Since(began).Milliseconds(),
			pc.ICEConnectionState().String(), pc.ConnectionState().String(), pc.SCTP().Transport().State().String())
		return failed
	}
	// The scanning client has proved possession of the QR key and completed
	// DTLS. Wait for the menu to remove the code before capturing anything.
	select {
	case m := <-packets:
		if !m.IsString || string(m.Data) != "ready" {
			return pairingFailed
		}
	case <-pairing.Done():
		trace("phone never said ready after %dms", time.Since(began).Milliseconds())
		return failed
	}
	if qr != "" {
		// The digits get their own window (verifyWindow), counted from the
		// moment the phone joined, not from when the QR was minted.
		verifying := time.Now()
		var verr error
		if room.entry {
			trace("verify mode=entry")
			verr = verifyEntry(ctx, channel.SendText, room.code, packets, photos)
		} else {
			trace("verify mode=legacy")
			verr = verifyPhone(ctx, channel.SendText, approvals, packets, photos)
		}
		if err := verr; err != nil {
			trace("verify failed after %dms", time.Since(verifying).Milliseconds())
			_ = channel.SendText("ended")
			return pairingFailed
		}
		trace("verify ok after %dms", time.Since(verifying).Milliseconds())
	}
	// Display only, and only after the phone passed the check: the phone's name goes to the menu
	// just before the session event. Never traced.
	if value := deviceEvent(room.device); value != "" {
		emit("device", value)
	}
	if err := onReady(ctx); err != nil {
		trace("not armed: %s", errKind(err))
		return err
	}
	welcome := ""
	// Only the native app, which declared itself in its sealed answer, gets T.
	// A browser pairing neither receives nor replaces it.
	if trust != nil && room.native {
		welcome = welcomeTrust(qr, trust())
	}
	expire()
	if demo {
		if pair, e := pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair(); e == nil && pair != nil {
			if pair.Local.Typ == webrtc.ICECandidateTypeRelay || pair.Remote.Typ == webrtc.ICECandidateTypeRelay {
				emit("path", "turn")
			} else {
				emit("path", "direct")
			}
		}
	}
	err = servePocket(ctx, cancel, demo, viewOnly, ids, channel, pictures, packets, photos, secret, welcome, voice, confirmed, stored, room.repeats, room.device != "")
	cancel()
	if !errors.Is(err, transportLost) || parent.Err() != nil {
		// Tell Safari that an intentional stop must not start a recovery.
		if channel.ReadyState() == webrtc.DataChannelStateOpen {
			_ = channel.SendText("ended")
			time.Sleep(100 * time.Millisecond)
		}
	}
	return err
}

// awaitChannels waits for both data channels to open. When early fires and ICE
// is still new or checking it gives up. A transport that got further keeps the
// whole of ctx. A nil early never fires.
func awaitChannels(ctx context.Context, ready <-chan struct{}, early <-chan time.Time, state func() webrtc.ICEConnectionState) bool {
	for open := 0; open < 2; {
		select {
		case <-ready:
			open++
		case <-early:
			early = nil
			if s := state(); s == webrtc.ICEConnectionStateNew || s == webrtc.ICEConnectionStateChecking {
				return false
			}
		case <-ctx.Done():
			return false
		}
	}
	return true
}

// Only the connected phone receives this single-use number, inside DTLS.
// The other half of the check must arrive through the local menu's pipe.
// A new scan always needs this check. A rotating resume key is granted only
// after both approval and the menu's separate "visible" acknowledgement.
func verifyPhone(ctx context.Context, send func(string) error, approvals <-chan string,
	packets <-chan webrtc.DataChannelMessage, photos <-chan []byte) error {
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		return pairingFailed
	}
	code := fmt.Sprintf("%06d", n.Int64())
	if err := send(fmt.Sprintf("{\"type\":\"verify\",\"code\":\"%s\"}", code)); err != nil {
		emit("verify", "failed left")
		return pairingFailed
	}
	emit("verify", "phone")
	// Why it failed goes out before this returns, so the Mac can say so. Never digits.
	reason := ""
	timer := time.NewTimer(verifyWindow)
	defer timer.Stop()
	select {
	case entered := <-approvals:
		if subtle.ConstantTimeCompare([]byte(entered), []byte(code)) == 1 && ctx.Err() == nil {
			return nil
		}
		reason = "wrong"
		if ctx.Err() != nil {
			reason = "left"
		}
	case <-packets: // Cancel, premature media or a remote approval attempt.
		reason = "left"
	case <-photos:
		reason = "left"
	case <-timer.C:
		reason = "timeout"
	case <-ctx.Done():
		reason = "left"
	}
	emit("verify", "failed "+reason)
	return pairingFailed
}

func newPairCode() string {
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		// No entropy: refuse to mint rather than fall back to something weak.
		panic("pairing code: " + err.Error())
	}
	return fmt.Sprintf("%06d", n.Int64())
}

func isPairCode(s string) bool {
	if len(s) != 6 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// The Mac shows the code and the phone sends it back. The phone gets one
// positive signal first so it knows to show its keypad, then exactly one
// packet is taken and compared in constant time. One attempt: any miss ends
// the pairing. Approvals from the menu are never read here.
func verifyEntry(ctx context.Context, send func(string) error, code string,
	packets <-chan webrtc.DataChannelMessage, photos <-chan []byte) error {
	if err := send("{\"type\":\"entry\"}"); err != nil {
		emit("verify", "failed left")
		return pairingFailed
	}
	emit("verify", "entry")
	reason := "left"
	timer := time.NewTimer(verifyWindow)
	defer timer.Stop()
	select {
	case m := <-packets:
		var in struct {
			Type string `json:"type"`
			Code any    `json:"code"`
		}
		if m.IsString && json.Unmarshal(m.Data, &in) == nil && in.Type == "code" {
			if entered, ok := in.Code.(string); ok {
				if isPairCode(code) && subtle.ConstantTimeCompare([]byte(entered), []byte(code)) == 1 && ctx.Err() == nil {
					return nil
				}
				if ctx.Err() == nil {
					reason = "wrong"
				}
			}
		}
	case <-photos:
	case <-timer.C:
		reason = "timeout"
	case <-ctx.Done():
	}
	emit("verify", "failed "+reason)
	return pairingFailed
}

func sendPicture(dc *webrtc.DataChannel, id int, b []byte) error {
	if len(b) == 0 || len(b) > maxDisplayJPEG {
		return errors.New("display unavailable")
	}
	for len(b) > 0 {
		n := min(pictureChunk, len(b))
		packet := make([]byte, n+2)
		packet[0] = byte(id)
		if n == len(b) {
			packet[1] = 1
		}
		copy(packet[2:], b[:n])
		if err := dc.Send(packet); err != nil {
			return err
		}
		b = b[n:]
	}
	return nil
}

func servePocket(ctx context.Context, cancel context.CancelFunc, demo, viewOnly bool, ids []uint32, dc, images *webrtc.DataChannel, packets <-chan webrtc.DataChannelMessage, photos <-chan []byte, resume, trust string, voice *pocketVoice, confirmed func(), stored func(), repeats, named bool) error {
	send := func(s string) {
		if dc.SendText(s) != nil {
			cancel()
		}
	}
	driver := !viewOnly && (demo || cableAvailable())
	canDetail := demo || runtime.GOOS == "darwin"
	name := ""
	if named {
		name = hostName()
	}
	supportsPairhop := pairhopSupported()
	ph := newPairhop(false, demo, send)
	defer ph.end()
	welcome := string(welcomeInfoNamed(len(ids), driver, driver && voice.enabled, canDetail, resume, trust, name, supportsPairhop))
	send(welcome)
	// The phone confirms it saved T with {"type":"trusted"}. If that has not
	// come, repeat the welcome, but only for a phone that declared "repeats" in
	// its sealed answer. TestFlight build 8 stops the session with "protocol" on
	// a second welcome, so for it the welcome goes out exactly once.
	var resend <-chan time.Time
	resends := 0
	resendTimer := time.NewTimer(trustResendEvery)
	defer resendTimer.Stop()
	if trust != "" && stored != nil && repeats {
		resend = resendTimer.C
	}
	// Limit capture to one outstanding frame. A slow phone cannot grow a queue.
	requests := make(chan displayRequest, 1)
	go func() {
		var last time.Time
		for {
			select {
			case <-ctx.Done():
				return
			case request := <-requests:
				if wait := time.Until(last.Add(time.Second / 15)); wait > 0 {
					time.Sleep(wait)
				}
				if ctx.Err() != nil {
					return
				}
				last = time.Now()
				index := request.index
				var frame []byte
				if demo {
					frame = fakeDisplay(.35+.3*float64(index), .5, request.detail)
				} else {
					frame = captureDisplay(ids[index], request.detail)
				}
				if len(frame) == 0 {
					emit("error", "screen")
					send("screen-error")
					continue
				}
				if images.BufferedAmount() > 3*1024*1024 || sendPicture(images, index, frame) != nil {
					cancel()
					return
				}
				if supportsPairhop {
					ph.markShared(index, ids[index])
				}
			}
		}
	}()
	var speaking, usedMic bool
	var turn micTurn
	var pending string
	var lastStop time.Time
	mute := func() {
		turn.stop()
		if speaking {
			speaking = false
			if !demo {
				stopAudio()
			}
			emit("voice", 0)
		}
	}
	defer mute()
	var lastPCM, lastMeter, lastPhoto time.Time
	var photo []byte
	count := 0
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	lastSignal := time.Now()
	for {
		select {
		case <-ctx.Done():
			return transportLost
		case <-resend:
			resends++
			trace("welcome trust resend %d", resends)
			send(welcome)
			if resends < trustResendMax {
				resendTimer.Reset(trustResendEvery)
			} else {
				resend = nil
			}
		case <-tick.C:
			if time.Since(lastSignal) > 20*time.Second {
				return transportLost
			}
			if speaking && time.Since(lastPCM) > 2*time.Second {
				mute()
				send("muted")
			}
			count = 0
		case update := <-voice.updates:
			if reply := listeningReply(update, pending, speaking); reply != "" {
				send(reply)
				pending = ""
			}
		case data := <-photos:
			if len(data) == 2 && data[0] == 2 && data[1] == 0 {
				photo = nil
				emit("photo", "-")
				continue
			}
			if len(photo)+len(data) > 360*1024 || data[0] > 1 {
				return pairingFailed
			}
			photo = append(photo, data[1:]...)
			if data[0] == 0 {
				continue
			}
			cfg, err := jpeg.DecodeConfig(bytes.NewReader(photo))
			if err != nil || cfg.Width > 1280 || cfg.Height > 1280 {
				return pairingFailed
			}
			if time.Since(lastPhoto) > 75*time.Millisecond {
				emit("photo", base64.StdEncoding.EncodeToString(photo))
				lastPhoto = time.Now()
			}
			photo = nil
		case m := <-packets:
			if confirmed != nil {
				confirmed()
				confirmed = nil
			}
			lastSignal = time.Now()
			count++
			if count > 160 {
				return pairingFailed
			}
			if m.IsString {
				msg := string(m.Data)
				switch {
				case msg == "bye":
					return nil
				case supportsPairhop && msg == "ph1 hello":
					ph.hello()
				case supportsPairhop && strings.HasPrefix(msg, "ph1 "):
					ph.command(strings.TrimPrefix(msg, "ph1 "), lastSignal)
				case isTrustedMessage(msg):
					// The phone saved T. Once, and only if this welcome carried it.
					if trust != "" && stored != nil {
						stored()
						stored = nil
						resend = nil
					}
				case msg == "ping":
					send("pong")
				case strings.HasPrefix(msg, "mic "):
					if !driver || speaking || !turn.start(strings.TrimPrefix(msg, "mic ")) {
						return pairingFailed
					}
					lastMeter = time.Time{}
				case msg == "mute":
					mute()
				case strings.HasPrefix(msg, "stop-listening "):
					id := strings.TrimPrefix(msg, "stop-listening ")
					if !driver || !voice.enabled || !stopID(id) {
						return pairingFailed
					}
					// Stop local playback before waiting for Skydive. A stop can
					// be retried after Mute, even if no more PCM is arriving.
					mute()
					if !usedMic {
						send(listeningReply("unknown "+id, id, false))
						continue
					}
					if time.Since(lastStop) < 350*time.Millisecond {
						continue
					}
					lastStop = time.Now()
					pending = id
					emit("stop-listening", id)

				case strings.HasPrefix(msg, "frame "):
					request, ok := parseDisplayRequest(strings.TrimPrefix(msg, "frame "), len(ids), canDetail)
					if !ok {
						return pairingFailed
					}
					select {
					case requests <- request:
					default:
					}
				default:
					return pairingFailed
				}
				continue
			}
			if len(m.Data) != 960 || !driver {
				return pairingFailed
			}
			if !turn.active() {
				// Already muted by a media timeout. Only a new Unmute may
				// reopen the device, never a delayed burst of old packets.
				continue
			}
			if !demo && !play(m.Data) {
				mute()
				emit("error", "audio")
				send("audio-error")
				return nil
			}
			lastPCM = time.Now()
			if !speaking {
				speaking, usedMic = true, true
				pending = ""
				emit("voice", 1)
			}
			if time.Since(lastMeter) > 75*time.Millisecond {
				lastMeter = time.Now()
				peak := audioPeak(m.Data)
				if !demo {
					peak = takeRenderPeak()
				}
				if peak >= 0 {
					emit("peak", peak)
					if level := turn.meter(peak); level != "" {
						send(level)
					}
				}
			}
		}
	}
}
