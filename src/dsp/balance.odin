package dsp

// How much each peak has to move for left and right to differ by exactly `wanted` dB at `freqs`,
// where the peaks also reach into each other's range. Positive makes the right side louder.
// Meant for peaks about an octave apart, which overlap little enough for the steps to settle.
balance_fit :: proc(freqs, wanted, gains: []f64, sample_rate: f64) {
	STEPS :: 40
	copy(gains, wanted)
	for _ in 0 ..< STEPS {
		peaks: [32]Coeffs
		assert(len(freqs) <= len(peaks))
		for freq, i in freqs { peaks[i] = coeffs_make(balance_band(freq, gains[i]), sample_rate) }
		misses: [32]f64
		for freq, i in freqs {
			misses[i] = wanted[i]
			// A cut on the left makes the right side louder, and the other way round.
			for c, k in peaks[:len(freqs)] { misses[i] += coeffs_response_db(c, freq, sample_rate) * (1 if gains[k] > 0 else -1) }
		}
		for &gain, i in gains { gain += misses[i] }
	}
}

// Only ever turns the louder side down, so that it cannot clip.
balance_band :: proc(freq, gain: f64) -> Band {
	return {type = .Peak, enabled = true, channel = .Left if gain > 0 else .Right, freq = freq, gain = -abs(gain), q = 1.41}
}
