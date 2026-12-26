// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/webrtc/v4"
)

// The menu and Safari use the same encrypted rendezvous as Web/src/pair.ts.
// The URL fragment is never sent to the service. No R1 identity is involved.
type pocketRoom struct {
	origin, id, owner string
	box               cipher.AEAD
	client            *http.Client
	// The phone declared itself the native app in its sealed answer. Set by
	// negotiate, read once by the single goroutine that owns this attempt.
	native bool
	// The phone said in its sealed answer that it accepts a repeated welcome
	// (new native builds). Build 8 ends the session on a second welcome, so
	// the helper repeats only when this is set.
	repeats bool
	// The phone said in its sealed answer that it enters the code the Mac
	// shows (new native builds). Set by negotiate. Old phones omit it and
	// keep the legacy check where the phone shows the code.
	entry bool
	// The phone's display name from its sealed answer, already cleaned. Display only.
	device string
	// The six digits minted for this fresh pairing. Shown only on the Mac
	// (pipe event `code`), never in the link, the QR, the Worker or a trace.
	code string
	// Both sides agreed, on a saved reconnect, to give up early on ICE that
	// never leaves new or checking. Set by negotiate. Never set for a QR.
	fastRetry bool
	// This attempt resumes a saved pairing (no QR). Set by negotiate, it
	// shortens the first few empty reads.
	resume bool
}

// readDelay is the wait after the empty-slot read number miss (from 0). A
// resume's phone is already awake, so its hello and answer are polled quickly
// at first. Everything else keeps the usual cadence.
func readDelay(resume bool, slot string, miss int) time.Duration {
	quick := [...]time.Duration{120 * time.Millisecond, 200 * time.Millisecond, 320 * time.Millisecond}
	if resume && (slot == "hello" || slot == "answer") && miss >= 0 && miss < len(quick) {
		return quick[miss]
	}
	return 650 * time.Millisecond
}

// The phone's sealed answer. "native" is the Pairhop iPhone app declaring
// itself. "repeats" is sent with it by builds that tolerate a repeated welcome.
// Older helpers and the browser client ignore or never send either.
type pocketAnswer struct {
	Nonce   string
	Answer  webrtc.SessionDescription
	Native  bool `json:"native"`
	Repeats bool `json:"repeats"`
	Entry   bool `json:"entry"`
	// Honoured only on a saved reconnect, where the offer advertised it.
	FastRetry bool `json:"fastRetry"`
	// Display name of the phone (UIDevice name). Untrusted text: cleaned on receipt, never traced.
	Device string `json:"device"`
}
type pocketReply struct {
	Box        string
	Closed     string
	Turn       bool
	ICEServers []webrtc.ICEServer
}

var errTurnWait = errors.New("TURN request throttled")
var pairingFailed = errors.New("phone pairing unavailable")
var signalUnavailable = errors.New("pairing service temporarily unavailable")

