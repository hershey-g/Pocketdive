// SPDX-License-Identifier: GPL-3.0-only

package panel

import (
	"net/netip"
	"strings"
	"testing"

	"pocketdive.local/host/cmd/pocketdive/internal/chatgpt"
)

func TestNetworks(t *testing.T) {
	for addr, want := range map[string]bool{"10.5.0.1": true, "192.168.2.1": true, "172.31.0.2": true, "100.127.255.254": true, "100.128.0.1": false, "169.254.1.1": false, "127.0.0.1": false, "0.0.0.0": false, "8.8.8.8": false, "fd00::1": false} {
		if Eligible(netip.MustParseAddr(addr)) != want {
			t.Error(addr)
		}
	}
}
func TestPanel(t *testing.T) {
	p := State{IP: "10.0.0.1"}
	key := strings.Repeat("A", 43)
	ready := "ready R1:" + p.IP + ":windows:UEM:" + key + ":" + key
	for _, bad := range []string{ready[:len(ready)-1], strings.Replace(ready, "windows", "darwin", 1), strings.Replace(ready, p.IP, "10.0.0.2", 1)} {
		if p.Receive(bad) || p.Invitation != "" {
			t.Fatal("accepted wrong invitation")
		}
	}
	if !p.Receive(ready) || "ready "+p.PairingLink() != ready || !p.Visible || strings.Contains(p.Status(), key) {
		t.Fatal("unexpected ready state")
	}
	if p.Status() != "Waiting for phone or headset" {
		t.Fatal("status names one device type")
	}
	p.Visible = false
	p.Receive("voice 0")
	if p.Visible || "ready "+p.PairingLink() != ready {
		t.Fatal("manual hide was lost or copy changed")
	}
	p.Visible = true
	p.Receive("session 10.0.0.2")
	if !p.Connected || p.PairingLink() != "" || p.Visible || p.Voice {
		t.Fatal("unsafe connection state")
	}
	p.Receive("voice 1")
	if !p.Voice {
		t.Fatal("missing voice")
	}
	p.Receive("session -")
	if p.Connected || p.Voice || p.Visible {
		t.Fatal("stale state")
	}
	p.Receive("error " + key)
	if strings.Contains(p.Status(), key) {
		t.Fatal("leaked pipe data")
	}
}

func TestChatRequestedOncePerViewer(t *testing.T) {
	p := State{IP: "10.0.0.1"}
	for _, line := range []string{"voice 1", "session -", "voice 1", "session 10.0.0.2", "voice 0", "error audio"} {
		p.Receive(line)
		if p.TakeChat() {
			t.Fatal("asked without playing mic:", line)
		}
	}
	p.Receive("voice 1")
	if !p.TakeChat() || p.TakeChat() {
		t.Fatal("want exactly one request")
	}
	p.Chat = chatgpt.Opened
	p.Receive("voice 0")
	p.Receive("voice 1")
	if p.TakeChat() || p.Chat != chatgpt.Opened {
		t.Fatal("repeated on the next unmute")
	}
	p.Receive("session -")
	if p.Chat != chatgpt.None {
		t.Fatal("stale guidance")
	}
	p.Receive("session 10.0.0.2")
	p.Receive("voice 1")
	if !p.TakeChat() {
		t.Fatal("new viewer was not served")
	}
}
