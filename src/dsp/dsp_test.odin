package dsp

import "core:math"
import "core:strings"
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
	#partial switch b.type {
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
		if !has_gain(type) { continue }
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
	testing.expect_value(t, s.count, 2)
	testing.expect_value(t, s.preamp, -6.1)
	testing.expect_value(t, skipped, 3)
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

// Against the textbook formulas of analogue filters, which these follow far below half the rate.
@(test)
passes_and_notch_have_the_textbook_response :: proc(t: ^testing.T) {
	for type in ([]Filter_Type{.High_Pass, .Low_Pass, .Notch}) {
		for q in ([]f64{0.5, 0.707, 4}) {
			for rate in ([]f64{48_000, 192_000}) {
				c := coeffs_make({type = type, enabled = true, freq = 200, q = q, gain = 7}, rate) // the gain is ignored
				for freq in ([]f64{20, 100, 180, 300, 1000}) {
					x := freq / 200
					below := math.hypot(1 - x * x, x / q)
					want: f64
					#partial switch type {
					case .High_Pass: want = x * x / below
					case .Low_Pass:  want = 1 / below
					case .Notch:     want = abs(1 - x * x) / below
					}
					got := coeffs_response_db(c, freq, rate)
					testing.expectf(t, abs(got - 20 * math.log10(want)) < 0.15, "%v Q %v at %v Hz: %v, want %v", type, q, freq, got, 20 * math.log10(want))
				}
			}
		}
	}
	s := state_of(Band{type = .High_Pass, enabled = true, freq = 200, q = 0.707})
	program, _ := program_make(&s, FS)
	program.gain = 1
	p := new(Processor); defer free(p)
	processor_init(p, FS)
	processor_set(p, &program)
	testing.expect(t, abs(measure_db(p, 50, 0) + 24.1) < 0.1)
}

@(test)
passes_and_notch_in_presets :: proc(t: ^testing.T) {
	s := state_of(
		Band{type = .High_Pass, enabled = true, freq = 30, q = 0.71},
		Band{type = .Notch, enabled = true, freq = 50, q = 10, channel = .Left},
		Band{type = .Low_Pass, freq = 15_000, q = 1.2, channel = .Side},
	)
	text := preset_format(&s, 0)
	defer delete(text)
	got, skipped := preset_parse(text)
	testing.expect(t, got == s && skipped == 0, text)
	plain, none := preset_parse("Filter 1: ON HP Fc 30 Hz\nFilter 2: ON LP Fc 15000 Hz\nFilter 3: ON NO Fc 50 Hz\n")
	testing.expect(t, none == 0 && plain.count == 3 && abs(plain.bands[0].q - 0.7071) < 1e-4)
}

// Against the formula of Butterworth filters, 1 / (1 + x^2n) in power.
@(test)
steep_passes_are_butterworth :: proc(t: ^testing.T) {
	for type in ([]Filter_Type{.High_Pass, .Low_Pass}) {
		for steeper in 0 ..= MAX_STEEPER {
			program := program_of(Band{type = type, enabled = true, freq = 200, q = math.SQRT_TWO / 2, steeper = steeper})
			defer free(program)
			for freq in ([]f64{50, 100, 180, 200, 230, 400, 800}) {
				x := freq / 200 if type == .Low_Pass else 200 / freq
				want := -10 * math.log10(1 + math.pow(x, f64(4 * (steeper + 1))))
				got := program_response_db(program, 0, freq, FS)
				testing.expectf(t, abs(got - want) < 0.1 + 0.01 * abs(want), "%v %d at %v Hz: %v, want %v", type, steeper, freq, got, want)
			}
		}
	}
	// The real filter, in one channel and turned off again.
	band := Band{type = .High_Pass, channel = .Right, enabled = true, freq = 200, q = 0.7071, steeper = 3}
	program := program_of(band)
	defer free(program)
	p := new(Processor); defer free(p)
	processor_init(p, FS)
	processor_set(p, program)
	testing.expect(t, abs(measure_db(p, 100, 1) + 48.2) < 0.2)
	testing.expect(t, abs(measure_db(p, 100, 0)) < 0.01)
	band.enabled = false
	off := program_of(band)
	defer free(off)
	processor_set(p, off)
	testing.expect(t, abs(measure_db(p, 100, 1)) < 0.01 && p.count == {})
}