func pocketOrigin(local bool) string {
	if local {
		return "http://127.0.0.1:5173"
	}
	return webOrigin
}
func newPocketRoom(local bool) (*pocketRoom, string) {
	origin := pocketOrigin(local)
	key := make([]byte, 32)
	rand.Read(key)
	return roomForKey(origin, key), origin + "/#pocket=" + b64.EncodeToString(key)
}
func roomForKey(origin string, key []byte) *pocketRoom {
	owner := make([]byte, 32)
	rand.Read(owner)
	digest := sha256.Sum256(key)
	block, _ := aes.NewCipher(key)
	box, _ := cipher.NewGCM(block)
	client := &http.Client{Timeout: 9 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return &pocketRoom{origin: origin, id: hex.EncodeToString(digest[:]), owner: hex.EncodeToString(owner), box: box, client: client}
}
func (r *pocketRoom) api(ctx context.Context, action, slot, box string) (pocketReply, error) {
	var result pocketReply
	data := map[string]string{"id": r.id, "action": action, "slot": slot, "box": box}
	if action != "read" && action != "resume" {
		data["owner"] = r.owner
	}
	body, _ := json.Marshal(data)
	req, err := http.NewRequestWithContext(ctx, "POST", r.origin+"/api/pair", bytes.NewReader(body))
	if err != nil {
		return result, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", r.origin)
	if (action == "create" || action == "turn") && r.origin == webOrigin {
		if access := os.Getenv("POCKETDIVE_TURN_ACCESS"); len(access) == 64 {
			req.Header.Set("X-Pocketdive-Host", access)
		}
	}
	resp, err := r.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return result, ctx.Err()
		}
		return result, signalUnavailable
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		if resp.StatusCode == http.StatusGone || resp.StatusCode == http.StatusRequestTimeout || resp.StatusCode >= 500 {
			return result, signalUnavailable
		}
		if resp.StatusCode == http.StatusTooManyRequests && action == "turn" {
			return result, errTurnWait
		}
		return result, pairingFailed
	}
	err = json.NewDecoder(io.LimitReader(resp.Body, 64000)).Decode(&result)
	return result, err
}
func (r *pocketRoom) end() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _ = r.api(ctx, "end", "", "")
}
func (r *pocketRoom) read(ctx context.Context, slot string, to any) error {
	for retries, misses := 0, 0; ; {
		delay := 650 * time.Millisecond
		result, err := r.api(ctx, "read", slot, "")
		if err != nil {
			retries++
			if !errors.Is(err, signalUnavailable) || retries > 5 {
				return pairingFailed
			}
		} else {
			retries = 0
			if result.Box != "" {
				return r.open(slot, result.Box, to)
			}
			delay = readDelay(r.resume, slot, misses)
			misses++
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
	}
}
func (r *pocketRoom) open(slot, box string, to any) error {
	data, err := base64.StdEncoding.DecodeString(box)
	if err != nil || len(data) < 28 {
		return pairingFailed
	}
	plain, err := r.box.Open(nil, data[:12], data[12:], []byte(slot))
	if err != nil {
		return pairingFailed
	}
	return json.Unmarshal(plain, to)
}
func (r *pocketRoom) seal(slot string, value any) (string, error) {
	raw, err := json.Marshal(value)
	if err != nil {
		return "", err
	}
	iv := make([]byte, 12)
	rand.Read(iv)
	data := r.box.Seal(iv, iv, raw, []byte(slot))
	return base64.StdEncoding.EncodeToString(data), nil
}
func (r *pocketRoom) offer(ctx context.Context, nonce string, desc *webrtc.SessionDescription, ice []webrtc.ICEServer, resume bool) error {
	value := map[string]any{"nonce": nonce, "offer": desc}
	if len(ice) > 0 {
		value["iceServers"] = ice
	}
	if resume {
		value["fastRetry"] = true
	}
	ciphertext, err := r.seal("offer", value)
	if err != nil {
		return err
	}
	// A freshly created room can be briefly missing on a different cache
	// instance. Repeat only this identical, idempotent encrypted write.
	// Never extend the handshake, replace the room or retry a denied write.
	for attempt := 0; ; attempt++ {
		_, err = r.api(ctx, "send", "offer", ciphertext)
		if !errors.Is(err, signalUnavailable) || attempt >= 3 {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt+1) * 450 * time.Millisecond):
		}
	}
}

// macOS can advertise several global IPv6 addresses on the same interface.
// WebKit can stop responding on one of those paths after initial checks but
// before ICE nomination. Offer the OS-selected public IPv6 source alongside
// IPv4 and private routes. A UDP connect asks the kernel for the source
// without sending a packet to the documentation-only destination.
func preferredV6() net.IP {
	conn, err := net.DialUDP("udp6", nil, &net.UDPAddr{IP: net.ParseIP("2001:db8::1"), Port: 3478})
	if err != nil {
		return nil
	}
	defer conn.Close()
	ip := conn.LocalAddr().(*net.UDPAddr).IP
	if !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return nil
	}
	return ip
}

func usableLocalIP(ip, preferred net.IP) bool {
	return preferred == nil || ip.To4() != nil || ip.IsPrivate() || ip.Equal(preferred)
}

var cloudflareICE = regexp.MustCompile(`^(stun:stun[.]cloudflare[.]com:(443|3478)|turns?:turn[.]cloudflare[.]com:(80|443|3478|5349)([?]transport=(udp|tcp))?)$`)

// The two relay URLs worth keeping from the pairing service's reply. The reply lists about eight
// (UDP, TCP and TLS on four ports). Each one the phone is told about costs it an allocation
// and extra candidate pairs, and these two cover the open network (UDP 3478) and the networks
// that only allow TLS on 443.
const (
	turnUDPURL = "turn:turn.cloudflare.com:3478?transport=udp"
	turnTLSURL = "turns:turn.cloudflare.com:443?transport=tcp"
)

