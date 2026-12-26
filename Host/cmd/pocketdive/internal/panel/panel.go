// SPDX-License-Identifier: GPL-3.0-only

package panel

import (
	"encoding/base64"
	"net/netip"
	"strings"

	"pocketdive.local/host/cmd/pocketdive/internal/chatgpt"
)

var tailnet = netip.MustParsePrefix("100.64.0.0/10")

func Eligible(ip netip.Addr) bool {
	return ip.Is4() && (ip.IsPrivate() || tailnet.Contains(ip))
}

type State struct {
	IP string

	Invitation                string
	Connected, Voice, Visible bool

	Problem string

	Chat      chatgpt.Result
	chatAsked bool
}

// TakeChat is true once per viewer connection, after the mic first plays.
func (p *State) TakeChat() bool {
	if p.chatAsked || !p.Connected || !p.Voice {
		return false
	}
	p.chatAsked = true
	return true
}

// RearmChat lets the next unmute ask again after a launch was cancelled.
func (p *State) RearmChat() { p.chatAsked = false }

func (p *State) PairingLink() string {
	if p.Connected {
		return ""
	}
	return p.Invitation
}

func (p *State) Status() string {
	switch {
	case p.Problem != "":
		return p.Problem
	case p.IP == "":
		return "Sharing is off"
	case p.Invitation == "":
		return "Starting host..."
	case !p.Connected:
		return "Waiting for phone or headset"
	case p.Voice:
		return "Connected   /   Microphone on"
	default:
		return "Connected   /   Microphone off"
	}
}

func validInvitation(s, ip string) bool {
	a := strings.Split(s, ":")
	if len(a) != 6 || a[0] != "R1" || a[1] != ip || a[2] != "windows" {
		return false
	}
	for i, field := range a[3:] {
		data, err := base64.RawURLEncoding.DecodeString(field)
		if err != nil || len(data) == 0 || (i > 0 && len(data) != 32) {
			return false
		}
	}
	return true
}

// Only consume known status fields. Never put pipe text in a label or log.
func (p *State) Receive(line string) bool {
	op, value, _ := strings.Cut(line, " ")
	switch op {
	case "ready":
		if p.Invitation != "" || !validInvitation(value, p.IP) {
			return false
		}
		p.Invitation = value
		p.Visible = !p.Connected
	case "session":
		p.Connected = value != "-"
		p.Voice = false
		p.Visible = false
		p.Chat, p.chatAsked = chatgpt.None, false
		if p.Connected {
			p.Problem = ""
		}
	case "voice":
		p.Voice = p.Connected && value == "1"
		if p.Voice {
			p.Problem = ""
		}
	case "error":
		if value == "audio" {
			p.Problem = "Mic off. Check VB-CABLE."
		}
		if value == "screen" {
			p.Problem = "Display unavailable. Reconnect."
		}
	}
	return true
}
