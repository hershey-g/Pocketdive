// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"strings"

	"github.com/pion/webrtc/v4"
)

// Connection diagnostics for every pairing attempt. They answer "why did ICE or
// DTLS fail" without ever naming an address: only candidate types, counts,
// states and protocol names go to the trace. Never an IP, port, ufrag, pwd,
// SDP text, TURN user or credential.

// candidateCounts counts the `a=candidate` lines of an SDP by candidate type.
// Anything that is not one of the four known types is dropped, so no text from
// the SDP can reach the trace.
func candidateCounts(sdp string) map[string]int {
	counts := map[string]int{}
	for _, line := range strings.Split(sdp, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "a=candidate:") {
			continue
		}
		fields := strings.Fields(line)
		for i := 0; i+1 < len(fields); i++ {
			if fields[i] != "typ" {
				continue
			}
			switch fields[i+1] {
			case "host", "srflx", "relay", "prflx":
				counts[fields[i+1]]++
			}
			break
		}
	}
	return counts
}

func traceCandidates(local, remote string) {
	l, r := candidateCounts(local), candidateCounts(remote)
	trace("candidates local host=%d srflx=%d relay=%d prflx=%d remote host=%d srflx=%d relay=%d prflx=%d",
		l["host"], l["srflx"], l["relay"], l["prflx"], r["host"], r["srflx"], r["relay"], r["prflx"])
}

// traceSelectedPair names the candidate types and protocol ICE settled on.
func traceSelectedPair(pc *webrtc.PeerConnection) {
	sctp := pc.SCTP()
	if sctp == nil {
		trace("selected none")
		return
	}
	pair, err := sctp.Transport().ICETransport().GetSelectedCandidatePair()
	if err != nil || pair == nil || pair.Local == nil || pair.Remote == nil {
		trace("selected none")
		return
	}
	trace("selected local=%s remote=%s proto=%s", pair.Local.Typ.String(), pair.Remote.Typ.String(), pair.Local.Protocol.String())
}

// traceTransports reports the DTLS transport state: ICE can connect and DTLS
// still fail, and that is a different fix.
func traceTransports(pc *webrtc.PeerConnection) {
	if sctp := pc.SCTP(); sctp != nil {
		sctp.Transport().OnStateChange(func(state webrtc.DTLSTransportState) { trace("dtls %s", state.String()) })
	}
	pc.OnICEGatheringStateChange(func(state webrtc.ICEGatheringState) { trace("ice gathering %s", state.String()) })
}
