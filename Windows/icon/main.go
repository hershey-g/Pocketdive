// SPDX-License-Identifier: GPL-3.0-only

// Command icon draws the Pairhop app mark and writes a Windows icon file.
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"log"
	"math"
	"os"
)

type point struct{ x, y float64 }

var (
	sizes = []int{16, 24, 32, 48, 64, 256}
	teal  = color.NRGBA{R: 0x12, G: 0xc2, B: 0xb0, A: 0xff}
	white = color.NRGBA{R: 0xff, G: 0xff, B: 0xff, A: 0xff}
	navy  = color.NRGBA{R: 0x14, G: 0x21, B: 0x3d, A: 0xff}
	amber = color.NRGBA{R: 0xff, G: 0xc9, B: 0x4a, A: 0xff}
)

func draw(size int) *image.NRGBA {
	const samples = 4
	const steps = 32
	var arc [steps + 1]point
	for i := range arc {
		t := float64(i) / steps
		u := 1 - t
		arc[i] = point{x: 26*u*u*u + 3*34*u*u*t + 3*86*u*t*t + 94*t*t*t,
			y: 58*u*u*u + 3*10*u*u*t + 3*10*u*t*t + 58*t*t*t}
	}
	paint := func(x, y float64) color.NRGBA {
		const radius = .22
		cx := math.Max(radius, math.Min(1-radius, x))
		cy := math.Max(radius, math.Min(1-radius, y))
		if (x-cx)*(x-cx)+(y-cy)*(y-cy) > radius*radius {
			return color.NRGBA{}
		}
		// Draw the source mark at 70% of the icon width.
		x = (x-.5)*94/.7 + 60
		y = (y-.5)*94/.7 + 44.5
		if (x-26)*(x-26)+(y-60)*(y-60) <= 13*13 {
			return navy
		}
		if (x-94)*(x-94)+(y-60)*(y-60) <= 13*13 {
			return amber
		}
		if x >= 20 && x <= 100 && y >= 16 && y <= 64 {
			for i, start := range arc[:steps] {
				dx, dy := arc[i+1].x-start.x, arc[i+1].y-start.y
				t := math.Max(0, math.Min(1, ((x-start.x)*dx+(y-start.y)*dy)/(dx*dx+dy*dy)))
				u, v := x-start.x-t*dx, y-start.y-t*dy
				if u*u+v*v <= 5.5*5.5 {
					return white
				}
			}
		}
		return teal
	}
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	for y := range size {
		for x := range size {
			var r, g, b, opaque int
			for dy := range samples {
				for dx := range samples {
					c := paint((float64(x)+(float64(dx)+.5)/samples)/float64(size),
						(float64(y)+(float64(dy)+.5)/samples)/float64(size))
					if c.A != 0 {
						r += int(c.R)
						g += int(c.G)
						b += int(c.B)
						opaque++
					}
				}
			}
			if opaque != 0 {
				img.SetNRGBA(x, y, color.NRGBA{
					R: uint8(r / opaque), G: uint8(g / opaque), B: uint8(b / opaque),
					A: uint8(opaque * 255 / (samples * samples)),
				})
			}
		}
	}
	return img
}

func icon() ([]byte, error) {
	var file, payload bytes.Buffer
	write := func(values ...any) {
		for _, value := range values {
			_ = binary.Write(&file, binary.LittleEndian, value)
		}
	}
	write(uint16(0), uint16(1), uint16(len(sizes)))
	offset := uint32(6 + 16*len(sizes))
	for _, size := range sizes {
		var data bytes.Buffer
		if err := png.Encode(&data, draw(size)); err != nil {
			return nil, fmt.Errorf("encode %d-pixel icon: %w", size, err)
		}
		// ICO encodes 256 pixels with a byte of zero.
		write(uint8(size), uint8(size), uint16(0), uint16(1), uint16(32), uint32(data.Len()), offset)
		offset += uint32(data.Len())
		_, _ = payload.Write(data.Bytes())
	}
	_, _ = file.Write(payload.Bytes())
	return file.Bytes(), nil
}

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: go run ./Windows/icon/main.go OUTPUT.ico")
	}
	data, err := icon()
	if err != nil {
		log.Fatal(err)
	}
	if err := os.WriteFile(os.Args[1], data, 0o644); err != nil {
		log.Fatal(err)
	}
}
