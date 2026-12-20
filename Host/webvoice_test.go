// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestVoiceRejectsOtherOriginsAndHosts(t *testing.T) {
	for _, tt := range []struct{ host, path, origin string }{
		{webAddr, "/voice", ""},
		{webAddr, "/voice", "https://example.com"},
		{webAddr, "/voice", "https://getpocketdive.vercel.app"},
		{webAddr, "/voice", "https://www.pocketdive.ai"},
		{webAddr, "/voice", "http://pocketdive.ai"},
		{webAddr, "/voice", "https://pocketdive.ai.example.org"},
		{webAddr, "/voice", "http://127.0.0.1:5173"},
		{"example.com", "/voice", webOrigin},
		{webAddr, "/session", webOrigin},
		{webAddr, "/voice?extra=1", webOrigin},
	} {
		r := httptest.NewRequest(http.MethodGet, tt.path, nil)
		r.Host = tt.host
		r.Header.Set("Origin", tt.origin)
		w := httptest.NewRecorder()
		(&voiceHandler{}).ServeHTTP(w, r)
		if w.Code != http.StatusForbidden {
			t.Errorf("unexpected status %v for %v", w.Code, tt)
		}
	}
}
func TestVoiceProofAndPeak(t *testing.T) {
	key := []byte(strings.Repeat("a", 32))
	proof := webMAC(key, "browser", "000000")
	if bytes.Equal(proof, webMAC(key, "mac", "000000")) || bytes.Equal(proof, webMAC(key, "browser", "000001")) {
		t.Fatal("proof must bind to role and comparison code")
	}
	if audioPeak([]byte{0, 128, 0, 127}) != 32768 || audioPeak([]byte{0, 0}) != 0 {
		t.Fatal("signed little endian peak")
	}
}

func TestSiteOrigin(t *testing.T) {
	for in, want := range map[string]string{
		"":                                    defaultSite,
		"https://pocketdive.hersheyg.app":     "https://pocketdive.hersheyg.app",
		"https://pocketdive.hersheyg.app/":    "https://pocketdive.hersheyg.app",
		"http://pocketdive.hersheyg.app":      defaultSite,
		"https://pocketdive.hersheyg.app:444": defaultSite,
		"https://pocketdive.hersheyg.app/x":   defaultSite,
		"https://pocketdive.hersheyg.app/?a":  defaultSite,
		"https://pocketdive.hersheyg.app/#a":  defaultSite,
		"https://u@pocketdive.hersheyg.app":   defaultSite,
		"https://Pocketdive.hersheyg.app":     defaultSite,
		"https://localhost":                   defaultSite,
		"pocketdive.hersheyg.app":             defaultSite,
		"https://evil.example%40a.example":    defaultSite,
		"https://a.example%2Fx":               defaultSite,
		"https://[fe80::1.2.3.4]":             defaultSite,
	} {
		if got := siteOrigin(in); got != want {
			t.Errorf("siteOrigin(%q) = %q, want %q", in, got, want)
		}
	}
}
