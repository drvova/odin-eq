package dsp

import "core:math"
import "core:testing"

@(private="file")
FS :: 48_000.0

@(private="file")
state_of :: proc(bands: ..Band) -> (s: State) {
	for b in bands { band_add(&s, b) }
	return
}

@(private="file")
// Steady-state gain of a settled processor for one side, measured with a sine.
measure_db :: proc(p: ^Processor, freq: f64, side: int) -> f64 {
	frames := make([]Frame, 48_000)
	defer delete(frames)
	for &f, i in frames { f = math.sin(math.TAU * freq * f64(i) / FS) }
	processor_run(p, frames)
	re, im: f64
	tail := frames[24_000:]
	for f, i in tail {
		w := math.TAU * freq * f64(i) / FS
		re += f[side] * math.cos(w)
		im += f[side] * math.sin(w)
	}
	return 20 * math.log10(2 * math.hypot(re, im) / f64(len(tail)))
}

// RBJ cookbook biquad magnitude: an independent formulation of the same filters.
@(private="file")
rbj_db :: proc(b: Band, freq: f64) -> f64 {
	A := math.pow(10, b.gain / 40)
	w0 := math.TAU * b.freq / FS
	c, alpha := math.cos(w0), math.sin(w0) / (2 * b.q)
	r := 2 * math.sqrt(A) * alpha
	n, d: [3]f64
	switch b.type {
	case .Peak:
		n = {1 + alpha * A, -2 * c, 1 - alpha * A}
		d = {1 + alpha / A, -2 * c, 1 - alpha / A}
	case .Low_Shelf:
		n = {A * ((A + 1) - (A - 1) * c + r), 2 * A * ((A - 1) - (A + 1) * c), A * ((A + 1) - (A - 1) * c - r)}
		d = {(A + 1) + (A - 1) * c + r, -2 * ((A - 1) + (A + 1) * c), (A + 1) + (A - 1) * c - r}
	case .High_Shelf:
		n = {A * ((A + 1) + (A - 1) * c + r), -2 * A * ((A - 1) + (A + 1) * c), A * ((A + 1) + (A - 1) * c - r)}
		d = {(A + 1) - (A - 1) * c + r, 2 * ((A - 1) - (A + 1) * c), (A + 1) - (A - 1) * c - r}
	}
	mag :: proc(k: [3]f64, w: f64) -> f64 {
		return math.hypot(k[0] + k[1] * math.cos(w) + k[2] * math.cos(2 * w), k[1] * math.sin(w) + k[2] * math.sin(2 * w))
	}
	w := math.TAU * freq / FS
	return 20 * math.log10(mag(n, w) / mag(d, w))
}

@(test)
response_matches_rbj_cookbook :: proc(t: ^testing.T) {
	for type in Filter_Type {
		for gain in ([]f64{-12, -3, 6, 18}) {
			for q in ([]f64{0.5, 0.71, 4}) {
				for fc in ([]f64{40, 1000, 12_000}) {
					b := Band{type = type, enabled = true, freq = fc, gain = gain, q = q}
					for f in ([]f64{20, 100, 950, 1000, 5000, 12_000, 19_000}) {
						got, want := coeffs_response_db(coeffs_make(b, FS), f, FS), rbj_db(b, f)
						testing.expectf(t, abs(got - want) < 1e-6, "%v at %v Hz: %v, want %v", b, f, got, want)
					}
				}
			}
		}
	}
}

@(test)
audio_matches_displayed_response :: proc(t: ^testing.T) {
	s := state_of(
		Band{type = .Low_Shelf, enabled = true, freq = 100, gain = 6, q = 0.71},
		Band{type = .Peak, enabled = true, freq = 3000, gain = -5, q = 2},
		Band{type = .High_Shelf, enabled = true, freq = 9000, gain = 4, q = 0.71, channel = .Right},
		Band{type = .Peak, enabled = false, freq = 1000, gain = 12, q = 1},
	)
	program, _ := program_make(&s, FS)
	for f in ([]f64{50, 1000, 3000, 12_000}) {
		for side in 0 ..< 2 {
			p := new(Processor); defer free(p)
			processor_init(p, FS)
			processor_set(p, &program)
			got, want := measure_db(p, f, side), program_response_db(&program, side, f, FS)
			testing.expectf(t, abs(got - want) < 0.001, "side %d at %v Hz: %v, want %v", side, f, got, want)
		}
	}
}

