// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/synctest"
)

func TestMenuPairingOrigin(t *testing.T) {
	for local, want := range map[bool]string{false: webOrigin, true: "http://127.0.0.1:5173"} {
		room, invite := newPocketRoom(local)
		secret, ok := strings.CutPrefix(invite, want+"/#pocket=")
		key, err := b64.DecodeString(secret)
		if room.origin != want || !ok || err != nil || len(key) != 32 || roomForKey(want, key).id != room.id {
			t.Fatal("menu link and signaling room must share the expected origin and fragment key")
		}
	}
}

func TestPocketLocalAddresses(t *testing.T) {
	preferred := net.ParseIP("2001:db8:1::12")
	for _, tc := range []struct {
		address string
		keep    bool
	}{
		{"192.0.2.42", true},
		{"192.168.0.2", true},
		{"fd00::20", true},
		{"2001:db8:1::12", true},
		{"2001:db8:1::13", false},
	} {
		ip := net.ParseIP(tc.address)
		if usableLocalIP(ip, preferred) != tc.keep {
			t.Errorf("unexpected filter result for %s", tc.address)
		}
		if !usableLocalIP(ip, nil) {
			t.Errorf("fallback should keep %s when the OS has no default IPv6 source", tc.address)
		}
	}
}

func TestRetryOffer(t *testing.T) {
	for _, status := range []int{410, 503, 403, 409, 429} {
		synctest.Test(t, func(t *testing.T) {
			room, _ := newPocketRoom(true)
			var first string
			calls := 0
			room.client.Transport = simulatedCache(func(req *http.Request) (*http.Response, error) {
				calls++
				body, _ := io.ReadAll(req.Body)
				if calls == 1 {
					first = string(body)
				}
				if string(body) != first {
					t.Fatal("retry changed encrypted offer")
				}
				code := status
				if calls == 3 {
					code = 200
				}
				return &http.Response{StatusCode: code, Body: io.NopCloser(strings.NewReader("{}"))}, nil
			})
			err := room.offer(context.Background(), "test", nil, nil, false)
			if status == 410 || status == 503 {
				if err != nil || calls != 3 {
					t.Fatalf("temporary %d did not recover", status)
				}
			} else if calls != 1 || err == nil {
				t.Fatalf("denied status %d retried", status)
			}
		})
	}
}

// The TURN access token goes only to the configured pairing site, never to the
// local dev origin or any other room origin.
func TestTurnAccessOnlyToConfiguredSite(t *testing.T) {
	t.Setenv("POCKETDIVE_TURN_ACCESS", strings.Repeat("a", 64))
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = append(got, r.Header.Get("X-Pocketdive-Host"))
		w.Write([]byte("{}"))
	}))
	defer srv.Close()
	saved := webOrigin
	defer func() { webOrigin = saved }()
	key := make([]byte, 32)
	webOrigin = "https://pocketdive.example"
	other := roomForKey(srv.URL, key)
	other.api(context.Background(), "create", "", "")
	webOrigin = srv.URL
	site := roomForKey(srv.URL, key)
	site.api(context.Background(), "create", "", "")
	site.api(context.Background(), "read", "", "")
	if len(got) != 3 || got[0] != "" || got[1] != strings.Repeat("a", 64) || got[2] != "" {
		t.Fatalf("TURN header sent to the wrong place: %q", got)
	}
}
