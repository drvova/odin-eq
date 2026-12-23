package audio

import "core:math"
import "core:testing"

import "../dsp"

@(private="file") RATE :: 48_000.0

@(private="file")
sine :: proc(block: []dsp.Frame, start: int, level: f64) {
	for &f, i in block { f = level * math.sin(math.TAU * 997 * f64(start + i) / RATE) }
}

@(test)
headroom_leaves_safe_audio_unaltered :: proc(t: ^testing.T) {
	h := new(Headroom); defer free(h)
	headroom_init(h, RATE, 1)
	input, output: [4 * BLOCK]dsp.Frame
	sine(input[:], 0, 1)
	output = input
	for i in 0 ..< 4 { headroom_run(h, true, false, output[i * BLOCK:][:BLOCK]) }
	for f in output[:LOOKAHEAD] { testing.expect_value(t, f, dsp.Frame{}) }
	for f, i in output[LOOKAHEAD:] { testing.expect_value(t, f, input[i]) }
}

@(test)
headroom_prevents_clipping_without_a_click :: proc(t: ^testing.T) {
	for factor in ([]int{1, 8}) {
		h := new(Headroom); defer free(h)
		headroom_init(h, RATE, factor)
		n := BLOCK * factor
		block := make([]dsp.Frame, n); defer delete(block)
		last, slope, kink, peak: f64
		for b in 0 ..< 200 {
			for &f, i in block { f = 1.8 * math.sin(math.TAU * 100 * f64(b * n + i) / (RATE * f64(factor))) }
			if b < 50 { for &f in block { f *= 0.5 } }
			headroom_run(h, true, false, block)
			for f in block {
				peak = max(peak, abs(f[0]))
				if b != 50 && b > 0 { kink = max(kink, abs(f[0] - last - slope)) } // the step in the test signal itself
				slope, last = f[0] - last, f[0]
			}
		}
		testing.expectf(t, peak <= 1 && peak > 0.99, "peak %v at factor %d", peak, factor)
		testing.expectf(t, kink < 0.02, "slope changed by %v at factor %d", kink, factor)
	}
}

@(test)
headroom_holds_until_released :: proc(t: ^testing.T) {
	h := new(Headroom); defer free(h)
	headroom_init(h, RATE, 1)
	block: [BLOCK]dsp.Frame
	block[100] = {0, -2}
	headroom_run(h, true, false, block[:])
	for _ in 0 ..< 2000 {
		block = {}
		headroom_run(h, true, false, block[:])
	}
	testing.expectf(t, abs(h.gain - 0.5) < 1e-6, "gain %v", h.gain)

	// Released, it recovers by 3 dB per second, but never past a peak still playing.
	seconds := 0.0
	for release := true; h.gain < 1 && seconds < 5; release = false {
		block = {}
		headroom_run(h, true, release, block[:])
		seconds += BLOCK / RATE
	}
	testing.expectf(t, abs(seconds - 2) < 0.1, "recovered in %v s", seconds)
	for b in 0 ..< 400 {
		sine(block[:], b * BLOCK, 1.5)
		headroom_run(h, true, true, block[:]) // as while a control is being dragged
		for f in block { testing.expect(t, abs(f[0]) <= 1) }
	}
}

// The whole render path without a device: a loud tone, 12 dB of preamp, no volume cut.
@(test)
engine_reports_and_applies_headroom :: proc(t: ^testing.T) {
	e := new(Engine); defer free(e)
	e.config = {factor = 1}
	e.source_rate, e.sample_rate = RATE, RATE
	prepare(e, nil)
	e.running = true // no threads or devices; this test calls the renderer itself
	state := dsp.State{preamp = 12}
	program, _ := dsp.program_make(&state, RATE)
	tone := Tone{on = true, freq = 997, level_db = -6}
	for on in ([]bool{false, true}) {
		engine_publish(e, &program, tone, 0, {headroom = on})
		for _ in 0 ..< 400 { render_block(e) }
		engine_meters(e) // discard the transition
		for _ in 0 ..< 100 { render_block(e) }
		m := engine_meters(e)
		testing.expect_value(t, m.clipped, !on)
		db := engine_headroom_db(e)
		testing.expectf(t, abs(db - (-6 if on else 0)) < 0.05, "headroom %v dB with AHR %v", db, on)
		testing.expect(t, !on || (m.output <= 1 && m.output > 0.99))
	}
}

@(test)
headroom_sees_peaks_between_samples :: proc(t: ^testing.T) {
	for factor in ([]int{1, 2, 4}) {
		h := new(Headroom); defer free(h)
		headroom_init(h, RATE, factor)
		n := BLOCK * factor
		block := make([]dsp.Frame, n); defer delete(block)
		// A quarter of the rate, 45 degrees off: samples at 0.92, the curve through them at 1.3.
		highest: f64
		for b in 0 ..< 20 {
			for &f, i in block { f = {1.3 * math.sin(math.PI / 2 * f64(b * n + i) + math.PI / 4), 0} if b >= 5 else {} }
			headroom_run(h, true, false, block)
			for f in block { highest = max(highest, abs(f[0])) }
		}
		// The abrupt start may overshoot a little further, never less.
		testing.expectf(t, h.gain < 1 / 1.3 + 0.002 && h.gain > 0.8 / 1.3, "gain %v at factor %d", h.gain, factor)
		testing.expectf(t, highest < 0.75, "samples reach %v at factor %d", highest, factor)
	}
}
