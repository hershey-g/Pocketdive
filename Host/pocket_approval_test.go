// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"testing"
	"testing/synctest"
	"time"

	"github.com/pion/webrtc/v4"
)

func TestPhoneApproval(t *testing.T) {
	for _, kind := range []string{"local", "remote", "audio", "photo", "incorrect", "timeout", "closed", "send failure"} {
		t.Run(kind, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				approvals := make(chan string, 1)
				packets := make(chan webrtc.DataChannelMessage, 1)
				photos := make(chan []byte, 1)
				start := time.Now()
				result := verifyPhone(ctx, func(message string) error {
					var data struct{ Type, Code string }
					if json.Unmarshal([]byte(message), &data) != nil || data.Type != "verify" || len(data.Code) != 6 {
						t.Fatal("invalid challenge")
					}
					switch kind {
					case "local":
						approvals <- data.Code
					case "remote":
						packets <- webrtc.DataChannelMessage{IsString: true, Data: []byte("allow " + data.Code)}
					case "audio":
						packets <- webrtc.DataChannelMessage{Data: []byte{1, 2}}
					case "photo":
						photos <- []byte{1, 2}
					case "incorrect":
						approvals <- data.Code[1:] + "!"
					case "closed":
						cancel()
					case "send failure":
						return errors.New("test")
					}
					return nil
				}, approvals, packets, photos)
				if (result == nil) != (kind == "local") {
					t.Fatal("incorrect approval outcome")
				}
				if (time.Since(start) >= 90*time.Second) != (kind == "timeout") {
					t.Fatal("unexpected approval lifetime")
				}
			})
		})
	}
}

func TestEarlyApprovalCannotBeSaved(t *testing.T) {
	input, panel := io.Pipe()
	defer input.Close()
	defer panel.Close()
	ctx, cancel, _ := watchPanel(input, &pocketVoice{}, make(chan string))
	defer cancel()
	_, _ = io.WriteString(panel, "allow 000000\n")
	select {
	case <-ctx.Done():
	case <-time.After(time.Second):
		t.Fatal("accepted out-of-order approval")
	}
}
