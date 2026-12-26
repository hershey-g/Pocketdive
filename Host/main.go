// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"os"
	"runtime"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/gorilla/websocket"
	qr "github.com/skip2/go-qrcode"
	"github.com/zalando/go-keyring"
)

type Identity struct {
	Cert, Key []byte
	Token     string
}
type Event struct {
	Op      string
	X, Y    float64
	Text    string
	XR      string `json:"xr,omitempty"`
	Pairhop int    `json:"pairhop,omitempty"`
	Routes  int    `json:"routes,omitempty"`
}
type Host struct {
	token         string
	demo          bool
	secondDisplay bool
	routes        []netip.Addr
	busy          atomic.Bool
}

var panel bool

func emit(event string, value any) {
	if panel {
		fmt.Printf("%s %v\n", event, value)
	}
}

var b64 = base64.RawURLEncoding

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
func identity(demo, reset bool) Identity {
	const service = "local.pocketdive.host"
	var id Identity
	if !demo && !reset {
		s, e := keyring.Get(service, "identity")
		if e == nil {
			check(json.Unmarshal([]byte(s), &id))
			return id
		}
		if !errors.Is(e, keyring.ErrNotFound) {
			check(e)
		}
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(err)
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Pocketdive"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(5, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	id.Cert, err = x509.CreateCertificate(rand.Reader, cert, cert, key.Public(), key)
	check(err)
	id.Key, err = x509.MarshalECPrivateKey(key)
	check(err)
	secret := make([]byte, 32)
	_, err = rand.Read(secret)
	check(err)
	id.Token = b64.EncodeToString(secret)
	if !demo {
		s, e := json.Marshal(id)
		check(e)
		check(keyring.Set(service, "identity", string(s)))
	}
	return id
}
func main() {
	address := flag.String("ip", "", "Private IPv4 address of this computer")
	pair := flag.Bool("pair", false, "Show the private pairing QR code")
	reset := flag.Bool("reset", false, "Replace identity and revoke all phones")
	demo := flag.Bool("demo", false, "Loopback simulator with synthetic frames and no desktop permissions")
	secondDisplay := flag.Bool("second-display", false, "Allow any paired device to request the first extended display")
	flag.BoolVar(&panel, "panel", false, "Private menu bar pipe")
	webVoice := flag.Bool("web-voice", false, "A single approved browser audio session on loopback")
	syncVoice := flag.Bool("sync-voice", false, "Confirm Skydive microphone state through the Mac app")
	viewOnly := flag.Bool("no-voice", false, "Allow screens and camera only")
	pocket := flag.Bool("pocket", false, "One-time menu bar QR for Safari")
	local := flag.Bool("local-pair", false, "Use the localhost signaling endpoint in demo mode only")
	displays := flag.String("displays", "0", "Approved display IDs from the Mac menu")
	trusted := flag.Bool("trusted", false, "With -pocket: wait for the trusted iPhone (key arrives on stdin)")
	forget := flag.Bool("forget", false, "One-shot: tell the trusted iPhone this Mac forgot it (key arrives on stdin)")
	flag.Parse()
	if *forget {
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		err := runForget(ctx, os.Stdin, pocketOrigin(*demo && *local))
		cancel()
		if err != nil {
			// -forget never runs with -panel, so emit prints nothing here: the
			// exit status is the whole answer, and the Mac reads only that.
			emit("error", "forget")
			os.Exit(1)
		}
		return
	}
	mode := "remote"
	switch {
	case *pocket && *trusted:
		mode = "trusted"
	case *pocket:
		mode = "pocket"
	}
	trace("launch mode=%s pid=%d displays=%d", mode, os.Getpid(), strings.Count(*displays, ",")+1)
	if !trustedFlagsOK(*pocket, *trusted) {
		fmt.Fprintln(os.Stderr, "-trusted requires -pocket")
		os.Exit(2)
	}
	if *pocket && *trusted {
		// A missing or malformed key is fatal. Nothing else is printed.
		if runPocketTrusted(*demo, *local, *displays, *viewOnly, *syncVoice) != nil {
			emit("error", "trust")
			os.Exit(1)
		}
		return
	}
	if *pocket {
		if runPocket(*demo, *local, *displays, *viewOnly, *syncVoice) != nil {
			emit("error", "pair")
		}
		return
	}
	if *webVoice {
		check(runWebVoice(*demo))
		return
	}
	if panel {
		// The app owns this helper. Exit if its control pipe disappears.
		go func() {
			in := bufio.NewScanner(os.Stdin)
			for in.Scan() {
				if !acceptPairhopDecision(in.Text()) {
					acceptPairhopSkydiveStatus(in.Text())
				}
			}
			os.Exit(0)
		}()
	}
	// The demo stays on loopback unless a test names an address with -ip.
	if *demo && *address == "" {
		*address = "127.0.0.1"
	}
	ip := net.ParseIP(*address)
	_, vpn, _ := net.ParseCIDR("100.64.0.0/10")
	if ip.To4() == nil || !(*demo || ip.IsPrivate() || vpn.Contains(ip)) {
		fmt.Println("Specify -ip and a private address assigned to this machine. Available addresses:")
		addrs, _ := net.InterfaceAddrs()
		for _, a := range addrs {
			p, _, _ := net.ParseCIDR(a.String())
			if p.To4() != nil && (p.IsPrivate() || vpn.Contains(p)) {
				fmt.Println(p)
			}
		}
		return
	}
	id := identity(*demo, *reset)
	key, e := x509.ParseECPrivateKey(id.Key)
	check(e)
	primary, _ := netip.AddrFromSlice(ip.To4())
	conf := &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{{Certificate: [][]byte{id.Cert}, PrivateKey: key}}}
	lns, listening, e := listenAll(listenAddrs(primary, interfaceAddrs()), "49721", conf)
	check(e)
	addr := lns[0].Addr().String()
	name, _ := os.Hostname()
	name = strings.TrimSuffix(name, ".local")
	if *demo {
		name = "Test Mac"
	}
	if *pair || *demo || panel {
		invite := r1Invite(primary, runtime.GOOS, name, sha256.Sum256(id.Cert), id.Token)
		if !*demo && !panel {
			q, e := qr.New(invite, qr.Medium)
			check(e)
			fmt.Print(q.ToSmallString(true))
			fmt.Println("Private invitation. Anyone with this code can view the display and send voice until reset.")
			if *secondDisplay && runtime.GOOS == "darwin" {
				fmt.Println("Second display sharing is on for any paired device.")
			}
		}
		if panel {
			emit("ready", invite)
		} else {
			fmt.Println(invite)
		}
	}
	log.Println("Pairhop on", addr, "· Ctrl+C to stop")
	srv := http.Server{Handler: &Host{token: id.Token, demo: *demo, secondDisplay: *secondDisplay, routes: listening}, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 8192}
	for _, l := range lns[1:] {
		log.Println("Pairhop also on", l.Addr(), "(Tailscale)")
		go func(l net.Listener) { log.Print(srv.Serve(l)) }(l)
	}
	check(srv.Serve(lns[0]))
}

