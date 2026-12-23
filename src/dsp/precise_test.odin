package dsp

import "core:math"
import "core:testing"

// Response of actual samples at one frequency, independent of the FFT and cepstrum.
@(private="file")
response_db :: proc(samples: []f64, freq, sample_rate: f64) -> f64 {
	re, im: f64
	for v, i in samples {
		w := math.TAU * freq * f64(i) / sample_rate
		re += v * math.cos(w)
		im -= v * math.sin(w)
	}
	return 20 * math.log10(math.hypot(re, im))
}

@(private="file")
MEASUREMENT :: "20 -4\n60 -2\n200 1\n1000 0\n2500 2\n3500 -5\n6000 4\n9000 -3\n20000 -6\n"

@(test)
precise_filter_reaches_the_target :: proc(t: ^testing.T) {
	measurement, _ := curve_parse(MEASUREMENT)
	defer delete(measurement)
	correction, ok := precise_correction(measurement, nil, 12)
	defer delete(correction)
	testing.expect(t, ok)
	for rate in ([]f64{44_100, 96_000}) {
		m := precise_impulse({correction, nil}, rate)
		defer impulse_destroy(&m)
		for f in ([]f64{35, 60, 200, 1000, 3500, 7000, 15_000}) {
			left := curve_at(measurement, f) + response_db(m.samples[0], f, rate)
			testing.expectf(t, abs(left) < 0.4, "%v Hz at %v: %v dB from target", f, rate, left)
			testing.expect(t, abs(response_db(m.samples[1], f, rate)) < 1e-6)
		}
		// Minimum phase: the energy arrives at the start.
		early, total: f64
		for v, i in m.samples[0] {
			total += v * v
			if f64(i) < 0.001 * rate { early += v * v }
		}
		testing.expectf(t, early > 0.9 * total, "only %v of the energy in the first ms", early / total)
	}
}

@(test)
precise_correction_respects_limit_and_coverage :: proc(t: ^testing.T) {
	c, ok := precise_correction(Curve{{200, -30}, {500, -30}, {1000, 30}}, nil, 6)
	defer delete(c)
	testing.expect(t, ok)
	for p in c {
		testing.expect(t, abs(p.db) <= 6)
		if p.freq < 180 || p.freq > 1100 { testing.expect_value(t, p.db, 0) }
	}
	_, needed := precise_correction(Curve{{20, 0}, {200, 0}, {2000, 0}, {20_000, 0}}, nil, 6)
	testing.expect(t, !needed)
}

@(test)
precise_export_contains_bands_and_never_clips :: proc(t: ^testing.T) {
	measurement, _ := curve_parse(MEASUREMENT)
	defer delete(measurement)
	correction, _ := precise_correction(measurement, nil, 12)
	defer delete(correction)
	m := precise_impulse({correction, correction}, 48_000)
	defer impulse_destroy(&m)
	s := State{auto_preamp = true}
	band_add(&s, {type = .Low_Shelf, enabled = true, freq = 100, gain = 5, q = 0.7})
	band_add(&s, {type = .Peak, enabled = true, freq = 2000, gain = -4, q = 1, channel = .Right})

	samples := precise_render(&s, &m, 88_200, 0)
	data := impulse_format(samples, 88_200)
	delete(samples[0]); delete(samples[1])
	defer delete(data)
	read, error := impulse_parse(data)
	defer impulse_destroy(&read)
	testing.expect_value(t, error, "")
	testing.expect_value(t, read.sample_rate, 88_200)
	program, preamp := program_make(&s, 88_200, &m)
	for f in ([]f64{40, 100, 900, 2000, 5000, 12_000}) {
		for side in 0 ..< 2 {
			got := response_db(read.samples[side], f, 88_200)
			want := curve_at(m.curves[side], f) + program_response_db(&program, side, f, 88_200) + preamp
			testing.expectf(t, abs(got - want) < 0.1, "side %d at %v Hz: %v, want %v", side, f, got, want)
			testing.expect(t, got < 0.05)
		}
	}
}

@(test)
stereo_measurements_keep_their_imbalance :: proc(t: ^testing.T) {
	pair, ok := curve_parse_pair("20 80\n1000 80\n20000 80\n", "Hz;dB\n20;77\n1000;77\n20000;77\n")
	testing.expect(t, ok)
	defer { delete(pair[0]); delete(pair[1]) }
	testing.expect(t, abs(pair[0][1].db - 1.5) < 1e-9 && abs(pair[1][1].db + 1.5) < 1e-9)
	_, bad := curve_parse_pair("20 80\n1000 80\n", "nothing")
	testing.expect(t, !bad)
}

