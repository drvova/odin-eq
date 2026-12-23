package dsp

import "core:math"

// Precise Auto-EQ: the correction as a minimum-phase convolution filter instead of
// a handful of bands. It follows the measurement closely and adds no pre-ringing.

// The difference between target and measurement, smoothed to about 1/10 octave and
// limited to ±limit_db. A missing target means flat. Fails when nothing needs
// correcting. Frequencies the files don't cover are left alone.
precise_correction :: proc(measurement, target: Curve, limit_db: f64, allocator := context.allocator) -> (correction: Curve, ok: bool) {
	if len(measurement) < 2 || !(limit_db > 0) { return }
	raw: [IMPULSE_POINTS]f64
	freq: [IMPULSE_POINTS]f64
	for i in 0 ..< IMPULSE_POINTS {
		freq[i] = FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / (IMPULSE_POINTS - 1))
		measured := fit_sample(measurement, freq[i]) or_continue
		wanted: f64
		if target != nil { wanted = fit_sample(target, freq[i]) or_continue }
		raw[i] = wanted - measured
	}
	REACH :: 2 // points on each side; there are 51 per octave
	limit := min(limit_db, GAIN_MAX)
	correction = make(Curve, IMPULSE_POINTS, allocator)
	largest: f64
	for &p, i in correction {
		lo, hi := max(i - REACH, 0), min(i + REACH, IMPULSE_POINTS - 1)
		sum: f64
		for v in raw[lo:hi + 1] { sum += v }
		p = {freq[i], clamp(sum / f64(hi - lo + 1), -limit, limit)}
		largest = max(largest, abs(p.db))
	}
	if largest < 0.25 {
		delete(correction, allocator)
		return nil, false
	}
	return correction, true
}

// `corrections` holds left and right; nil leaves that channel unaltered.
precise_impulse :: proc(corrections: [2]Curve, sample_rate: f64) -> (m: Impulse) {
	m.sample_rate = sample_rate
	for curve, side in corrections { m.samples[side] = minimum_phase(curve, nil, side, 0, sample_rate) }
	impulse_analyze(&m)
	return
}

// The precise filter in `impulse` together with the bands, shaping and preamp of
// `s`, designed anew for `sample_rate`. Mid and side bands don't fit a two-channel
// filter, nor dynamic bands one that stays the same, so both are left out. `gain_db` comes on top of the preamp.
precise_render :: proc(s: ^State, impulse: ^Impulse, sample_rate, gain_db: f64) -> (samples: [2][]f64) {
	program, preamp_db := program_make(s, sample_rate, impulse)
	for side in 0 ..< 2 { samples[side] = minimum_phase(impulse.curves[side], &program, side, preamp_db + gain_db, sample_rate) }
	return
}

// Builds the filter through the real cepstrum: folding the cepstrum of the log
// magnitude onto positive time gives the one phase with the least delay.
@(private="file")
minimum_phase :: proc(curve: Curve, program: ^Program, side: int, gain_db, sample_rate: f64) -> []f64 {
	taps := 32_768 // about 0.7 s at every rate, enough detail for the lowest bass
	for rate := 48_000.0; rate < sample_rate; rate *= 2 { taps *= 2 }
	size := taps * 4 // keeps the cepstrum from wrapping around
	f := fft_make(size)
	defer fft_destroy(&f)
	re, im := make([]f64, size), make([]f64, size)
	defer { delete(re); delete(im) }

	for k in 0 ..= size / 2 {
		freq := f64(k) * sample_rate / f64(size)
		db := gain_db
		if curve != nil { db += curve_at(curve, freq) }
		if program != nil { db += program_response_db(program, side, freq, sample_rate, .None) }
		re[k] = db * math.LN10 / 20
		if k > 0 { re[size - k] = re[k] }
	}
	fft_run(&f, im, re) // inverse
	scale := 1 / f64(size)
	for i in 0 ..< size {
		weight := 1.0 if i == 0 || i == size / 2 else (2.0 if i < size / 2 else 0.0)
		re[i] *= weight * scale
		im[i] = 0
	}
	fft_run(&f, re, im)
	for i in 0 ..< size {
		magnitude, phase := math.exp(re[i]), im[i]
		re[i], im[i] = magnitude * math.cos(phase), magnitude * math.sin(phase)
	}
	fft_run(&f, im, re) // inverse

	out := make([]f64, taps)
	for &v, i in out {
		// Fade the second half so that cutting the tail leaves no ripple.
		t := max(f64(2 * i - taps) / f64(taps), 0)
		v = re[i] * scale * 0.5 * (1 + math.cos(math.PI * t))
	}
	return out
}