type displayMode int

const (
	mainDisplay displayMode = iota
	secondDisplay
	bothDisplays
)

type frameRequest struct {
	mode          displayMode
	detail        bool
	xr            bool
	exactSecond   uint32
	actualDisplay *uint32
}

func (h *Host) allowsSecondDisplay() bool {
	return runtime.GOOS == "darwin" && (h.demo || h.secondDisplay)
}

func (h *Host) captureFrame(request frameRequest, grabPrivate func(frameRequest, bool) ([]byte, int)) ([]byte, int) {
	allowSecond := h.allowsSecondDisplay() || request.exactSecond != 0
	if h.demo {
		return demoFrame(request, allowSecond)
	}
	if request.actualDisplay == nil && !request.xr && !request.detail && (request.mode == mainDisplay || !allowSecond) {
		return capture(), 1
	}
	return grabPrivate(request, allowSecond)
}

func demoFrame(request frameRequest, allowSecond bool) ([]byte, int) {
	count := 1
	if allowSecond {
		count = 2
		switch request.mode {
		case bothDisplays:
			return fakePair(request.detail), count
		case secondDisplay:
			return fakeDisplayPanel(.25, .7, request.detail, true), count
		}
	}
	return fakeDisplay(.5, .5, request.detail), count
}

func parseFrameRequest(text string, xr bool) frameRequest {
	switch text {
	case "second":
		return frameRequest{mode: secondDisplay, xr: xr}
	case "pair":
		return frameRequest{mode: bothDisplays, xr: xr}
	case "main-detail":
		return frameRequest{detail: true, xr: xr}
	case "second-detail":
		return frameRequest{mode: secondDisplay, detail: true, xr: xr}
	case "pair-detail":
		return frameRequest{mode: bothDisplays, detail: true, xr: xr}
	default:
		return frameRequest{xr: xr}
	}
}