@(test)
refitting_replaces_only_overlapping_auto_bands :: proc(t: ^testing.T) {
	curve := Curve{{20, 0}, {80, 0}, {300, 5}, {1000, 6}, {3000, 0}, {10_000, 0}, {20_000, 0}}
	s: State
	band_add(&s, {type = .Low_Shelf, enabled = true, freq = 80, gain = 3, q = 0.7})
	testing.expect(t, auto_eq(&s, curve, nil, .Left, 6, 4) > 0)
	testing.expect(t, auto_eq(&s, curve, nil, .Right, 6, 4) > 0)
	once := s
	fitted_remove(&s, .Right)
	auto_eq(&s, curve, nil, .Right, 6, 4)
	testing.expect_value(t, s.count, once.count)
	text := preset_format(&s, 0)
	defer delete(text)
	read, skipped := preset_parse(text)
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, read.count, s.count)
	for b, i in read.bands[:read.count] { testing.expect_value(t, b.fitted, s.bands[i].fitted) }
	fitted_remove(&read, .Both)
	testing.expect_value(t, read.count, 1)
	testing.expect_value(t, read.bands[0].type, Filter_Type.Low_Shelf)
}

// What another app hears from the file: ordinary filters only, our comments ignored.
@(test)
exported_preset_carries_tilt_and_separate_channels :: proc(t: ^testing.T) {
	s := State{tilt = 0.8, contrast = 2}
	band_add(&s, {type = .Peak, enabled = true, freq = 300, gain = 4, q = 1, channel = .Left})
	band_add(&s, {type = .Peak, enabled = true, freq = 5000, gain = -6, q = 2, channel = .Right})
	text := preset_format(&s, 0)
	defer delete(text)
	at := 0
	plain := make([]byte, len(text))
	defer delete(plain)
	copy(plain, text)
	for c, i in plain {
		if c == '#' { at = i; plain[i + 2] = '-' } // spoil every tag
	}
	testing.expect(t, at > 0)
	other, skipped := preset_parse(string(plain))
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, other.tilt, 0)
	want, _ := program_make(&s, 48_000)
	got, _ := program_make(&other, 48_000)
	for f in ([]f64{25, 300, 633, 5000, 16_000}) {
		for side in 0 ..< 2 {
			a, b := program_response_db(&got, side, f, 48_000), program_response_db(&want, side, f, 48_000)
			testing.expectf(t, abs(a - b) < 0.02, "side %d at %v Hz: %v, want %v", side, f, a, b)
		}
	}
}

@(test)
edits_to_auto_bands_survive_a_refit :: proc(t: ^testing.T) {
	curve := Curve{{20, 0}, {80, 0}, {300, 5}, {1000, 6}, {3000, 0}, {10_000, -4}, {20_000, 0}}
	plain: State
	auto_eq(&plain, curve, nil, .Both, 6, 5)
	testing.expect(t, plain.count >= 3)

	// Edit one of each kind: gain, tuning with channel, and switched off.
	s := plain
	s.bands[0].gain += 2
	s.bands[1].freq *= 1.3
	s.bands[1].channel = .Left
	s.bands[2].enabled = false
	edited, _ := program_make(&s, 48_000)

	text := preset_format(&s, 0) // the edits must also survive saving
	defer delete(text)
	read, skipped := preset_parse(text)
	testing.expect_value(t, skipped, 0)
	fitted_remove(&read, .Both)
	auto_eq(&read, curve, nil, .Both, 6, 5)
	once := read
	fitted_remove(&read, .Both)
	auto_eq(&read, curve, nil, .Both, 6, 5)
	testing.expect_value(t, read.count, once.count)

	got, _ := program_make(&read, 48_000)
	for f in ([]f64{30, 150, 400, 900, 2000, 6000, 10_000, 15_000}) {
		for side in 0 ..< 2 {
			a, b := program_response_db(&got, side, f, 48_000), program_response_db(&edited, side, f, 48_000)
			testing.expectf(t, abs(a - b) < 0.05, "side %d at %v Hz: %v, want %v", side, f, a, b)
		}
	}
}
