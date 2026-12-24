package main

import "core:fmt"
import "core:math"
import rl "vendor:raylib"

import "audio"
import "dsp"

// The drawer with the stereo image and the last seconds of the music, both after EQ and before
// the volume.

METERS_HEIGHT :: 138 + GAP

@(private="file") COLUMNS  :: 600
@(private="file") ROWS     :: 90 // nine per octave
@(private="file") INTERVAL :: 1.0 / 30 // seconds per column
@(private="file") FLOOR_DB :: -90.0
@(private="file") QUIET    :: 1e-4 // peak; anything below is shown as silence

@(private="file")
meters: struct {
	fft:         dsp.FFT,
	history:     [COLUMNS][ROWS]u8, // a ring; the level above FLOOR_DB, 255 for full scale
	next:        int, // the oldest column
	due:         f64,
	texture:     rl.Texture2D,
	pixels:      [ROWS][COLUMNS]rl.Color,
	colors:      [3]rl.Color, // of the theme `pixels` was made with
	peak:        f64, // held, sets the scale of the stereo image
	correlation: f64,
	heard:       bool,
}

toggle_meters :: proc() {
	app.meters_open = !app.meters_open
	if app.meters_open { app.tone_open = false }
}

meters_row :: proc(area: rl.Rectangle) {
	m := &meters
	r := inset(area, GAP, GAP / 2)
	module(r, theme.dock)
	module_head(r)
	samples: [audio.TAP_FRAMES]dsp.Frame
	if app.engine.running { audio.engine_tap(app.engine, &samples) }

	peak: f64
	products: [3]f64 // left with left, right with right, left with right
	for f in samples {
		peak = max(peak, abs(f[0]), abs(f[1]))
		products += {f[0] * f[0], f[1] * f[1], f[0] * f[1]}
	}
	frame := f64(rl.GetFrameTime())
	m.peak = max(peak, m.peak * math.exp(-frame))
	m.heard = peak > QUIET
	if m.heard {
		now := products[2] / max(math.sqrt(products[0] * products[1]), 1e-12)
		m.correlation += (now - m.correlation) * (1 - math.exp(-frame / 0.3))
	}

	top := r.y + 4
	face := rl.Rectangle{r.x + 14, r.y + HEAD + 6, r.height - HEAD - 12, r.height - HEAD - 12}
	text({r.x + 11, top, 120, 24}, "STEREO", theme.muted, .Label)
	explain({r.x, r.y, face.width + 28, r.height}, "The stereo image: upright is mono, wide is stereo, flat is out of phase. A side that is louder leans it over")
	draw_stereo_image(face, samples[len(samples) - 2048:])

	x := face.x + face.width + 14
	rule(x, r.y + HEAD + 10, r.y + r.height - 10)
	x += 14
	draw_correlation({x, r.y, 168, r.height})
	x += 168 + 14
	rule(x, r.y + HEAD + 10, r.y + r.height - 10)
	x += 14
	draw_history({x, r.y, r.x + r.width - 14 - x, r.height}, &samples)
}

@(private="file")
draw_stereo_image :: proc(r: rl.Rectangle, samples: []dsp.Frame) {
	centre := rl.Vector2{r.x + r.width / 2, r.y + r.height / 2}
	reach := r.height / 2
	corners := [4]rl.Vector2{centre - {0, reach}, centre + {reach, 0}, centre + {0, reach}, centre - {reach, 0}}
	rl.DrawPoly(centre, 4, reach, 0, theme.well)
	for corner, i in corners { rl.DrawLineEx(corner, corners[(i + 1) % 4], 1, theme.border) }
	rl.DrawLineEx(corners[0], corners[2], 1, theme.line)
	rl.DrawLineEx(corners[1], corners[3], 1, theme.line)
	if !meters.heard { return }
	// To the edge at every volume, because the shape is what counts.
	scale := reach / f32(meters.peak) / 2
	previous: rl.Vector2
	for f, i in samples {
		p := centre + {f32(f[1] - f[0]), -f32(f[0] + f[1])} * scale
		if i > 0 { rl.DrawLineEx(previous, p, 1, fade(theme.accent, 0.3)) }
		previous = p
	}
}