const (
	frameWriteTimeout = 3 * time.Second
	frameReadTimeout  = 8 * time.Second
	detailReadTimeout = 20 * time.Second
)

func frameWriteBudget(request frameRequest, length int) time.Duration {
	if !request.detail {
		return frameWriteTimeout
	}
	// Detail JPEGs are capped at 8 MiB. Budget their send at about 5 Mbps
	// plus the ordinary allowance, with a ceiling inside the read deadline.
	const bytesPerSecond = 5 * 1024 * 1024 / 8
	return min(16*time.Second, frameWriteTimeout+time.Duration(length)*time.Second/bytesPerSecond)
}

func (h *Host) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/session" || r.Header.Get("Origin") != "" || len(h.token) != 43 || subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+h.token)) != 1 {
		http.Error(w, "Unauthorized", 401)
		return
	}
	if !h.busy.CompareAndSwap(false, true) {
		http.Error(w, "Already in use", 409)
		return
	}
	defer h.busy.Store(false)
	up := websocket.Upgrader{}
	c, e := up.Upgrade(w, r, nil)
	if e != nil {
		return
	}
	defer c.Close()
	if panel {
		addr, _, _ := net.SplitHostPort(r.RemoteAddr)
		emit("session", addr)
		defer emit("session", "-")
		c.SetPongHandler(func(v string) error {
			if len(v) == 8 {
				ms := time.Since(time.Unix(0, int64(binary.BigEndian.Uint64([]byte(v))))).Milliseconds()
				if ms >= 0 && ms < 30000 {
					emit("delay", ms)
				}
			}
			return nil
		})
	}
	log.Print("Session opened")
	defer log.Print("Session closed")
	if !h.demo {
		defer stopAudio()
	}
	c.SetReadLimit(8192)
	// Keep all application writes on the frame goroutine so the reader can
	// keep handling microphone packets and mute while a JPEG is in flight.
	writeNotice := func(message string) error {
		c.SetWriteDeadline(time.Now().Add(frameWriteTimeout))
		return c.WriteMessage(websocket.TextMessage, []byte(message))
	}
	sendFrame := func(request frameRequest, data []byte, displayCount int) error {
		c.SetWriteDeadline(time.Now().Add(frameWriteBudget(request, len(data))))
		if request.xr {
			status := []byte("XR1:1")
			if displayCount == 2 {
				status = []byte("XR1:2")
			}
			if err := c.WriteMessage(websocket.TextMessage, status); err != nil {
				return err
			}
		}
		return c.WriteMessage(websocket.BinaryMessage, data)
	}
	// Keep screen capture off the microphone path.
	frames := make(chan frameRequest, 1)
	notices := make(chan string, 8)
	done := make(chan struct{})
	joined := make(chan struct{})
	defer func() { close(done); c.Close(); <-joined }()
	ph := newPairhop(true, h.demo, func(reply string) {
		select {
		case notices <- reply:
		default:
			_ = c.Close()
		}
	})
	defer ph.end()
	go func() {
		defer close(joined)
		var next, ping time.Time
		for {
			select {
			case <-done:
				return
			case notice := <-notices:
				if writeNotice(notice) != nil {
					c.Close()
					return
				}
			case request := <-frames:
				if d := time.Until(next); d > 0 {
					time.Sleep(d)
				}
				select {
				case <-done:
					return
				default:
				}
				next = time.Now().Add(time.Second / 15)
				if panel && time.Now().After(ping) {
					ping = time.Now().Add(2 * time.Second)
					stamp := binary.BigEndian.AppendUint64(nil, uint64(time.Now().UnixNano()))
					if c.WriteControl(websocket.PingMessage, stamp, time.Now().Add(time.Second)) != nil {
						c.Close()
						return
					}
				}
				var actualDisplay uint32
				target, supportsPointer := ph.target()
				request.exactSecond = target
				if supportsPointer && !h.demo {
					request.actualDisplay = &actualDisplay
				}
				b, displayCount := h.captureFrame(request, capturePrivateFrame)
				if newTarget, _ := ph.target(); request.mode != mainDisplay && target != newTarget {
					// The local grant changed mid-capture. Never send that frame.
					// Use main for this reply and apply the new grant to the next request.
					request.mode = mainDisplay
					request.exactSecond = newTarget
					actualDisplay = 0
					b, _ = h.captureFrame(request, capturePrivateFrame)
					displayCount = 1
					actualDisplay = 0
				}
				if len(b) == 0 {
					emit("error", "screen")
					_ = writeNotice("Screen unavailable. Check screen recording access and restart the host.")
					c.Close()
					return
				}
				if sendFrame(request, b, displayCount) != nil {
					c.Close()
					return
				}
				ph.setPrivateShared(request.mode == bothDisplays, int(request.mode), actualDisplay, uint64(target))
			}
		}
	}()
	speaking := false
	// The Windows panel reports the mic as on only once audio reaches the cable.
	mic := micReport{afterPlay: runtime.GOOS == "windows"}
	routesSent := false
	xrClient := ""
	var meter, detailUntil time.Time
	for {
		deadline := time.Now().Add(frameReadTimeout)
		if detailUntil.After(deadline) {
			deadline = detailUntil
		}
		c.SetReadDeadline(deadline)
		k, data, e := c.ReadMessage()
		if e != nil {
			return
		}
		if k == websocket.BinaryMessage {
			if !speaking {
				continue
			}
			if len(data) < 2 || len(data)%2 != 0 {
				return
			}
			if !h.demo && !play(data) {
				stopAudio()
				speaking = false
				mic.stop()
				emit("voice", 0)
				emit("error", "audio")
				select {
				case notices <- "Audio unavailable. Check your virtual cable.":
				default:
				}
			} else {
				if mic.played() {
					emit("voice", 1)
				}
				if panel && time.Since(meter) > 75*time.Millisecond {
					meter = time.Now()
					emit("peak", audioPeak(data))
				}
			}
			continue
		}
		var v Event
		if json.Unmarshal(data, &v) != nil || !valid(v) {
			return
		}
		if v.Op == "pairhop" {
			if pairhopSupported() {
				ph.command(v.Text, time.Now())
			}
			continue
		}
		// Apply the menu host’s view/voice allowlist to every entry point.
		// Ignore well-formed legacy input without interrupting old viewers.
		if v.Op != "frame" && v.Op != "mic" && v.Op != "mute" {
			continue
		}
		if h.demo && v.Op != "frame" {
			log.Printf("simulated %s", v.Op)
		}
		switch v.Op {
		case "frame":
			if pairhopSupported() && v.Pairhop == 1 {
				ph.hello()
			}
			if v.Routes == 1 && !routesSent && len(h.routes) > 1 {
				routesSent = true
				select {
				case notices <- encodeRoutes(h.routes):
				default:
				}
			}
			metadata, updatedClient := xrFrameClient(xrClient, v.XR)
			if updatedClient != xrClient {
				xrClient = updatedClient
				emit("xr-client", xrClient)
			}
			request := parseFrameRequest(v.Text, metadata)
			select {
			case frames <- request:
				if request.detail {
					detailUntil = time.Now().Add(detailReadTimeout)
				}
			default:
			}
		case "mic":
			speaking = true
			if mic.start() {
				emit("voice", 1)
			}
		case "mute":
			emit("voice", 0)
			speaking = false
			mic.stop()
			if !h.demo {
				stopAudio()
			}
		}
	}
}

