package main

import "core:math"
import rl "vendor:raylib"

import "audio"
import "dsp"

// The music as it leaves EQ, in bands of a sixth of an octave.
@(private="file") BARS      :: 60
@(private="file") FFT_SIZE  :: audio.TAP_FRAMES
@(private="file") FLOOR_DB  :: -90.0
@(private="file") FALL      :: 40.0 // dB per second

@(private="file")
spectrum: struct {
	fft:    dsp.FFT,
	levels: [BARS]f64, // dB above FLOOR_DB
}

// Full scale is the top of the graph.
draw_spectrum :: proc(plot: rl.Rectangle) {
	if !app.spectrum { return }
	s := &spectrum
	if s.fft.size == 0 { s.fft = dsp.fft_make(FFT_SIZE) }
	mono: [FFT_SIZE]f64
	if app.engine.running {
		frames: [FFT_SIZE]dsp.Frame
		audio.engine_tap(app.engine, &frames)
		for f, i in frames { mono[i] = (f[0] + f[1]) / 2 }
	}
	now: [BARS]f64
	band_levels(&s.fft, mono[:], now[:])
	step := plot.width / BARS
	fall := FALL * f64(rl.GetFrameTime())
	for &level, i in s.levels {
		level = max(now[i] - FLOOR_DB, level - fall, 0)
		height := plot.height * f32(min(level / -FLOOR_DB, 1))
		left, right := snap(plot.x + f32(i) * step) + 1, snap(plot.x + f32(i + 1) * step) - 1
		if height < 1 { continue }
		bar := rl.Rectangle{left, plot.y + plot.height - height, right - left, height}
		top, bottom := fade(theme.accent, 0.24), fade(theme.accent, 0.05)
		rl.DrawRectangleGradientEx(bar, top, bottom, bottom, top)
		bar.height = min(height, 2)
		rl.DrawRectangleRec(bar, fade(theme.accent, 0.45))
	}
}

// The level of music in `levels` bands of equal width in octaves, in dB: a full-scale sine reads 0.
// Windows `samples` in place, as many as the transform takes.
band_levels :: proc(f: ^dsp.FFT, samples, levels: []f64) {
	im := make([]f64, f.size, context.temp_allocator)
	for &v, i in samples { v *= 0.5 - 0.5 * math.cos(math.TAU * f64(i) / f64(f.size)) }
	dsp.fft_run(f, samples, im)
	bin_width := max(app.engine.source_rate, 1) / f64(f.size)
	edge :: proc(i, count: int, bin_width: f64) -> f64 { return dsp.FREQ_MIN * math.pow(dsp.FREQ_MAX / dsp.FREQ_MIN, f64(i) / f64(count)) / bin_width + 0.5 }
	for &db, i in levels {
		// Each bin spreads evenly over its width, so narrow bass bands get their share.
		from, to := edge(i, len(levels), bin_width), edge(i + 1, len(levels), bin_width)
		power: f64
		for bin := int(from); bin < f.size / 2 && f64(bin) < to; bin += 1 {
			power += (samples[bin] * samples[bin] + im[bin] * im[bin]) * (min(to, f64(bin + 1)) - max(from, f64(bin)))
		}
		db = 10 * math.log10(max(power * 4 / (0.375 * f64(f.size) * f64(f.size)), 1e-12)) // 0.375 is the mean square of the Hann window
	}
}
