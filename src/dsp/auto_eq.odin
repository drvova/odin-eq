package dsp

import "core:math"
import "core:slice"

@(private="file")
FIT_RATE :: 48_000.0

@(private="file")
Fit_Grid :: [241]f64 // approximately 24 samples per octave

// Append a correction for the imported curves alone. A missing target means
// flat. The limit applies to the combined response of the new filters only.
auto_eq :: proc(s: ^State, measurement, target: Curve, channel: Channel, limit_db: f64, max_bands: int) -> int {
	budget := min(max_bands, MAX_BANDS - s.count)
	if budget <= 0 || len(measurement) < 2 || !(limit_db > 0) { return 0 }
	limit := min(limit_db, GAIN_MAX)
	freq, raw, residual: Fit_Grid
	supported: [len(Fit_Grid)]bool
	for &f, i in freq {
		f = FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / (len(freq) - 1))
		measured := fit_sample(measurement, f) or_continue
		wanted: f64
		if target != nil { wanted = fit_sample(target, f) or_continue }
		raw[i] = clamp(wanted - measured, -limit, limit)
		supported[i] = true
	}

	// A five-bin median rejects isolated spikes. Unsupported regions stay at
	// zero correction in the objective, so spill into a hole has a cost.
	for ok, i in supported {
		if !ok { continue }
		window: [5]f64
		for &v, j in window { v = raw[clamp(i + j - 2, 0, len(raw) - 1)] }
		slice.sort(window[:])
		residual[i] = window[2]
	}

	start := s.count
	// Running sums of the min/max envelope of previously-added bands.
	lo_sofar, hi_sofar: Fit_Grid
	for _ in 0 ..< budget {
		centre := fit_centre(&residual, &supported)
		if centre < 0 { break }
		band := fit_peak(&freq, &residual, centre, limit) or_break
		band.channel = channel

		// Scale the new band only so the cascade stays within ±limit at every
		// grid point. Earlier bands are not touched, so any prefix of the added
		// bands is stable regardless of how many more are added later.
		c := coeffs_make(band, FIT_RATE)
		b_lo, b_hi: Fit_Grid
		prev := coeffs_response_db(c, freq[0], FIT_RATE)
		for f, i in freq {
			db := coeffs_response_db(c, f, FIT_RATE)
			b_lo[i] = min(prev, db)
			b_hi[i] = max(prev, db)
			prev = db
		}
		scale: f64 = 1
		for i in 0 ..< len(freq) {
			if hi_sofar[i] + b_hi[i] > limit && b_hi[i] > 1e-6 {
				scale = min(scale, (limit - hi_sofar[i]) / b_hi[i])
			}
			if lo_sofar[i] + b_lo[i] < -limit && b_lo[i] < -1e-6 {
				scale = min(scale, (-limit - lo_sofar[i]) / b_lo[i])
			}
		}
		scale = max(scale, 0)
		band.gain *= scale
		if abs(band.gain) < 0.25 { break }
		if scale != 1 { c = coeffs_make(band, FIT_RATE) }

		band = band_clamped(band)
		band_mark_fitted(&band)
		band_add(s, band)
		prev = coeffs_response_db(c, freq[0], FIT_RATE)
		for f, i in freq {
			db := coeffs_response_db(c, f, FIT_RATE)
			residual[i] -= db
			lo_sofar[i] += min(prev, db)
			hi_sofar[i] += max(prev, db)
			prev = db
		}
	}
	return s.count - start
}

// Unlike the graph, don't extend the end values or bridge gaps over two octaves.
@(private)
fit_sample :: proc(curve: Curve, freq: f64) -> (f64, bool) {
	i, found := slice.binary_search_by(curve, freq, proc(p: Point, f: f64) -> slice.Ordering {
		return slice.cmp(p.freq, f)
	})
	if found { return curve[i].db, true }
	if i == 0 || i == len(curve) || curve[i].freq > 4 * curve[i - 1].freq { return 0, false }
	return curve_at(curve[i - 1:i + 1], freq), true
}

// A constant correction over a window would save sum² / width in squared
// error. Use this cheap proxy to locate a broad or local feature before
// evaluating actual filters, without a full grid search for each new band.
@(private="file")
fit_centre :: proc(residual: ^Fit_Grid, supported: ^[len(Fit_Grid)]bool) -> int {
	best := -1
	score := 0.25
	for width in ([]int{5, 9, 17, 33, 65, 129, 241}) {
		sum: f64
		for r, i in residual {
			sum += r
			if i >= width { sum -= residual[i - width] }
			if i + 1 < width { continue }
			mid := i - width / 2
			if !supported[mid] || residual[mid] * sum <= 0 { continue }
			saving := sum * sum / f64(width)
			if saving > score { best, score = mid, saving }
		}
	}
	return best
}

@(private="file")
fit_peak :: proc(freq, residual: ^Fit_Grid, centre: int, limit: f64) -> (best: Band, ok: bool) {
	best_saving := 0.25
	w := math.TAU * freq[centre] / FIT_RATE
	for q in ([]f64{0.2, 0.35, 0.55, 0.8, 1.2, 1.8, 2.7, 4}) {
		// Compensate for bandwidth compression near Nyquist.
		b := Band{type = .Peak, enabled = true, freq = freq[centre], q = max(Q_MIN, q * math.sin(w) / w), gain = 1}
		c := coeffs_make(b, FIT_RATE)
		dot, energy: f64
		for r, i in residual {
			h := coeffs_response_db(c, freq[i], FIT_RATE)
			dot += r * h
			energy += h * h
		}
		// The unit-gain projection estimates gain; score the true nonlinear
		// response so a band is accepted only when it reduces error.
		b.gain = clamp(dot / energy, -limit, limit)
		if abs(b.gain) < 0.25 { continue }
		c = coeffs_make(b, FIT_RATE)
		saving: f64
		for r, i in residual {
			h := coeffs_response_db(c, freq[i], FIT_RATE)
			saving += h * (2 * r - h)
		}
		if saving > best_saving { best, best_saving, ok = b, saving, true }
	}
	return
}