@(private="file")
draw_correlation :: proc(r: rl.Rectangle) {
	m := &meters
	explain(r, "How alike left and right are: +1 the same, 0 unrelated. Below 0 they cancel each other where they are mixed to mono")
	text({r.x - 3, r.y + 4, 120, 24}, "CORRELATION", theme.muted, .Label)
	color := theme.accent if m.correlation >= 0 else theme.warn
	value := "–"
	if m.heard {
		value = fmt.tprintf("%.2f", abs(m.correlation))
		if m.correlation <= -0.005 { value = fmt.tprintf("−%s", value) } else { value = fmt.tprintf("+%s", value) }
	}
	text({r.x, r.y + HEAD + 14, r.width, 28}, value, color if m.heard else theme.muted, .Title, .Center)
	bar := rl.Rectangle{r.x + 4, r.y + HEAD + 52, r.width - 8, 8}
	sunken(bar, 4)
	middle := bar.x + bar.width / 2
	if m.heard {
		at := middle + bar.width / 2 * f32(clamp(m.correlation, -1, 1))
		// Round only where it ends, like the bar around it.
		fill := rl.Rectangle{min(middle, at), bar.y + 1, abs(at - middle), bar.height - 2}
		rounded(fill, color, fill.height / 2)
		rl.DrawRectangleRec({(middle + min(middle, at)) / 2, fill.y, fill.width / 2, fill.height}, color)
	}
	rl.DrawRectangleRec({middle - 0.5, bar.y - 2, 1, bar.height + 4}, theme.muted)
	for label, i in ([3]string{"−1", "0", "+1"}) {
		text({bar.x + bar.width / 2 * f32(i) - 20, bar.y + 12, 40, 16}, label, theme.muted, .Small, .Center)
	}
}

// Time from left to right, pitch from the bottom up.
@(private="file")
draw_history :: proc(r: rl.Rectangle, samples: ^[audio.TAP_FRAMES]dsp.Frame) {
	m := &meters
	changed := false
	if now := rl.GetTime(); now >= m.due && app.engine.running {
		// Steady while drawing keeps up, and never a burst of equal columns after a pause.
		m.due = max(m.due + INTERVAL, now - INTERVAL)
		if m.fft.size == 0 { m.fft = dsp.fft_make(audio.TAP_FRAMES / 2) }
		mono: [audio.TAP_FRAMES / 2]f64
		for &v, i in mono { f := samples[len(mono) + i]; v = (f[0] + f[1]) / 2 }
		levels: [ROWS]f64
		band_levels(&m.fft, mono[:], levels[:])
		for db, i in levels { m.history[m.next][i] = u8(clamp((db - FLOOR_DB) / -FLOOR_DB, 0, 1) * 255) }
		m.next = (m.next + 1) % COLUMNS
		changed = true
	}
	colors := [3]rl.Color{fade(theme.accent, 0), theme.accent, theme.result} // silence lets the recess show
	if m.texture.id == 0 || changed || colors != m.colors {
		m.colors = colors
		for &line, y in m.pixels {
			for &pixel, x in line {
				t := f32(m.history[(m.next + x) % COLUMNS][ROWS - 1 - y]) / 255
				pixel = rl.ColorLerp(colors[0], colors[1], t / 0.6) if t < 0.6 else rl.ColorLerp(colors[1], colors[2], (t - 0.6) / 0.4)
			}
		}
		if m.texture.id == 0 {
			m.texture = rl.LoadTextureFromImage({data = &m.pixels, width = COLUMNS, height = ROWS, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8})
			rl.SetTextureFilter(m.texture, .BILINEAR)
			rl.SetTextureWrap(m.texture, .CLAMP) // or the newest column would show at the other end
		} else { rl.UpdateTexture(m.texture, &m.pixels) }
	}

	text({r.x - 3, r.y + 4, 120, 24}, "HISTORY", theme.muted, .Label)
	SCALE :: 26
	recess := rl.Rectangle{r.x + SCALE, r.y + HEAD + 6, r.width - SCALE, r.height - HEAD - 12}
	plot := inset(recess, 3, 3)
	at :: proc(plot: rl.Rectangle, freq: f64) -> f32 { return plot.y + plot.height * f32(1 - math.ln(freq / dsp.FREQ_MIN) / math.ln(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN)) }
	for label, i in ([3]string{"100", "1k", "10k"}) {
		text({r.x - 4, at(plot, 100 * math.pow(10, f64(i))) - 8, SCALE, 16}, label, theme.muted, .Small, .Right)
	}
	sunken(recess, 6)
	rl.DrawTexturePro(m.texture, {0, 0, COLUMNS, ROWS}, plot, {}, 0, rl.WHITE)
	if !app.engine.running { text(plot, "Start EQ to see the music here", theme.muted, .Small, .Center) }
	if hovered(plot) {
		mouse := rl.GetMousePosition()
		freq := dsp.FREQ_MIN * math.pow(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN, f64(1 - (mouse.y - plot.y) / plot.height))
		ago := f64((plot.x + plot.width - mouse.x) / plot.width) * COLUMNS * INTERVAL
		tooltip(fmt.tprintf("%s, %.0f s ago. Brighter is louder", format_number(freq, .Hertz), ago))
		rl.DrawRectangleRec({plot.x, mouse.y, plot.width, 1}, fade(theme.text, 0.35))
	}
}
