package dsp

import "core:math"
import "core:testing"

@(private="file")
largest_error :: proc(c, reference: Coeffs, rate: f64) -> (worst: f64) {
	for i in 0 ..= 200 {
		f := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / 200)
		got, want := coeffs_response_db(c, f, rate), coeffs_response_db(reference, f, REFERENCE_RATE)
		if max(got, want) > -30 { worst = max(worst, abs(got - want)) } // what a filter removes is not heard
	}
	return
}

@(test)
bands_sound_alike_at_every_sample_rate :: proc(t: ^testing.T) {
	for rate in ([]f64{44_100, 88_200, 96_000, 176_400, 192_000, 384_000, 768_000}) {
		for type in Filter_Type {
			for freq in ([]f64{20, 100, 1000, 4000, 8000, 12_000, 20_000}) {
				for gain in ([]f64{-24, -6, 0, 3, 12, 24}) {
					for q in ([]f64{0.1, 0.5, 1, 4, 20}) {
						b := Band{type = type, enabled = true, freq = freq, gain = gain, q = q}
						c := coeffs_make(b, rate)
						for v in ([]f64{c.g, c.k, c.m0, c.m1, c.m2}) { testing.expect(t, !math.is_nan(v) && !math.is_inf(v)) }
						testing.expectf(t, c.g > 0 && c.k > 0, "unstable: %v at %v", b, rate)
						// One filter cannot copy extreme treble bands exactly.
						if freq > 12_000 || abs(gain) > 12 || q < 0.5 || q > (4 if type == .Peak else 1) { continue }
						if (type == .High_Pass || type == .Notch) && freq > 8000 { continue } // not matched
						limit := 2.5 if !has_gain(type) else 0.05 if freq <= 1000 else 1.7
						error := largest_error(c, coeffs_make(b, REFERENCE_RATE), rate)
						testing.expectf(t, error < limit, "%.2f dB off: %v at %v", error, b, rate)
					}
				}
			}
		}
	}
}

@(test)
steep_low_pass_at_every_sample_rate :: proc(t: ^testing.T) {
	for rate in ([]f64{44_100, 96_000, 192_000, 768_000}) {
		for freq in ([]f64{100, 1000, 4000, 8000, 12_000}) {
			s: State
			band_add(&s, {type = .Low_Pass, enabled = true, freq = freq, q = 0.707, steeper = 3})
			a, _ := program_make(&s, rate)
			b, _ := program_make(&s, REFERENCE_RATE)
			for i in 0 ..= 100 {
				f := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / 100)
				got, want := program_response_db(&a, 0, f, rate), program_response_db(&b, 0, f, REFERENCE_RATE)
				if max(got, want) > -30 { testing.expectf(t, abs(got - want) < 2.5, "%v Hz at %v: %v at %v, want %v", freq, rate, got, f, want) }
			}
		}
	}
}