// trimTURN keeps at most one turnUDPURL and one turnTLSURL across all servers (the first server
// that lists one keeps it, with its own credentials) and drops every other turn/turns URL.
// STUN URLs pass through. A server left with no URL is dropped. It never invents a URL and never
// modifies its input. It does not validate: negotiate checks the whole reply against
// cloudflareICE first.
func trimTURN(servers []webrtc.ICEServer) []webrtc.ICEServer {
	var out []webrtc.ICEServer
	seenUDP, seenTLS := false, false
	for _, server := range servers {
		var urls []string
		for _, url := range server.URLs {
			switch {
			case url == turnUDPURL:
				if seenUDP {
					continue
				}
				seenUDP = true
			case url == turnTLSURL:
				if seenTLS {
					continue
				}
				seenTLS = true
			case strings.HasPrefix(url, "turn:") || strings.HasPrefix(url, "turns:"):
				continue
			}
			urls = append(urls, url)
		}
		if len(urls) == 0 {
			continue
		}
		server.URLs = urls
		out = append(out, server)
	}
	return out
}

func hasRelayURL(servers []webrtc.ICEServer) bool {
	for _, server := range servers {
		for _, url := range server.URLs {
			if strings.HasPrefix(url, "turn:") || strings.HasPrefix(url, "turns:") {
				return true
			}
		}
	}
	return false
}

// usableInterface is the ICE interface filter. Bridges and VM networks (bridge100, vmnet8, ...)
// only add host candidates the phone can never reach, and every one adds pairs to check and a
// STUN lookup to wait for. utun stays: a Tailscale address is a real private path when the
// iPhone is on the same tailnet (for example on cellular), and system utun interfaces carry only
// link-local IPv6 that the IP filter already drops. STUN and TURN go out on the default route,
// so utun is never needed for server-reflexive or relay candidates; it only costs one host
// candidate.
func usableInterface(name string) bool {
	return !strings.HasPrefix(name, "bridge") && !strings.HasPrefix(name, "vmnet")
}

// gatherMaxWait is the longest negotiate waits for ICE gathering before it sends the offer.
// The phone answers with a full SDP and no trickle, so the offer carries whatever was gathered by
// then. Most of the time gatherEnough ends the wait much sooner.
var gatherMaxWait = 1500 * time.Millisecond

// gatherEnough says the offer already has what a connection needs: a host candidate, a
// server-reflexive one, and a relay one when TURN servers were configured. Peer-reflexive
// candidates are learned from the peer and never count.
func gatherEnough(counts map[string]int, wantRelay bool) bool {
	return counts["host"] >= 1 && counts["srflx"] >= 1 && (!wantRelay || counts["relay"] >= 1)
}

// gatherEnoughFor is gatherEnough with the relay-only policy: ICE then gathers nothing but
// relay candidates, so a relay candidate is all there is to wait for.
func gatherEnoughFor(counts map[string]int, wantRelay, relayOnly bool) bool {
	if relayOnly {
		return counts["relay"] >= 1
	}
	return gatherEnough(counts, wantRelay)
}

