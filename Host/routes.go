// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"crypto/tls"
	"log"
	"net"
	"net/netip"
	"strings"
)

// Tailscale gives every device an IPv4 address in the CGNAT range. Carriers use
// the same range, so an address only counts as a tailnet address when it sits on
// a tunnel interface (utun on macOS, Tailscale on Windows, tailscale0 on Linux).
var tailnetV4 = netip.MustParsePrefix("100.64.0.0/10")

// The XR viewer asks for the host's other addresses with "routes":1 on a frame
// request and gets one text notice back. Old viewers never ask, so they never
// see it, and old hosts ignore the unknown field.
const routesNotice = "XR1:via:"

type localAddr struct {
	iface string
	ip    netip.Addr
}

func isTunnelInterface(name string) bool {
	n := strings.ToLower(name)
	return strings.HasPrefix(n, "utun") || strings.HasPrefix(n, "tailscale")
}

func isTailnetAddr(a localAddr) bool {
	ip := a.ip.Unmap()
	return ip.Is4() && tailnetV4.Contains(ip) && isTunnelInterface(a.iface)
}

// listenAddrs is the primary (Wi-Fi) address first, then at most one tailnet
// IPv4 address. It never returns an unspecified, loopback or public address
// beyond the primary the caller already checked.
func listenAddrs(primary netip.Addr, local []localAddr) []netip.Addr {
	primary = primary.Unmap()
	out := []netip.Addr{primary}
	if primary.IsLoopback() {
		return out
	}
	for _, a := range local {
		ip := a.ip.Unmap()
		if ip == primary || ip.IsUnspecified() || !isTailnetAddr(a) {
			continue
		}
		return append(out, ip)
	}
	return out
}

// interfaceAddrs lists the IPv4 addresses of interfaces that are up.
func interfaceAddrs() []localAddr {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []localAddr
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			n, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			ip, ok := netip.AddrFromSlice(n.IP)
			if ok && ip.Unmap().Is4() {
				out = append(out, localAddr{iface.Name, ip.Unmap()})
			}
		}
	}
	return out
}

func encodeRoutes(addrs []netip.Addr) string {
	parts := make([]string, len(addrs))
	for i, a := range addrs {
		parts[i] = a.String()
	}
	return routesNotice + strings.Join(parts, ",")
}

// r1Invite is unchanged from 0.8: six fields with the primary address. The
// shipped iPhone app and older Android builds reject any other shape.
func r1Invite(ip netip.Addr, goos, name string, pin [32]byte, token string) string {
	return strings.Join([]string{"R1", ip.String(), goos, b64.EncodeToString([]byte(name)), b64.EncodeToString(pin[:]), token}, ":")
}

// listenAll binds the TLS listener on each address. The first (Wi-Fi) must
// bind. A tailnet address that fails is logged and skipped.
func listenAll(addrs []netip.Addr, port string, conf *tls.Config) ([]net.Listener, []netip.Addr, error) {
	var lns []net.Listener
	var bound []netip.Addr
	for i, a := range addrs {
		if a.IsUnspecified() {
			continue
		}
		l, err := tls.Listen("tcp4", net.JoinHostPort(a.String(), port), conf)
		if err != nil {
			if i == 0 {
				return nil, nil, err
			}
			log.Printf("Tailscale address unavailable: %v", err)
			continue
		}
		lns = append(lns, l)
		bound = append(bound, a)
	}
	if len(lns) == 0 {
		return nil, nil, net.InvalidAddrError("no address to listen on")
	}
	return lns, bound, nil
}
