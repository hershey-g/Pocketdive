// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"encoding/base64"
	"os"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Names are display text only. The phone's name (`device` in its sealed answer) and this Mac's
// name (`name` in the welcome) are never read by a trust, approval or replace decision, and are
// never written to the trace. Both ends clean them the same way.

const maxNameRunes = 64

// cleanName drops invalid UTF-8, control characters (newlines included), line and paragraph
// separators and bidi controls, trims, and caps the result at 64 characters. Empty means missing.
func cleanName(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r == utf8.RuneError || unicode.IsControl(r) || droppedFormat(r) {
			continue
		}
		b.WriteRune(r)
	}
	out := strings.TrimSpace(b.String())
	if runes := []rune(out); len(runes) > maxNameRunes {
		out = strings.TrimSpace(string(runes[:maxNameRunes]))
	}
	return out
}

func droppedFormat(r rune) bool {
	switch {
	case r == 0x2028 || r == 0x2029 || r == 0x200E || r == 0x200F || r == 0x061C:
		return true
	case r >= 0x202A && r <= 0x202E, r >= 0x2066 && r <= 0x2069:
		return true
	}
	return false
}

func trimLocal(host string) string { return strings.TrimSuffix(host, ".local") }

// hostName is this Mac's display name: POCKETDIVE_NAME (set by the app, never argv), else the
// hostname without ".local". It may be empty.
func hostName() string {
	if name := cleanName(os.Getenv("POCKETDIVE_NAME")); name != "" {
		return name
	}
	host, err := os.Hostname()
	if err != nil {
		return ""
	}
	return cleanName(trimLocal(host))
}

// deviceEvent is the value of the pipe event `device`: the phone's cleaned name in base64, so
// no character in it can end or forge a line. Empty when there is no usable name.
func deviceEvent(name string) string {
	name = cleanName(name)
	if name == "" {
		return ""
	}
	return base64.StdEncoding.EncodeToString([]byte(name))
}