@(test)
auto_preamp_prevents_boost :: proc(t: ^testing.T) {
	s := state_of(Band{type = .Peak, enabled = true, freq = 997, gain = 9, q = 18})
	s.auto_preamp = true
	_, db := program_make(&s, FS)
	testing.expectf(t, abs(db + 9) < 0.001, "preamp %v", db)
}

@(test)
bypass_is_transparent_apart_from_preamp :: proc(t: ^testing.T) {
	s := state_of(Band{type = .Peak, enabled = true, freq = 1000, gain = 12, q = 1})
	s.preamp = -6
	program, _ := program_make(&s, FS)
	program.bypass = true
	p := new(Processor); defer free(p)
	processor_init(p, FS)
	processor_set(p, &program)
	got := measure_db(p, 1000, 0)
	testing.expectf(t, abs(got + 6) < 0.001, "gain %v", got)
}

@(test)
live_edits_do_not_click :: proc(t: ^testing.T) {
	// A click is a kink: an abrupt change of slope. Slope alone is no evidence, since
	// a large frequency edit legitimately glides quickly through the spectrum.
	p := new(Processor); defer free(p)
	processor_init(p, FS)
	s := state_of(Band{type = .Peak, enabled = true, freq = 100, gain = 12, q = 1})
	program, _ := program_make(&s, FS)
	processor_set(p, &program)
	previous, slope, kink: f64
	for block in 0 ..< 400 {
		switch block {
		case 100: s.bands[0].freq = 8000
		case 200: s.bands[0].gain = -12
		case 300: band_remove(&s, 0)
		}
		program, _ = program_make(&s, FS)
		processor_set(p, &program)
		frames: [480]Frame
		for &f, i in frames { f = math.sin(math.TAU * 100 * f64(block * 480 + i) / FS) }
		processor_run(p, frames[:])
		for f in frames {
			kink = max(kink, abs(f[0] - previous - slope))
			slope = f[0] - previous
			previous = f[0]
		}
	}
	testing.expectf(t, kink < 0.01, "slope changed by %v in one sample", kink)
	testing.expect(t, !p.stages[0][0].running, "removed band should release its stage")
}

@(test)
removing_a_band_keeps_other_slots :: proc(t: ^testing.T) {
	b := Band{enabled = true, freq = 1000, q = 1}
	s := state_of(b, b, b)
	band_remove(&s, 0)
	testing.expect_value(t, s.bands[0].slot, 1)
	testing.expect_value(t, s.bands[1].slot, 2)
	i, _ := band_add(&s, b)
	testing.expect_value(t, s.bands[i].slot, 0)
}

@(test)
preset_round_trip :: proc(t: ^testing.T) {
	s := state_of(
		Band{type = .Low_Shelf, enabled = true, freq = 105, gain = 5.5, q = 0.7},
		Band{type = .Peak, enabled = false, freq = 2500.25, gain = -3.25, q = 1.41, channel = .Left},
		Band{type = .High_Shelf, enabled = true, freq = 10_000, gain = 2, q = 0.7},
	)
	s.preamp = -6.5
	text := preset_format(&s, s.preamp)
	defer delete(text)
	got, skipped := preset_parse(text)
	testing.expect_value(t, skipped, 0)
	testing.expect(t, got == s, text)
}

@(test)
preset_reports_unsupported_lines :: proc(t: ^testing.T) {
	s, skipped := preset_parse("\ufeffPreamp: -6.1 dB\r\n# note\r\nFilter 1: ON PK Fc 38 Hz Gain 8.0 dB Q 1.00\r\nFilter 2: ON LP Fc 90 Hz\r\nFilter 3: ON LS Fc 90 Hz Gain 3 dB\r\nChannel: SUB\r\nFilter 4: ON PK Fc 50 Hz Gain 2 dB Q 1\r\n")
	testing.expect_value(t, s.count, 1)
	testing.expect_value(t, s.preamp, -6.1)
	testing.expect_value(t, skipped, 4)
}

