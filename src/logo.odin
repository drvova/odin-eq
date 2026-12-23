package main

import "core:math"
import win "core:sys/windows"
import rl "vendor:raylib"

// The logo, a dip and a peak around a centre line, in the top bar and as the program's
// icon. The icon is drawn here so that the program needs no resource file.

// Height of the curve at `t`, 0 ..= 1 from left to right, within -1 ..= 1.
@(private="file")
logo_level :: proc(t: f32) -> f32 {
	return 0.95 * math.exp(-math.pow((t - 0.68) * 7, 2)) - 0.75 * math.exp(-math.pow((t - 0.3) * 5.5, 2))
}

draw_logo :: proc(r: rl.Rectangle) {
	points: [25]rl.Vector2
	for &p, i in points {
		t := f32(i) / (len(points) - 1)
		p = {r.x + t * r.width, r.y + r.height * (0.5 - logo_level(t) * 0.5)}
		if i > 0 { fill_between(points[i - 1], p, r.y + r.height * 0.5, theme.accent_fill, 0.45, 0.45) }
	}
	rl.DrawSplineLinear(raw_data(points[:]), len(points), 2.2, theme.accent_fill)
}

// The logo on a dark rounded tile, which shows on light and dark taskbars alike.
logo_pixels :: proc(size: int) -> [][4]u8 { // BGRA
	TILE  :: [3]f32{34, 27, 22}
	GOLD  :: [3]f32{111, 197, 235}
	SAMPLES :: 4 // per pixel and axis
	CORNER, MARGIN, HEIGHT :: 0.22, 0.12, 0.27 // of the size
	line := max(0.05, 0.8 / f32(size)) // half its thickness
	pixels := make([][4]u8, size * size, context.temp_allocator)
	for &pixel, i in pixels {
		color: [3]f32
		covered: f32
		for s in 0 ..< SAMPLES * SAMPLES {
			x := (f32(i % size) + (f32(s % SAMPLES) + 0.5) / SAMPLES) / f32(size)
			y := (f32(i / size) + (f32(s / SAMPLES) + 0.5) / SAMPLES) / f32(size)
			dx, dy := max(abs(x - 0.5) - 0.5 + CORNER, 0), max(abs(y - 0.5) - 0.5 + CORNER, 0)
			if dx * dx + dy * dy > CORNER * CORNER { continue }
			covered += 1
			gold: f32
			if t := (x - MARGIN) / (1 - 2 * MARGIN); t >= 0 && t <= 1 {
				rise := 0.5 - y
				curve := logo_level(t) * HEIGHT
				slope := (logo_level(t + 0.01) - logo_level(t - 0.01)) / 0.02 * HEIGHT / (1 - 2 * MARGIN)
				if abs(rise - curve) <= line * math.sqrt(1 + slope * slope) { gold = 1 } else if rise * curve > 0 && abs(rise) < abs(curve) { gold = 0.45 }
			}
			color += math.lerp(TILE, GOLD, gold)
		}
		if covered == 0 { continue }
		color /= covered
		pixel = {u8(color.x), u8(color.y), u8(color.z), u8(255 * covered / (SAMPLES * SAMPLES))}
	}
	return pixels
}

logo_icon :: proc(size: i32) -> win.HICON {
	mask := make([]u8, (size + 15) / 16 * 2 * size, context.temp_allocator) // unused beside an alpha channel
	return win.CreateIcon(nil, size, size, 1, 32, (^win.BYTE)(raw_data(mask)), (^win.BYTE)(raw_data(logo_pixels(int(size)))))
}
