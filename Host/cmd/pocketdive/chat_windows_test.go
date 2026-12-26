// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"testing"
	"time"

	"pocketdive.local/host/cmd/pocketdive/internal/chatgpt"
	"pocketdive.local/host/cmd/pocketdive/internal/panel"
)

func TestStopDropsPendingChatLaunch(t *testing.T) {
	release, cancelled := make(chan struct{}), make(chan bool, 1)
	launchChat = func(wanted func() bool) chatgpt.Result {
		<-release
		cancelled <- !wanted()
		return chatgpt.Opened
	}
	defer func() { launchChat = openChat; state = panel.State{} }()
	state = panel.State{Connected: true, Voice: true}
	pollChat() // Returns while the launcher is still blocked.
	pollChat() // Does not start another.
	stop("")   // Lock, suspend, close and Stop all use this.
	close(release)
	if !<-cancelled {
		t.Fatal("launch still wanted after stop")
	}
	for deadline := time.Now().Add(time.Second); chatBusy && time.Now().Before(deadline); {
		pollChat()
		time.Sleep(time.Millisecond)
	}
	if chatBusy || state.Chat != chatgpt.None {
		t.Fatal("stale launch result was kept")
	}
}