// micReport chooses when a turn is reported as on: at the request, or after
// the first successful playback.
type micReport struct{ afterPlay, sent bool }

func (m *micReport) start() bool { return !m.afterPlay }
func (m *micReport) stop()       { m.sent = false }
func (m *micReport) played() bool {
	if !m.afterPlay || m.sent {
		return false
	}
	m.sent = true
	return true
}

// Older XR viewers identify their hardware once. The iPhone can enter and leave
// Meta viewing while keeping the same authenticated connection.
func xrFrameClient(current, requested string) (metadata bool, updated string) {
	switch requested {
	case "aura", "android":
		if current == "" {
			return true, requested
		}
	case "ios", "meta":
		if current == "" || current == "ios" || current == "meta" {
			return true, requested
		}
	default:
		return false, current
	}
	return true, current
}

func valid(v Event) bool {
	switch v.Op {
	case "move", "click":
		return v.X >= 0 && v.X <= 1 && v.Y >= 0 && v.Y <= 1
	case "type":
		return len(v.Text) > 0 && len(v.Text) <= 1024 && utf8.ValidString(v.Text) && !strings.ContainsRune(v.Text, 0)
	case "pairhop":
		return len(v.Text) <= 96
	case "frame", "mic", "mute", "back", "enter":
		return true
	case "open", "voice":
		return runtime.GOOS == "darwin"
	}
	return false
}

