package dsp

import "core:testing"

@(test)
balance_is_met_at_every_frequency :: proc(t: ^testing.T) {
	freqs := [8]f64{63, 125, 250, 500, 1000, 2000, 4000, 8000}
	for wanted in ([][8]f64{
		{},
		{0, 0, 0, 0, 0, 3, 0, 0},
		{3, 3, 3, 3, 3, 3, 3, 3},
		{-12, -12, -12, -12, -12, -12, -12, -12},
		{2, -1, 0.5, 0, -3, 4, -6, 5},
		{12, -12, 12, -12, 12, -12, 12, -12},
	}) {
		for rate in ([]f64{44_100, 48_000, 192_000}) {
			wanted := wanted
			gains: [8]f64
			balance_fit(freqs[:], wanted[:], gains[:], rate)
			s := new(State); defer free(s)
			for freq, i in freqs { band_add(s, balance_band(freq, gains[i])) }
			p := new(Program); defer free(p)
			p^, _ = program_make(s, rate)
			for freq, i in freqs {
				left, right := program_response_db(p, 0, freq, rate), program_response_db(p, 1, freq, rate)
				testing.expectf(t, abs(right - left - wanted[i]) < 0.05, "%v at %v Hz, %v: %v", wanted, freq, rate, right - left)
				testing.expect(t, left < 0.01 && right < 0.01, "it may only turn down")
				testing.expect(t, abs(gains[i]) <= GAIN_MAX)
			}
		}
	}
}