// States and programs are large, so a test with several keeps them off the stack.
@(private="file")
program_of :: proc(bands: ..Band) -> ^Program {
	s := new(State); defer free(s)
	for b in bands { band_add(s, b) }
	p := new(Program)
	p^, _ = program_make(s, FS)
	p.gain = 1
	return p
}

@(test)
steep_passes_in_presets :: proc(t: ^testing.T) {
	s := state_of(
		Band{type = .High_Pass, enabled = true, freq = 30, q = 0.71, steeper = 3},
		Band{type = .Peak, enabled = true, freq = 1000, gain = 3, q = 1},
		Band{type = .Low_Pass, freq = 15_000, q = 1.2, channel = .Side, steeper = 1},
	)
	text := preset_format(&s, 0)
	defer delete(text)
	got, skipped := preset_parse(text)
	testing.expect(t, got == s && skipped == 0, text)

	// Another app sees the same sound, and so does EQ after an edit there.
	plain, _ := strings.replace_all(text, SLOPE_TAG, "# edited", context.temp_allocator)
	parts, none := preset_parse(plain)
	testing.expect(t, none == 0 && parts.count == 7)
	one, many := program_of(..s.bands[:s.count]), program_of(..parts.bands[:parts.count])
	defer { free(one); free(many) }
	for freq in ([]f64{20, 25, 30, 40, 200}) { testing.expect(t, abs(program_response_db(one, 0, freq, FS) - program_response_db(many, 0, freq, FS)) < 0.05) }
	edited, _ := strings.replace(text, "Fc 30.00", "Fc 31.00", 1, context.temp_allocator)
	got, skipped = preset_parse(edited)
	testing.expect(t, got.count == 6 && skipped == 0 && got.bands[0].freq == 31)
}

@(test)
steep_passes_are_limited :: proc(t: ^testing.T) {
	steep := Band{type = .High_Pass, enabled = true, freq = 30, q = 0.71, steeper = 3}
	full := new(State); defer free(full)
	// There is room for a limited number, and a removed one makes room again.
	for _ in 0 ..< MAX_STEEP { _, ok := band_add(full, steep); testing.expect(t, ok) }
	_, ok := band_add(full, steep)
	testing.expect(t, !ok && full.count == MAX_STEEP)
	band_remove(full, 3)
	index: int
	index, ok = band_add(full, steep)
	testing.expect(t, ok && full.bands[index].extra == 4)
}

@(test)
only_the_change_is_left :: proc(t: ^testing.T) {
	p := new(Processor); defer free(p)
	play :: proc(p: ^Processor, program: ^Program, freq: f64, side := 0) -> f64 {
		program.only_change = true
		processor_init(p, FS)
		processor_set(p, program)
		return measure_db(p, freq, side)
	}
	// Twice the level is the music and as much again; half the level leaves half of it out.
	double := program_of(Band{type = .Peak, enabled = true, freq = 1000, gain = 20 * math.log10(2.0), q = 4, channel = .Left}); defer free(double)
	testing.expect(t, abs(play(p, double, 1000)) < 0.01)
	testing.expect(t, play(p, double, 50) < -40)
	testing.expect(t, play(p, double, 1000, 1) < -200, "the other channel is unchanged, so nothing is left")
	half := program_of(Band{type = .Peak, enabled = true, freq = 1000, gain = -20 * math.log10(2.0), q = 4}); defer free(half)
	testing.expect(t, abs(play(p, half, 1000) + 6.02) < 0.01)
	gone := program_of(Band{type = .Notch, enabled = true, freq = 1000, q = 4}); defer free(gone)
	testing.expect(t, abs(play(p, gone, 1000)) < 0.01)
	// And back to the music, exactly.
	flat := new(Program); defer free(flat)
	flat.gain = 1
	processor_set(p, flat)
	frames := make([]Frame, 96_000); defer delete(frames)
	for &f, i in frames { f = math.sin(f64(i)) }
	processor_run(p, frames)
	testing.expect(t, frames[95_999] == Frame(math.sin(f64(95_999))))
}
