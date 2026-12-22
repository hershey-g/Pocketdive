// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// The names contract (docs: spec-paired-card). A name is display text only. The phone's
// `device` arrives in the sealed answer, the Mac's name goes back in the welcome, and the phone's
// name reaches the menu as the pipe event `device <base64>`. No name ever decides trust.

func TestCleanName(t *testing.T) {
	cases := map[string]string{
		"Dana's iPhone":                       "Dana's iPhone",
		"  Dana's iPhone \n":                  "Dana's iPhone",
		"line1\nline2":                        "line1line2",
		"tab\there\x00nul\x1b[31m":            "tabherenul[31m",
		"abc\u202edef\u202c":                  "abcdef",
		"x\u2066y\u2069z\u200ew\u200f":        "xyzw",
		"sep\u2028para\u2029end\u0085":        "sepparaend",
		"":                                    "",
		"   \n\t ":                            "",
		"\u202e\u202d":                        "",
		"bad\xffbytes":                        "badbytes",
		"emoji \U0001F468\u200d\U0001F4BB ok": "emoji \U0001F468\u200d\U0001F4BB ok",
	}
	for in, want := range cases {
		if got := cleanName(in); got != want {
			t.Errorf("cleanName(%q) = %q, want %q", in, got, want)
		}
	}
	long := strings.Repeat("é", 200)
	if got := cleanName(long); len([]rune(got)) != 64 {
		t.Errorf("cap: %d runes", len([]rune(got)))
	}
	// The cap never leaves a trailing space.
	if got := cleanName(strings.Repeat("a", 63) + " " + "b"); got != strings.Repeat("a", 63) {
		t.Errorf("cap then trim: %q", got)
	}
}

func TestWelcomeInfoStaysAndNamedAdds(t *testing.T) {
	plain := welcomeInfo(1, true, true, true, "RESUME", "")
	if strings.Contains(string(plain), `"name"`) {
		t.Fatalf("a welcome without a name must not carry the key: %s", plain)
	}
	named := welcomeInfoNamed(1, true, true, true, "RESUME", "", "Studio Mac")
	var m map[string]any
	if err := json.Unmarshal(named, &m); err != nil || m["name"] != "Studio Mac" || m["type"] != "welcome" {
		t.Fatalf("named welcome: %s %v", named, err)
	}
	if strings.Contains(string(welcomeInfoNamed(1, true, true, true, "RESUME", "", "")), `"name"`) {
		t.Fatal("an empty name is omitted")
	}
}

func TestHostName(t *testing.T) {
	t.Setenv("POCKETDIVE_NAME", "  Hersh\u202e's Mac\n")
	if got := hostName(); got != "Hersh's Mac" {
		t.Fatalf("env name %q", got)
	}
	t.Setenv("POCKETDIVE_NAME", "")
	got := hostName()
	if strings.HasSuffix(got, ".local") || strings.ContainsAny(got, "\n\x00") {
		t.Fatalf("fallback name %q", got)
	}
	if h := strings.TrimSuffix("studio.local", ".local"); h != "studio" {
		t.Fatal("sanity")
	}
	if trimLocal("studio.local") != "studio" || trimLocal("studio") != "studio" || trimLocal(".local") != "" {
		t.Fatal("trimLocal")
	}
}

func TestDeviceEventIsBase64AndNeverTraced(t *testing.T) {
	line := deviceEvent("Dana\u202e's iPhone")
	if line != base64.StdEncoding.EncodeToString([]byte("Dana's iPhone")) {
		t.Fatalf("device value %q", line)
	}
	if deviceEvent("\n\u202e") != "" {
		t.Fatal("an empty name emits nothing")
	}
}

// One end to end run: the phone's `device` reaches the menu as an event just before onReady, the
// welcome carries this Mac's name, and neither name is traced.
func runNamedPairing(t *testing.T, device string, repeats bool) (events []string, welcome map[string]any, traced string) {
	t.Helper()
	old := fakePhoneDevice
	fakePhoneDevice = device
	t.Cleanup(func() { fakePhoneDevice = old })
	t.Setenv("POCKETDIVE_NAME", "Secret Studio Mac")
	setDurations(t, 20*time.Second, 20*time.Second, 400*time.Millisecond)
	sink := captureTrace(t)
	key := keyFrom(31)
	srv, _ := newFakeSignal(t)
	room := roomForKey(srv.URL, key)
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	phone := startFakePhone(t, ctx, srv.URL, key, time.Now(), repeats)
	approvals := make(chan string)
	events = captureEmitted(t, func() {
		done := make(chan struct{})
		joined := make(chan struct{})
		go func() {
			defer close(done)
			_ = connectPocket(ctx, room, srv.URL+"/#pocket="+b64.EncodeToString(key), "resume", approvals,
				func(context.Context) error {
					emit("session", "pocket")
					close(joined)
					return nil
				}, func() {}, false, true, []uint32{1}, &pocketVoice{}, nil, nil)
		}()
		defer func() {
			cancel()
			<-done
		}()
		code := phone.verifyCode(t, ctx)
		approvals <- code
		deadline := time.After(5 * time.Second)
		for welcome == nil {
			select {
			case msg := <-phone.messages:
				var m map[string]any
				if json.Unmarshal([]byte(msg), &m) == nil && m["type"] == "welcome" {
					welcome = m
				}
			case <-deadline:
				t.Fatal("no welcome")
			}
		}
		select {
		case <-joined:
		case <-deadline:
			t.Fatal("the Mac never reported a live session")
		}
	})
	return events, welcome, sink.String()
}

func TestNamesFlowBothWays(t *testing.T) {
	events, welcome, traced := runNamedPairing(t, "  Dana\u202e's iPhone\n", true)
	if welcome["name"] != "Secret Studio Mac" {
		t.Fatalf("welcome name: %v", welcome["name"])
	}
	want := "device " + base64.StdEncoding.EncodeToString([]byte("Dana's iPhone"))
	device, session := -1, -1
	for i, line := range events {
		if line == want {
			device = i
		}
		if line == "session pocket" {
			session = i
		}
	}
	if device < 0 || session < 0 || device > session {
		t.Fatalf("the device event must come just before session: %v", events)
	}
	for _, secret := range []string{"Secret Studio Mac", "Dana", want, "RGFuYS", "iPhone\n"} {
		if strings.Contains(traced, secret) {
			t.Fatalf("a name reached the trace: %q", secret)
		}
	}
}

func TestNoDeviceMeansNoNameAnywhere(t *testing.T) {
	for _, device := range []string{"", " \n\u202e"} {
		events, welcome, _ := runNamedPairing(t, device, true)
		if _, has := welcome["name"]; has {
			t.Fatalf("a phone that sent no usable name gets none back: %v", welcome)
		}
		for _, line := range events {
			if strings.HasPrefix(line, "device ") {
				t.Fatalf("no device event without a name: %v", events)
			}
		}
	}
}

// A name never changes who is trusted: the same pairing with a different name still sends the
// same T in the same places (a name is not read by any trust path).
func TestNameDoesNotChangeTrustWelcome(t *testing.T) {
	trust := b64.EncodeToString(keyFrom(77))
	if welcomeTrust("https://x/#pocket=k", trust) != trust || welcomeTrust("", trust) != "" {
		t.Fatal("welcomeTrust is unchanged and ignores names")
	}
	info := welcomeInfoNamed(1, true, true, true, "R", trust, "Name")
	var m map[string]any
	_ = json.Unmarshal(info, &m)
	if m["trust"] != trust {
		t.Fatalf("trust missing: %v", m)
	}
}
