// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"fmt"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var pairhopSerial atomic.Uint64
var activePairhop sync.Map // authenticated transport session ID -> *pairhopSession

func pairhopSupported() bool { return panel && runtime.GOOS == "darwin" }

type pairhopSession struct {
	mu                       sync.Mutex
	id                       uint64
	private, demo            bool
	control                  bool
	pending                  string
	skydive                  string
	secondID                 uint32
	secondKind               string
	shared                   map[int]uint32
	lastRequest, lastPointer time.Time
	lastMove                 time.Time
	reply                    func(string)
	event                    func(string, any)
	activeDisplay            func(uint32) bool
}

func newPairhop(private, demo bool, reply func(string)) *pairhopSession {
	return &pairhopSession{
		private: private, demo: demo, reply: reply, event: emit, activeDisplay: pairhopDisplayActive,
	}
}

func (p *pairhopSession) hello() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.id != 0 {
		return
	}
	p.id = pairhopSerial.Add(1)
	activePairhop.Store(p.id, p)
	p.event("ph-start", p.id)
	p.reply("PH1:ready")
	if p.private {
		p.skydive = "idle"
		p.reply("PH1:skydive:idle")
	}
}

func (p *pairhopSession) end() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.id != 0 {
		activePairhop.Delete(p.id)
		p.event("ph-end", p.id)
		p.id = 0
		p.control = false
		p.pending = ""
		p.skydive = ""
		p.secondID = 0
		p.secondKind = ""
		p.shared = nil
		p.lastRequest = time.Time{}
		p.lastPointer = time.Time{}
		p.lastMove = time.Time{}
	}
}

func (p *pairhopSession) setPrivateShared(watchOnly bool, display int, id uint32, revision uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.shared = nil
	if watchOnly || id == 0 || (display == 1 && revision != uint64(p.secondID)) {
		return
	}
	p.shared = map[int]uint32{display: id}
}

func (p *pairhopSession) markShared(display int, id uint32) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.shared == nil {
		p.shared = make(map[int]uint32)
	}
	p.shared[display] = id
}

func (p *pairhopSession) target() (uint32, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.secondID, p.id != 0
}

func fieldsPairhop(text string) []string {
	if len(text) == 0 || len(text) > 96 {
		return nil
	}
	for _, c := range []byte(text) {
		if c < ' ' || c > '~' {
			return nil
		}
	}
	fields := strings.Split(text, " ")
	for _, f := range fields {
		if f == "" {
			return nil
		}
	}
	return fields
}

func pairhopInt(text string, min, max int) (int, bool) {
	n, err := strconv.Atoi(text)
	return n, err == nil && n >= min && n <= max && strconv.Itoa(n) == text
}

type pairhopPointer struct {
	action string
	index  int
	values []int
}

func parsePairhopPointer(fields []string) (pairhopPointer, bool) {
	p := pairhopPointer{}
	if len(fields) < 4 {
		return p, false
	}
	p.action = fields[0]
	want := 0
	switch p.action {
	case "tap", "move":
		want = 4
	case "scroll":
		want = 5
	case "drag":
		want = 6
	default:
		return p, false
	}
	if len(fields) != want {
		return p, false
	}
	index, ok := pairhopInt(fields[1], 0, 15)
	if !ok {
		return p, false
	}
	p.index = index
	for n, arg := range fields[2:] {
		min, max := 0, 10000
		if p.action == "scroll" && n == 2 {
			min, max = -10, 10
		}
		v, ok := pairhopInt(arg, min, max)
		if !ok || (min < 0 && v == 0) {
			return p, false
		}
		p.values = append(p.values, v)
	}
	return p, true
}