const (
	demoWidth  = 800
	demoHeight = 500
	displayGap = 16
)

func fake(x, y float64) []byte {
	return fakeDisplay(x, y, false)
}

func fakeDisplay(x, y float64, detail bool) []byte {
	return fakeDisplayPanel(x, y, detail, false)
}

func fakeDisplayPanel(x, y float64, detail, secondary bool) []byte {
	scale := 1
	if detail {
		scale = 2
	}
	im := image.NewRGBA(image.Rect(0, 0, demoWidth*scale, demoHeight*scale))
	drawDemoDisplay(im, x, y, scale, secondary)
	return encodeDemoJPEG(im)
}

func fakePair(detail bool) []byte {
	scale := 1
	if detail {
		scale = 2
	}
	width, height := demoWidth*scale, demoHeight*scale
	right := width + displayGap*scale
	im := image.NewRGBA(image.Rect(0, 0, right+width, height))
	drawDemoDisplay(im.SubImage(image.Rect(0, 0, width, height)).(*image.RGBA), .5, .5, scale, false)
	drawDemoDisplay(im.SubImage(image.Rect(right, 0, right+width, height)).(*image.RGBA), .25, .7, scale, true)
	return encodeDemoJPEG(im)
}

func drawDemoDisplay(im *image.RGBA, x, y float64, scale int, secondary bool) {
	bounds := im.Bounds()
	for j := 0; j < bounds.Dy(); j++ {
		for i := 0; i < bounds.Dx(); i++ {
			pixel := color.RGBA{15, uint8(55 + j/(4*scale)), uint8(80 + i/(6*scale)), 255}
			if secondary {
				pixel.R, pixel.B = pixel.B, pixel.R
			}
			im.SetRGBA(bounds.Min.X+i, bounds.Min.Y+j, pixel)
		}
	}
	for j := 0; j < 12*scale; j++ {
		for i := 0; i < 12*scale; i++ {
			im.Set(bounds.Min.X+int(x*float64(bounds.Dx()-1))+i, bounds.Min.Y+int(y*float64(bounds.Dy()-1))+j, color.White)
		}
	}
}

func encodeDemoJPEG(im *image.RGBA) []byte {
	var b bytes.Buffer
	jpeg.Encode(&b, im, nil)
	return b.Bytes()
}
