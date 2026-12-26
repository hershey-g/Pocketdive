// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

// startSilentPhone negotiates and then never runs ICE: it closes its peer
// before posting the answer, so the Mac stays in checking. It reports whether
// the offer advertised fastRetry. optIn nil is an older phone.
func startSilentPhone(t *testing.T, ctx context.Context, origin string, key []byte, optIn *bool) <-chan bool {
	room := roomForKey(origin, key)
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	advertised := make(chan bool, 1)
	go func() {
		raw := make([]byte, 32)
		_, _ = rand.Read(raw)
		nonce := hex.EncodeToString(raw)
		hello, _ := room.seal("hello", nonce)
		if _, err := room.api(ctx, "send", "hello", hello); err != nil {
			return
		}
		var offer struct {
			Offer     webrtc.SessionDescription `json:"offer"`
			FastRetry bool                      `json:"fastRetry"`
		}
		if room.read(ctx, "offer", &offer) != nil || pc.SetRemoteDescription(offer.Offer) != nil {
			return
		}
		advertised <- offer.FastRetry
		answer, err := pc.CreateAnswer(nil)
		if err != nil {
			return
		}
		gathered := webrtc.GatheringCompletePromise(pc)
		if pc.SetLocalDescription(answer) != nil {
			return
		}
		<-gathered
		value := map[string]any{"nonce": nonce, "answer": pc.LocalDescription()}
		if optIn != nil {
			value["fastRetry"] = *optIn
		}
		_ = pc.Close()
		sealed, _ := room.seal("answer", value)
		_, _ = room.api(ctx, "send", "answer", sealed)
	}()
	return advertised
}

func TestFastRetryIsOfferedAndAcceptedOnlyOnResume(t *testing.T) {
	yes := true
	for name, qr := range map[string]string{"resume": "", "qr": "http://example.invalid/#pocket=x"} {
		t.Run(name, func(t *testing.T) {
			server, _ := newFakeSignal(t)
			captureTrace(t)
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			advertised := startSilentPhone(t, ctx, server.URL, keyFrom(61), &yes)
			room := roomForKey(server.URL, keyFrom(61))
			pc, err := room.negotiate(ctx, qr, func(pc *webrtc.PeerConnection) error {
				_, err := pc.CreateDataChannel("pocketdive", nil)
				return err
			}, false)
			if err != nil {
				t.Fatal(err)
			}
			defer pc.Close()
			resume := qr == ""
			if got := <-advertised; got != resume {
				t.Errorf("offer advertised fastRetry=%t, want %t", got, resume)
			}
			if room.fastRetry != resume {
				t.Errorf("accepted fastRetry=%t, want %t", room.fastRetry, resume)
			}
		})
	}
}

func TestFastRetryDropsStuckResume(t *testing.T) {
	old := fastRetryWait
	fastRetryWait = 200 * time.Millisecond
	t.Cleanup(func() { fastRetryWait = old })
	yes, no := true, false
	for name, tc := range map[string]struct {
		optIn *bool
		early bool
	}{"opted in": {&yes, true}, "declined": {&no, false}, "older phone": {nil, false}} {
		t.Run(name, func(t *testing.T) {
			server, _ := newFakeSignal(t)
			sink := captureTrace(t)
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()
			startSilentPhone(t, ctx, server.URL, keyFrom(62), tc.optIn)
			result := make(chan error, 1)
			go func() {
				result <- connectPocket(ctx, roomForKey(server.URL, keyFrom(62)), "", "resume", make(chan string),
					func(context.Context) error { return errTestDone }, func() {}, false, true, nil, &pocketVoice{}, nil, nil)
			}()
			deadline := time.Now().Add(10 * time.Second)
			for !strings.Contains(sink.String(), "trace negotiated after") {
				if time.Now().After(deadline) {
					t.Fatal("never negotiated")
				}
				time.Sleep(10 * time.Millisecond)
			}
			select {
			case err := <-result:
				if !tc.early || !errors.Is(err, errRejoin) {
					t.Fatalf("ended early=%t with %v", !tc.early, err)
				}
			case <-time.After(1500 * time.Millisecond):
				if tc.early {
					t.Fatal("stuck attempt was not dropped")
				}
				cancel()
				<-result
			}
		})
	}
}

func TestAwaitChannelsKeepsFullWaitOnceTransportProgresses(t *testing.T) {
	for _, tc := range []struct {
		state webrtc.ICEConnectionState
		keeps bool
	}{
		{webrtc.ICEConnectionStateNew, false},
		{webrtc.ICEConnectionStateChecking, false},
		{webrtc.ICEConnectionStateConnected, true},
		{webrtc.ICEConnectionStateCompleted, true},
	} {
		t.Run(tc.state.String(), func(t *testing.T) {
			// Unbuffered: the channels open only after the early timer was handled.
			ready, early := make(chan struct{}), make(chan time.Time)
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			done := make(chan bool, 1)
			go func() {
				done <- awaitChannels(ctx, ready, early, func() webrtc.ICEConnectionState { return tc.state })
			}()
			early <- time.Time{}
			if tc.keeps {
				ready <- struct{}{}
				ready <- struct{}{}
			}
			if got := <-done; got != tc.keeps || ctx.Err() != nil {
				t.Fatalf("opened=%t, want %t (ctx %v)", got, tc.keeps, ctx.Err())
			}
		})
	}
}
