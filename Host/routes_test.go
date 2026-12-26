// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"crypto/tls"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func addr(s string) netip.Addr { return netip.MustParseAddr(s) }

func TestListenAddrsAddsTailnetOnTunnelOnly(t *testing.T) {
	wifi := addr("192.168.1.20")
	for _, c := range []struct {
		name  string
		local []localAddr
		want  []netip.Addr
	}{
		{"no tailscale", []localAddr{{"en0", wifi}, {"lo0", addr("127.0.0.1")}}, []netip.Addr{wifi}},
		{"mac utun", []localAddr{{"en0", wifi}, {"utun4", addr("100.115.184.13")}}, []netip.Addr{wifi, addr("100.115.184.13")}},
		{"windows", []localAddr{{"Tailscale", addr("100.64.0.1")}}, []netip.Addr{wifi, addr("100.64.0.1")}},
		{"linux", []localAddr{{"tailscale0", addr("100.127.255.254")}}, []netip.Addr{wifi, addr("100.127.255.254")}},
		{"carrier CGNAT on Wi-Fi is not a tailnet", []localAddr{{"en0", addr("100.72.1.2")}}, []netip.Addr{wifi}},
		{"outside 100.64/10 on utun", []localAddr{{"utun2", addr("100.128.0.1")}, {"utun3", addr("100.63.255.255")}}, []netip.Addr{wifi}},
		{"never unspecified", []localAddr{{"utun1", addr("0.0.0.0")}}, []netip.Addr{wifi}},
		{"ipv6 ignored", []localAddr{{"utun4", addr("fd7a:115c:a1e0::1")}}, []netip.Addr{wifi}},
		{"only one tailnet", []localAddr{{"utun4", addr("100.100.1.1")}, {"utun5", addr("100.100.1.2")}}, []netip.Addr{wifi, addr("100.100.1.1")}},
		{"mapped v4", []localAddr{{"utun4", netip.AddrFrom16(addr("100.100.1.1").As16())}}, []netip.Addr{wifi, addr("100.100.1.1")}},
	} {
		if got := listenAddrs(wifi, c.local); !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}

func TestListenAddrsPrimaryTailnetIsNotRepeated(t *testing.T) {
	ts := addr("100.115.184.13")
	got := listenAddrs(ts, []localAddr{{"utun4", ts}})
	if !reflect.DeepEqual(got, []netip.Addr{ts}) {
		t.Fatalf("got %v", got)
	}
}

func TestListenAddrsDemoStaysOnLoopback(t *testing.T) {
	got := listenAddrs(addr("127.0.0.1"), []localAddr{{"utun4", addr("100.100.1.1")}})
	if !reflect.DeepEqual(got, []netip.Addr{addr("127.0.0.1")}) {
		t.Fatalf("got %v", got)
	}
}

func TestInterfaceAddrsNeverListsUnspecified(t *testing.T) {
	for _, a := range interfaceAddrs() {
		if a.ip.IsUnspecified() || !a.ip.Is4() {
			t.Fatalf("unexpected %v on %s", a.ip, a.iface)
		}
	}
}

func TestR1InviteShapeIsUnchanged(t *testing.T) {
	var pin [32]byte
	token := strings.Repeat("t", 43)
	invite := r1Invite(addr("192.168.1.20"), "darwin", "Mac", pin, token)
	fields := strings.Split(invite, ":")
	if len(fields) != 6 || fields[0] != "R1" || fields[1] != "192.168.1.20" || fields[5] != token {
		t.Fatalf("invite %q", invite)
	}
}

func TestEncodeRoutes(t *testing.T) {
	got := encodeRoutes([]netip.Addr{addr("192.168.1.20"), addr("100.115.184.13")})
	if got != "XR1:via:192.168.1.20,100.115.184.13" {
		t.Fatal(got)
	}
}

func readSession(t *testing.T, conn *websocket.Conn, n int) (texts []string, frames int) {
	t.Helper()
	for range n {
		conn.SetReadDeadline(time.Now().Add(3 * time.Second))
		kind, data, err := conn.ReadMessage()
		if err != nil {
			t.Fatal(err)
		}
		if kind == websocket.BinaryMessage {
			frames++
		} else if t := string(data); t == "XR1:1" || t == "XR1:2" {
			texts = append(texts, "status")
		} else {
			texts = append(texts, string(data))
		}
	}
	return
}

func TestRoutesNoticeOnlyWhenAskedAndOnce(t *testing.T) {
	token := strings.Repeat("t", 43)
	routes := []netip.Addr{addr("192.168.1.20"), addr("100.115.184.13")}
	server := httptest.NewServer(&Host{demo: true, token: token, routes: routes})
	defer server.Close()
	header := http.Header{"Authorization": []string{"Bearer " + token}}

	// An old viewer never asks and never sees the notice.
	old, _, err := websocket.DefaultDialer.Dial("ws"+server.URL[4:]+"/session", header)
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := old.WriteJSON(Event{Op: "frame", XR: "android"}); err != nil {
			t.Fatal(err)
		}
		texts, frames := readSession(t, old, 2)
		if frames != 1 || len(texts) != 1 || texts[0] != "status" {
			t.Fatalf("old viewer got %v, %d frames", texts, frames)
		}
	}
	old.Close()
	time.Sleep(100 * time.Millisecond)

	conn, _, err := websocket.DefaultDialer.Dial("ws"+server.URL[4:]+"/session", header)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.WriteJSON(Event{Op: "frame", XR: "android", Routes: 1}); err != nil {
		t.Fatal(err)
	}
	texts, frames := readSession(t, conn, 3)
	if frames != 1 || !reflect.DeepEqual(texts, []string{"XR1:via:192.168.1.20,100.115.184.13", "status"}) &&
		!reflect.DeepEqual(texts, []string{"status", "XR1:via:192.168.1.20,100.115.184.13"}) {
		t.Fatalf("got %v, %d frames", texts, frames)
	}
	if err := conn.WriteJSON(Event{Op: "frame", XR: "android", Routes: 1}); err != nil {
		t.Fatal(err)
	}
	texts, frames = readSession(t, conn, 2)
	if frames != 1 || len(texts) != 1 || texts[0] != "status" {
		t.Fatalf("second ask got %v, %d frames", texts, frames)
	}
}

