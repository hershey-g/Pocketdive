// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"testing"
	"time"
)

func TestReadDelay(t *testing.T) {
	const ms = time.Millisecond
	for _, slot := range []string{"hello", "answer"} {
		for miss, want := range []time.Duration{120 * ms, 200 * ms, 320 * ms, 650 * ms, 650 * ms} {
			if got := readDelay(true, slot, miss); got != want {
				t.Errorf("resume %s miss %d: %v, want %v", slot, miss, got, want)
			}
			if got := readDelay(false, slot, miss); got != 650*ms {
				t.Errorf("fresh %s miss %d: %v", slot, miss, got)
			}
		}
	}
	if got := readDelay(true, "offer", 0); got != 650*ms {
		t.Errorf("other slot: %v", got)
	}
}
