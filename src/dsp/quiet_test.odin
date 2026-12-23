package dsp

import "core:math"
import "core:testing"

// ISO 226:2003, table 1 and formula (1).
@(private="file") Contour_Point :: struct { freq, exponent, transfer, threshold: f64 }

@(private="file")
CONTOUR := [29]Contour_Point{
	{20, 0.532, -31.6, 78.5}, {25, 0.506, -27.2, 68.7}, {31.5, 0.480, -23.0, 59.5}, {40, 0.455, -19.1, 51.1},
	{50, 0.432, -15.9, 44.0}, {63, 0.409, -13.0, 37.5}, {80, 0.387, -10.3, 31.5}, {100, 0.367, -8.1, 26.5},
	{125, 0.349, -6.2, 22.1}, {160, 0.330, -4.5, 17.9}, {200, 0.315, -3.1, 14.4}, {250, 0.301, -2.0, 11.4},
	{315, 0.288, -1.1, 8.6}, {400, 0.276, -0.4, 6.2}, {500, 0.267, 0.0, 4.4}, {630, 0.259, 0.3, 3.0},
	{800, 0.253, 0.5, 2.2}, {1000, 0.250, 0.0, 2.4}, {1250, 0.246, -2.7, 3.5}, {1600, 0.244, -4.1, 1.7},
	{2000, 0.243, -1.0, -1.3}, {2500, 0.243, 1.7, -4.2}, {3150, 0.243, 2.5, -6.0}, {4000, 0.242, 1.2, -5.4},
	{5000, 0.242, -2.1, -1.5}, {6300, 0.245, -7.1, 6.0}, {8000, 0.254, -11.2, 12.6}, {10_000, 0.271, -10.7, 13.9},
	{12_500, 0.301, -3.1, 12.3},
}

@(private="file")
sound_pressure :: proc(p: Contour_Point, phon: f64) -> f64 {
	a := 4.47e-3 * (math.pow(10, 0.025 * phon) - 1.15) + math.pow(0.4 * math.pow(10, (p.threshold + p.transfer) / 10 - 9), p.exponent)
	return 10 / p.exponent * math.log10(a) - p.transfer + 94
}

@(test)
quiet_filters_follow_the_equal_loudness_contours :: proc(t: ^testing.T) {
	testing.expectf(t, abs(sound_pressure(CONTOUR[17], 40) - 40) < 0.1, "1 kHz defines the phon")
	for rate in ([]f64{44_100, 48_000, 192_000}) {
		for below := 1.0; below <= 60; below += 1 {
			filters := quiet_filters(below, rate)
			for p in CONTOUR {
				wanted := below - (sound_pressure(p, 80) - sound_pressure(p, 80 - below))
				got: f64
				for c in filters { got += coeffs_response_db(c, p.freq, rate) }
				testing.expectf(t, abs(got - wanted) < 1, "%v dB at %v Hz, rate %v: %v instead of %v", below, p.freq, rate, got, wanted)
				testing.expect(t, got < below)
			}
		}
	}
	testing.expect_value(t, quiet_filters(0, 48_000), [QUIET_STAGES]Coeffs{})
	testing.expect_value(t, quiet_filters(80, 48_000), quiet_filters(60, 48_000))
}
