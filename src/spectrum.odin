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
	re, im: [FFT_SIZE]f64
	if app.engine.running {
		audio.engine_tap(app.engine, &re)
		for &v, i in re { v *= 0.5 - 0.5 * math.cos(math.TAU * f64(i) / FFT_SIZE) }
		dsp.fft_run(&s.fft, re[:], im[:])
	}
	bin_width := max(app.engine.source_rate, 1) / FFT_SIZE
	step := plot.width / BARS
	fall := FALL * f64(rl.GetFrameTime())
	for &level, i in s.levels {
		// Each bin spreads evenly over its width, so narrow bass bands get their share.
		from := dsp.FREQ_MIN * math.pow(dsp.FREQ_MAX / dsp.FREQ_MIN, f64(i) / BARS) / bin_width + 0.5
		to := dsp.FREQ_MIN * math.pow(dsp.FREQ_MAX / dsp.FREQ_MIN, f64(i + 1) / BARS) / bin_width + 0.5
		power: f64
		for bin := int(from); bin < FFT_SIZE / 2 && f64(bin) < to; bin += 1 {
			power += (re[bin] * re[bin] + im[bin] * im[bin]) * (min(to, f64(bin + 1)) - max(from, f64(bin)))
		}
		// A full-scale sine reads 0 dB; 0.375 is the mean square of the Hann window.
		db := 10 * math.log10(max(power * 4 / (0.375 * FFT_SIZE * FFT_SIZE), 1e-12))
		level = max(db - FLOOR_DB, level - fall, 0)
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