@(test)
curve_parsing_and_interpolation :: proc(t: ^testing.T) {
	c, ok := curve_parse("Frequency,SPL\n10000,80\n100,90\n1000,90\n")
	defer delete(c)
	testing.expect(t, ok)
	testing.expect_value(t, c[0].freq, 100)
	mid := curve_at(c, 3162.2776601683795) - curve_at(c, 1000)
	testing.expectf(t, abs(mid + 5) < 1e-6, "log midpoint %v", mid)
	_, bad := curve_parse("no numbers here\n1000,5")
	testing.expect(t, !bad)
}

// The predicted loudness against tones that really went through the filters.
@(test)
level_matches_processed_audio :: proc(t: ^testing.T) {
	RATE :: 48_000.0
	TONES :: 60
	s: State
	band_add(&s, {type = .Low_Shelf, enabled = true, freq = 200, gain = 9, q = 0.7})
	band_add(&s, {type = .Peak, channel = .Left, enabled = true, freq = 3000, gain = -12, q = 1})
	band_add(&s, {type = .Peak, channel = .Side, enabled = true, freq = 1000, gain = 8, q = 0.8})
	program, _ := program_make(&s, RATE)
	program.gain = 1
	p := new(Processor); defer free(p)
	processor_init(p, RATE)
	processor_set(p, &program)

	before, after: f64
	block: [256]Frame
	for b in 0 ..< 600 {
		for &f, i in block {
			f = 0
			time := f64(b * len(block) + i) / RATE
			for tone in 0 ..< TONES {
				// Alternate in-phase and quadrature channels, so that they are unrelated.
				phase := math.TAU * FREQ_MIN * math.pow(f64(1000), (f64(tone) + 0.5) / TONES) * time
				f += {math.sin(phase), math.cos(phase)}
			}
		}
		if b >= 100 { for f in block { before += f[0] * f[0] + f[1] * f[1] } }
		processor_run(p, block[:])
		if b >= 100 { for f in block { after += f[0] * f[0] + f[1] * f[1] } }
	}
	measured := 10 * math.log10(after / before)
	predicted := program_level_db(&program, RATE)
	testing.expectf(t, abs(measured - predicted) < 0.3, "predicted %v dB, measured %v dB", predicted, measured)
}

@(test)
measurement_number_formats :: proc(t: ^testing.T) {
	// The same three points, as different programs and regions write them.
	files := []string{
		"frequency,raw\n20.5,83.25\n1000,80\n20000,75.5\n",
		"* Freq(Hz) SPL(dB) Phase\n20.5 83.25 0.0\n1000 80 0.0\n20000 75.5 0.0\n",
		"20.5, 83.25, 0.1\n1000, 80, 0.1\n20000, 75.5, 0.1\n",
		"\ufeff20,5;83,25\n1000;80\n20000;75,5\n",
		"Frequenz\tPegel\r\n20,5\t83,25\t0,0\r\n1000,0\t80,0\t0,0\r\n20000\t75,5\t0,0\r\n",
		"\"20,5\",\"83,25\"\n\"1000\",\"80\"\n\"20000\",\"75,5\"\n",
		"20,5 ; 83,25\n1000 ; 80\n20000 ; 75,5\n",
	}
	for file, i in files {
		curve, ok := curve_parse(file)
		defer delete(curve)
		if !testing.expectf(t, ok && len(curve) == 3, "file %d: %d points", i, len(curve)) { continue }
		testing.expectf(t, curve[0].freq == 20.5 && curve[1].freq == 1000 && curve[2].freq == 20_000, "file %d: %v", i, curve)
		testing.expectf(t, abs(curve[0].db - curve[1].db - 3.25) < 1e-9 && abs(curve[1].db - curve[2].db - 4.5) < 1e-9, "file %d: %v", i, curve)
	}
	whole, ok := curve_parse("20,83\n1000,80\n") // whole numbers, comma-separated
	defer delete(whole)
	testing.expect(t, ok && whole[0].freq == 20 && abs(whole[0].db - whole[1].db - 3) < 1e-9)
}