func (p *pairhopSession) command(text string, now time.Time) {
	fields := fieldsPairhop(text)
	if len(fields) == 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.id == 0 {
		return
	}
	if text == "release control" {
		p.releaseControl()
		p.reply("PH1:control:off")
		return
	}
	if len(fields) == 2 && fields[0] == "request" {
		kind := fields[1]
		if kind != "control" && !(p.private && (kind == "second" || kind == "virtual")) {
			return
		}
		// The original prompt will answer a repeat of the pending request.
		if p.pending == kind {
			return
		}
		if kind == "control" && p.control {
			p.reply("PH1:control:on")
			return
		}
		if p.pending != "" || now.Sub(p.lastRequest) < time.Second {
			p.reply("PH1:" + kind + ":off")
			return
		}
		if kind != "control" && p.releaseControl() {
			p.reply("PH1:control:off")
		}
		p.lastRequest = now
		p.pending = kind
		p.event("ph-request", fmt.Sprintf("%d %s", p.id, kind))
		return
	}
	point, ok := parsePairhopPointer(fields)
	// Move is for the approved native menu viewer only, never private R1.
	if point.action == "move" && p.private {
		return
	}
	id := p.shared[point.index]
	if !ok || !p.control || p.demo || id == 0 || !p.activeDisplay(id) {
		return
	}
	// Moves are limited on their own so a stream of them never drops a click.
	last := &p.lastPointer
	if point.action == "move" {
		last = &p.lastMove
	}
	if now.Sub(*last) < time.Second/30 {
		return
	}
	*last = now
	message := fmt.Sprintf("%d %s %d", p.id, point.action, id)
	for _, v := range point.values {
		message += " " + strconv.Itoa(v)
	}
	p.event("ph-pointer", message)
}

func (p *pairhopSession) releaseControl() bool {
	if !p.control && p.pending != "control" {
		return false
	}
	if p.pending == "control" {
		p.pending = ""
	}
	p.control = false
	p.event("ph-release", fmt.Sprintf("%d control", p.id))
	return true
}

// Skydive state is reported by the Mac app, never accepted from a viewer.
func acceptPairhopSkydiveStatus(line string) {
	if !strings.HasPrefix(line, "ph-skydive ") {
		return
	}
	fields := fieldsPairhop(line)
	if len(fields) != 3 {
		return
	}
	id, err := strconv.ParseUint(fields[1], 10, 64)
	if err != nil || id == 0 || strconv.FormatUint(id, 10) != fields[1] {
		return
	}
	state := fields[2]
	switch state {
	case "idle", "starting", "listening", "unconfirmed":
	default:
		return
	}
	session, exists := activePairhop.Load(id)
	if !exists {
		return
	}
	p := session.(*pairhopSession)
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.private || p.id != id || p.skydive == state {
		return
	}
	p.skydive = state
	p.reply("PH1:skydive:" + state)
}

// Lines arrive only from the owning Mac app's stdin.
func acceptPairhopDecision(line string) bool {
	if !strings.HasPrefix(line, "ph-decision ") {
		return false
	}
	f := fieldsPairhop(line)
	if len(f) < 4 || len(f) > 5 {
		return true
	}
	id, err := strconv.ParseUint(f[1], 10, 64)
	if err != nil || id == 0 || strconv.FormatUint(id, 10) != f[1] {
		return true
	}
	allow := f[3] == "1"
	if !allow && f[3] != "0" {
		return true
	}
	kind := f[2]
	if kind != "control" && kind != "second" && kind != "virtual" {
		return true
	}
	var display uint32
	if allow && kind != "control" {
		if len(f) != 5 {
			return true
		}
		raw, err := strconv.ParseUint(f[4], 10, 32)
		if err != nil || raw == 0 || strconv.FormatUint(raw, 10) != f[4] {
			return true
		}
		display = uint32(raw)
	} else if len(f) != 4 {
		return true
	}
	if session, ok := activePairhop.Load(id); ok {
		session.(*pairhopSession).decision(id, kind, allow, display)
	}
	return true
}

func (p *pairhopSession) decision(id uint64, kind string, allow bool, display uint32) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.id != id || (!p.private && kind != "control") {
		return
	}
	if allow && p.pending != kind {
		return
	}
	if !allow && p.pending != kind && !(kind == "control" && p.control) && p.secondKind != kind {
		return
	}
	if p.pending == kind {
		p.pending = ""
	}
	if kind == "control" {
		p.control = allow
	} else if allow {
		if p.secondKind != "" && p.secondKind != kind {
			p.reply("PH1:" + p.secondKind + ":off")
		}
		p.secondKind = kind
		p.secondID = display
		p.shared = nil
	} else if p.secondKind == kind {
		p.secondKind = ""
		p.secondID = 0
		p.shared = nil
	}
	value := "off"
	if allow {
		value = "on"
	}
	p.reply("PH1:" + kind + ":" + value)
}
