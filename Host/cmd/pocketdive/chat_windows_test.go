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

func TestSessionChangesCancelChatLaunch(t *testing.T) {
	defer func() { launchChat, state, events = openChat, panel.State{}, nil }()
	for name, c := range map[string]struct {
		lines []string
		again bool // a new launch is due once the cancelled one returns
	}{
		"mute":              {[]string{"voice 0"}, false},
		"mute, unmute":      {[]string{"voice 0", "voice 1"}, true},
		"disconnect":        {[]string{"session -"}, false},
		"new viewer":        {[]string{"session pocket"}, false},
		"new viewer unmute": {[]string{"session -", "session pocket", "voice 1"}, true},
	} {
		release, wanted := make(chan struct{}), make(chan bool, 2)
		launchChat = func(want func() bool) chatgpt.Result {
			<-release
			ok := want()
			wanted <- ok
			if !ok {
				return chatgpt.None
			}
			return chatgpt.Opened
		}
		state = panel.State{Connected: true, Voice: true}
		pollChat()
		lines := make(chan string, len(c.lines))
		for _, line := range c.lines {
			lines <- line
		}
		events = lines
		poll()
		close(release)
		if <-wanted {
			t.Fatal(name, ": launch still wanted")
		}
		// Collects the cancelled reply, then any follow-up launch.
		for deadline := time.Now().Add(time.Second); chatBusy && time.Now().Before(deadline); {
			pollChat()
			time.Sleep(time.Millisecond)
		}
		want, more := chatgpt.None, 0
		if c.again {
			want, more = chatgpt.Opened, 1
		}
		if chatBusy || state.Chat != want || len(wanted) != more {
			t.Fatal(name, ": result", state.Chat)
		}
	}
}
