package dsp

import "core:math"
import "core:testing"

// Measure the compiled result between the fitter's samples, not its internal
// objective. Include the whole audible range to count unwanted spill.
@(private="file")
expect_fit :: proc(t: ^testing.T, measurement, target: Curve, max_bands: int) {
	s: State
	added := auto_eq(&s, measurement, target, .Left, 9, max_bands)
	testing.expect(t, added > 0 && added <= max_bands)
	testing.expect_value(t, s.count, added)
	p, _ := program_make(&s, 48_000)
	before, after: f64
	for i in 0 ..< 997 {
		f := 20 * math.pow(1000, (f64(i) + 0.5) / 997)
		err := curve_at(measurement, f)
		if target != nil { err -= curve_at(target, f) }
		before += err * err
		err += program_response_db(&p, 0, f, 48_000)
		after += err * err
		testing.expect_value(t, program_response_db(&p, 1, f, 48_000), 0)
	}
	before, after = math.sqrt(before / 997), math.sqrt(after / 997)
	testing.expectf(t, before > 0.5 && after < 0.4 * before, "RMS error %v -> %v dB", before, after)
}

@(test)
auto_eq_fits_broad_imports :: proc(t: ^testing.T) {
	measurement, ok := curve_parse("Hz,SPL\n20,73\n50,73\n100,74\n200,77\n400,78\n1000,78\n3000,78\n6000,80\n12000,81\n20000,81\n")
	testing.expect(t, ok)
	defer delete(measurement)
	target, valid := curve_parse("20,92\n60,92\n150,91\n300,90\n1000,90\n2500,90\n5000,89\n10000,88\n20000,88\n")
	testing.expect(t, valid)
	defer delete(target)
	expect_fit(t, measurement, target, 6)
}

@(test)
auto_eq_fits_local_deviations_to_flat :: proc(t: ^testing.T) {
	measurement, ok := curve_parse("20 0\n80 0\n250 0\n500 0\n700 1\n900 6\n1100 1\n1400 0\n2800 0\n3500 -1\n4200 -5\n5000 -1\n6500 0\n12000 0\n20000 0\n")
	testing.expect(t, ok)
	defer delete(measurement)
	expect_fit(t, measurement, nil, 5)
}

@(test)
auto_eq_bounds_the_combined_response_and_preserves_slots :: proc(t: ^testing.T) {
	curve := Curve{{20, 35}, {80, 35}, {300, 30}, {1000, 0}, {3000, -30}, {10_000, -35}, {20_000, -35}}
	s: State
	added := auto_eq(&s, curve, nil, .Right, 3, 4)
	testing.expect_value(t, added, 4)
	p, _ := program_make(&s, 48_000)
	lo, hi: f64
	for i in 0 ..= 4096 {
		f := 20 * math.pow(1000, f64(i) / 4096)
		db := program_response_db(&p, 1, f, 48_000)
		lo, hi = min(lo, db), max(hi, db)
	}
	testing.expectf(t, lo >= -3.000001 && lo < -2 && hi <= 3.000001 && hi > 2, "extrema %v, %v dB", lo, hi)

	full := State{preamp = -5}
	for _ in 0 ..< MAX_BANDS { band_add(&full, Band{freq = 750, gain = 2, q = 1, enabled = true}) }
	band_remove(&full, 2)
	initial := full
	testing.expect_value(t, auto_eq(&full, curve, nil, .Right, 3, 4), 1)
	last := full.bands[MAX_BANDS - 1]
	testing.expect_value(t, last.slot, 2)
	last.slot = 0
	testing.expect(t, last == s.bands[0], "retained filters must not affect the fit")
	testing.expect_value(t, auto_eq(&full, curve, nil, .Right, 3, 4), 0)
	band_remove(&full, MAX_BANDS - 1)
	testing.expect(t, full == initial)
}

@(test)
auto_eq_skips_unsupported_or_insignificant_data :: proc(t: ^testing.T) {
	s: State
	flat := Curve{{20, 0}, {60, 0}, {200, 0}, {600, 0}, {2000, 0}, {6000, 0}, {20_000, 0}}
	partial := Curve{{200, -5}, {500, -5}, {1000, -5}}
	testing.expect_value(t, auto_eq(&s, nil, flat, .Both, 6, 8), 0)
	testing.expect_value(t, auto_eq(&s, partial, partial, .Both, 6, 8), 0)
	testing.expect_value(t, auto_eq(&s, partial, nil, .Both, 0, 8), 0)
	testing.expect_value(t, auto_eq(&s, partial, nil, .Both, 6, 0), 0)
	gap := Curve{{20, 0}, {80, 0}, {2000, 0}, {6000, 0}}
	testing.expect_value(t, auto_eq(&s, gap, partial, .Both, 6, 8), 0)
	testing.expect_value(t, auto_eq(&s, partial, gap, .Both, 6, 8), 0)
	spike := Curve{{20, 0}, {80, 0}, {300, 0}, {630, 0}, {632, -50}, {635, 0}, {2000, 0}, {6000, 0}, {20_000, 0}}
	testing.expect_value(t, auto_eq(&s, spike, nil, .Both, 6, 8), 0)
	testing.expect_value(t, s.count, 0)

	added := auto_eq(&s, flat, partial, .Both, 6, 8)
	testing.expect(t, added > 0)
	for b in s.bands[:s.count] {
		testing.expect(t, b.freq >= 200 && b.freq <= 1000 && b.q <= 4 && abs(b.gain) <= 6)
	}
	repeat: State
	auto_eq(&repeat, flat, partial, .Both, 6, 8)
	testing.expect(t, s == repeat)
}