func TestRoutesNoticeSkippedWithOneAddress(t *testing.T) {
	token := strings.Repeat("t", 43)
	server := httptest.NewServer(&Host{demo: true, token: token, routes: []netip.Addr{addr("192.168.1.20")}})
	defer server.Close()
	conn, _, err := websocket.DefaultDialer.Dial("ws"+server.URL[4:]+"/session", http.Header{"Authorization": []string{"Bearer " + token}})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.WriteJSON(Event{Op: "frame", XR: "android", Routes: 1}); err != nil {
		t.Fatal(err)
	}
	texts, frames := readSession(t, conn, 2)
	if frames != 1 || len(texts) != 1 || texts[0] != "status" {
		t.Fatalf("got %v, %d frames", texts, frames)
	}
}

func TestListenAllBindsExactAddressesOnly(t *testing.T) {
	conf := &tls.Config{MinVersion: tls.VersionTLS13, GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		return nil, net.InvalidAddrError("unused")
	}}
	if _, _, err := listenAll([]netip.Addr{addr("0.0.0.0")}, "0", conf); err == nil {
		t.Fatal("0.0.0.0 must never be bound")
	}
	// On a Mac with Tailscale up, bind the real Wi-Fi and tailnet addresses.
	local := interfaceAddrs()
	var primary netip.Addr
	for _, a := range local {
		if a.ip.IsPrivate() && !isTunnelInterface(a.iface) {
			primary = a.ip
			break
		}
	}
	addrs := listenAddrs(primary, local)
	if !primary.IsValid() || len(addrs) < 2 {
		t.Skip("needs a private Wi-Fi address and Tailscale up")
	}
	lns, bound, err := listenAll(addrs, "0", conf)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		for _, l := range lns {
			l.Close()
		}
	}()
	if !reflect.DeepEqual(bound, addrs) {
		t.Fatalf("bound %v, want %v", bound, addrs)
	}
	for i, l := range lns {
		host, _, _ := net.SplitHostPort(l.Addr().String())
		if host != addrs[i].String() {
			t.Fatalf("listener %d on %s, want %s", i, host, addrs[i])
		}
	}
	t.Logf("bound %v", bound)
}
