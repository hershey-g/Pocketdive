// SPDX-License-Identifier: GPL-3.0-only
package main

import "testing"

func TestParseDisplayRequest(t *testing.T) {
	for _, c := range []struct {
		value     string
		canDetail bool
		ok        bool
		want      displayRequest
	}{
		{"1", false, true, displayRequest{1, false}},
		{"1", true, true, displayRequest{1, false}},
		{"1 detail", true, true, displayRequest{1, true}},
		{"1 detail", false, false, displayRequest{}},
		{"1 ", true, false, displayRequest{}},
		{"1 sharp", true, false, displayRequest{}},
		{"1 detail x", true, false, displayRequest{}},
		{"2", true, false, displayRequest{}},
		{"-1", true, false, displayRequest{}},
		{"x detail", true, false, displayRequest{}},
	} {
		got, ok := parseDisplayRequest(c.value, 2, c.canDetail)
		if ok != c.ok || got != c.want {
			t.Errorf("parseDisplayRequest(%q, 2, %v) = %v, %v; want %v, %v", c.value, c.canDetail, got, ok, c.want, c.ok)
		}
	}
}