// waitForGather returns "complete", "enough" or "timeout", whichever happens first.
func waitForGather(ctx context.Context, complete, enough <-chan struct{}, max time.Duration) (string, error) {
	timer := time.NewTimer(max)
	defer timer.Stop()
	select {
	case <-complete:
		return "complete", nil
	case <-enough:
		return "enough", nil
	case <-timer.C:
		return "timeout", nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

// validateTURNReply checks every URL of the pairing service's reply against the Cloudflare
// allowlist and returns the URL count. One bad URL fails the whole reply, whether or not
// trimTURN would have dropped it.
func validateTURNReply(servers []webrtc.ICEServer) (int, error) {
	urls := 0
	for _, server := range servers {
		for _, url := range server.URLs {
			if !cloudflareICE.MatchString(url) {
				trace("turn rejected: unexpected server url")
				return 0, pairingFailed
			}
			urls++
		}
	}
	return urls, nil
}

// gatherTally counts gathered candidate types from concurrent OnICECandidate callbacks and
// closes its enough channel exactly once, when the offer has what a connection needs.
type gatherTally struct {
	mu        sync.Mutex
	counts    map[string]int
	wantRelay bool
	relayOnly bool
	signalled bool
	enough    chan struct{}
}

func newGatherTally(wantRelay, relayOnly bool) *gatherTally {
	return &gatherTally{counts: map[string]int{}, wantRelay: wantRelay, relayOnly: relayOnly, enough: make(chan struct{})}
}

func (g *gatherTally) add(typ string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.counts[typ]++
	if !g.signalled && gatherEnoughFor(g.counts, g.wantRelay, g.relayOnly) {
		g.signalled = true
		close(g.enough)
	}
}

// awaitGather waits for ICE gathering and traces the single `gather wait` line.
func awaitGather(ctx context.Context, complete <-chan struct{}, tally *gatherTally, max time.Duration) error {
	start := time.Now()
	how, err := waitForGather(ctx, complete, tally.enough, max)
	if err != nil {
		return err
	}
	trace("gather wait %s after %dms", how, time.Since(start).Milliseconds())
	return nil
}

func (r *pocketRoom) negotiate(ctx context.Context, qr string, bind func(*webrtc.PeerConnection) error, forceTURN bool) (*webrtc.PeerConnection, error) {
	r.resume = qr == ""
	created, e := r.api(ctx, "create", "", "")
	if e != nil {
		return nil, e
	}
	if qr != "" {
		// The code is printed first so the menu has it when the QR appears.
		r.code = newPairCode()
		emit("code", r.code)
		emit("pocket", qr)
	}
	var nonce string
	// A saved wake can outlive the phone attempt while the Mac is locked.
	// Leave the rest of the 25s budget for a live peer, not an empty room.
	hello := ctx
	if qr == "" {
		var cancel context.CancelFunc
		hello, cancel = context.WithTimeout(ctx, 9*time.Second)
		defer cancel()
	}
	if r.read(hello, "hello", &nonce) != nil || len(nonce) != 64 {
		trace("pairing hello missing or invalid")
		return nil, pairingFailed
	}
	if _, e := hex.DecodeString(nonce); e != nil {
		return nil, pairingFailed
	}
	if qr != "" {
		emit("pairing", "1")
	}
	servers := []webrtc.ICEServer{{URLs: []string{"stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"}}}
	var extra []webrtc.ICEServer
	if !created.Turn {
		trace("turn not granted")
	} else {
		reply, err := r.api(ctx, "turn", "", "")
		if errors.Is(err, errTurnWait) {
			// A newly written hello can take a moment to reach the serving instance.
			select {
			case <-time.After(900 * time.Millisecond):
			case <-ctx.Done():
				return nil, ctx.Err()
			}
			reply, err = r.api(ctx, "turn", "", "")
		}
		if err == nil {
			urls, verr := validateTURNReply(reply.ICEServers)
			if verr != nil {
				return nil, verr
			}
			extra = append(extra, reply.ICEServers...)
			// Every URL was checked above; only now drop the ones the phone does not need.
			extra = trimTURN(extra)
			trace("turn servers=%d urls=%d", len(extra), urls)
		} else {
			trace("turn unavailable: %s", errKind(err))
		}
	}
	var settings webrtc.SettingEngine
	preferred := preferredV6()
	settings.SetIPFilter(func(ip net.IP) bool { return usableLocalIP(ip, preferred) })
	settings.SetInterfaceFilter(usableInterface)
	// Safari can advertise disposable .local names. Accept incoming peer-reflexive
	// candidates without racing a multicast lookup for those names.
	settings.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	api := webrtc.NewAPI(webrtc.WithSettingEngine(settings))
	config := webrtc.Configuration{ICEServers: append(servers, extra...)}
	if forceTURN {
		// A reply with only STUN servers cannot satisfy a relay-only policy.
		if !hasRelayURL(extra) {
			return nil, pairingFailed
		}
		config.ICETransportPolicy = webrtc.ICETransportPolicyRelay
	}
	pc, e := api.NewPeerConnection(config)
	if e != nil {
		return nil, e
	}
	traceTransports(pc)
	success := false
	defer func() {
		if !success {
			_ = pc.Close()
		}
	}()
	if e = bind(pc); e != nil {
		return nil, e
	}
	desc, e := pc.CreateOffer(nil)
	if e != nil {
		return nil, e
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	tally := newGatherTally(hasRelayURL(extra), forceTURN)
	// Registered before SetLocalDescription starts gathering. Completion has its own handler
	// (GatheringCompletePromise), so the nil end-of-candidates marker needs nothing here.
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c != nil {
			tally.add(c.Typ.String())
		}
	})
	if e = pc.SetLocalDescription(desc); e != nil {
		return nil, e
	}
	if e = awaitGather(ctx, gathered, tally, gatherMaxWait); e != nil {
		return nil, e
	}
	if e = r.offer(ctx, nonce, pc.LocalDescription(), extra, qr == ""); e != nil {
		return nil, e
	}
	trace("pairing offer posted")
	var answer pocketAnswer
	if r.read(ctx, "answer", &answer) != nil || answer.Nonce != nonce || answer.Answer.Type != webrtc.SDPTypeAnswer {
		return nil, pairingFailed
	}
	if e = pc.SetRemoteDescription(answer.Answer); e != nil {
		return nil, e
	}
	traceCandidates(pc.LocalDescription().SDP, answer.Answer.SDP)
	r.native = answer.Native
	r.repeats = answer.Repeats
	r.entry = answer.Entry
	r.fastRetry = qr == "" && answer.FastRetry
	r.device = cleanName(answer.Device)
	success = true
	return pc, nil
}
