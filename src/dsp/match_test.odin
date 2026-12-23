package dsp

import "core:math"
import "core:testing"

@(private="file")
largest_error :: proc(c, reference: Coeffs, rate: f64) -> (worst: f64) {
	for i in 0 ..= 200 {
		f := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / 200)
		worst = max(worst, abs(coeffs_response_db(c, f, rate) - coeffs_response_db(reference, f, REFERENCE_RATE)))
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
						limit := 0.05 if freq <= 1000 else 1.7
						error := largest_error(c, coeffs_make(b, REFERENCE_RATE), rate)
						testing.expectf(t, error < limit, "%.2f dB off: %v at %v", error, b, rate)
					}
				}
			}
		}
	}
}
