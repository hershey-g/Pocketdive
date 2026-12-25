// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"image"
	"testing"

	"github.com/lxn/win"
)

func TestPrimaryBoundsRequiresPrimaryMonitor(t *testing.T) {
	info := win.MONITORINFO{RcMonitor: win.RECT{Right: 1920, Bottom: 1080}}
	if bounds := primaryBounds(info); !bounds.Empty() {
		t.Fatalf("accepted non-primary monitor bounds %v", bounds)
	}
	info.DwFlags = win.MONITORINFOF_PRIMARY
	if bounds := primaryBounds(info); bounds != image.Rect(0, 0, 1920, 1080) {
		t.Fatalf("primary monitor bounds = %v", bounds)
	}
}
