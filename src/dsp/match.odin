package dsp

import "core:math"

// Digital filters of the same frequency, gain and Q differ slightly between sample
// rates, mostly in the treble. Bands therefore mean what they do at this rate, the one
// most EQ tools and preset generators use, and are matched to it at every other rate.
REFERENCE_RATE :: 48_000.0

// The magnitude of a filter as (n2 s² + n1 s + n0) / (s² + k s + 1) with s = j tan(w/2) / g.
@(private="file")
Shape :: struct { g, k, n2, n1, n0: f64 }

@(private="file") MATCH_POINTS :: 26

// The filter for `sample_rate` whose response comes closest to `c` at REFERENCE_RATE.
@(private)
coeffs_match :: proc(c: Coeffs, freq, sample_rate: f64) -> Coeffs {
	reference := Shape{c.g, c.k, c.m0, c.m0 * c.k + c.m1, c.m0 + c.m2}
	x, wanted: [MATCH_POINTS]f64 // tan(w/2) at the new rate, and the level in dB
	for i in 0 ..< MATCH_POINTS {
		f := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, (f64(i) + 0.5) / (MATCH_POINTS - 2))
		if i == MATCH_POINTS - 2 { f = freq }
		if i == MATCH_POINTS - 1 { f = FREQ_MAX }
		x[i] = math.tan(math.PI * f / sample_rate)
		wanted[i] = shape_db(reference, math.tan(math.PI * f / REFERENCE_RATE))
	}
	s := shape_refine(shape_guess(reference, &x, &wanted, REFERENCE_RATE / sample_rate), &x, &wanted)
	return {s.g, s.k, s.n2, s.n1 - s.n2 * s.k, s.n0 - s.n2}
}

@(private="file")
shape_db :: proc(s: Shape, x: f64) -> f64 {
	y := (x / s.g) * (x / s.g)
	u, v := s.n0 - s.n2 * y, 1 - y
	return 10 * math.log10((u * u + s.n1 * s.n1 * y) / (v * v + s.k * s.k * y))
}

// Keeps the poles where they are in Hz, then solves for the zeros by least squares.
@(private="file")
shape_guess :: proc(c: Shape, x, wanted: ^[MATCH_POINTS]f64, ratio: f64) -> (s: Shape) {
	sum, product: f64 // of the two poles, sign removed
	if c.k < 2 {
		// tanh(ratio atanh(p)) for a complex pole, by way of its logarithm.
		re, im := -c.g * c.k / 2, c.g * math.sqrt(1 - c.k * c.k / 4)
		size := math.pow(((1 + re) * (1 + re) + im * im) / ((1 - re) * (1 - re) + im * im), ratio / 2)
		angle := ratio * (math.atan2(im, 1 + re) + math.atan2(im, 1 - re))
		below := size * size + 2 * size * math.cos(angle) + 1
		sum = 2 * (1 - size * size) / below
		product = (size * size - 2 * size * math.cos(angle) + 1) / below
	} else {
		spread := math.sqrt(c.k * c.k / 4 - 1)
		far := min(c.g * (c.k / 2 + spread), 0.9999)
		near := min(c.g / (c.k / 2 + spread), 0.9999)
		a, b := math.tanh(ratio * math.atanh(far)), math.tanh(ratio * math.atanh(near))
		sum, product = a + b, a * b
	}
	s.g = math.sqrt(product)
	s.k = sum / s.g
	s.n0 = c.n0

	// |N|² = n0² + middle y + n2² y², linear in the unknowns `middle` and `top`.
	m11, m12, m22, v1, v2: f64
	for level, i in wanted {
		y := (x[i] / s.g) * (x[i] / s.g)
		full := math.pow(10, level / 10) * ((1 - y) * (1 - y) + s.k * s.k * y)
		a, b, rest := y / full, y * y / full, 1 - s.n0 * s.n0 / full
		m11 += a * a; m12 += a * b; m22 += b * b
		v1 += a * rest; v2 += b * rest
	}
	determinant := m11 * m22 - m12 * m12
	middle, top := v1 / m11, 0.0
	if determinant > 0 && v2 * m11 > v1 * m12 {
		middle = (v1 * m22 - v2 * m12) / determinant
		top = (v2 * m11 - v1 * m12) / determinant
	}
	s.n2 = math.sqrt(top)
	s.n1 = math.sqrt(max(middle + 2 * s.n0 * s.n2, 0))
	return
}

// Reduces the error in dB (Levenberg-Marquardt). Working on logarithms keeps every value
// positive, and with it the filter stable. The level at 0 Hz stays exact.
@(private="file")
shape_refine :: proc(start: Shape, x, wanted: ^[MATCH_POINTS]f64) -> Shape {
	STEPS :: 40 // a wide low-pass in the treble needs most of them, others stop early
	Normal :: struct { m: [4][4]f64, v: [4]f64, error: f64 }
	evaluate :: proc(p: [4]f64, n0: f64, x, wanted: ^[MATCH_POINTS]f64) -> (s: Shape, n: Normal) {
		s = {math.exp(p[0]), math.exp(p[1]), math.exp(p[2]), math.exp(p[3]), n0}
		for level, i in wanted {
			y := (x[i] / s.g) * (x[i] / s.g)
			u, w := s.n0 - s.n2 * y, 1 - y
			above, below := u * u + s.n1 * s.n1 * y, w * w + s.k * s.k * y
			DB :: 10 / math.LN10
			error := DB * math.ln(above / below) - level
			slope := (s.n1 * s.n1 - 2 * s.n2 * u) / above - (s.k * s.k - 2 * w) / below
			row := [4]f64{-2 * y * slope, -2 * s.k * s.k * y / below, -2 * u * s.n2 * y / above, 2 * s.n1 * s.n1 * y / above} * DB
			n.error += error * error
			for a, r in row {
				n.v[r] -= a * error
				for b, c in row { n.m[r][c] += a * b }
			}
		}
		return
	}

	p := [4]f64{start.g, start.k, start.n2, start.n1}
	// The zeros can be 0, where the steps below would leave them. A low band tunes to about 1e-5.
	for &v, i in p { v = math.ln(max(v, 1e-8 if i < 2 else 1e-3)) }
	best, normal := evaluate(p, start.n0, x, wanted)
	damping := 1e-3
	for _ in 0 ..< STEPS {
		if normal.error < 1e-8 { break }
		// Gaussian elimination; damping keeps the matrix positive definite.
		m, step := normal.m, normal.v
		for i in 0 ..< 4 { m[i][i] += damping * m[i][i] + 1e-9 }
		for i in 0 ..< 4 {
			for r in i + 1 ..< 4 {
				f := m[r][i] / m[i][i]
				for c in i ..< 4 { m[r][c] -= f * m[i][c] }
				step[r] -= f * step[i]
			}
		}
		for i := 3; i >= 0; i -= 1 {
			for c in i + 1 ..< 4 { step[i] -= m[i][c] * step[c] }
			step[i] /= m[i][i]
		}
		moved := p
		for &v, i in moved { v += clamp(step[i], -1, 1) }
		candidate, next := evaluate(moved, start.n0, x, wanted)
		if next.error < normal.error {
			settled := normal.error - next.error < 1e-6 * normal.error
			p, best, normal = moved, candidate, next
			damping = max(damping * 0.2, 1e-7)
			if settled { break }
		} else {
			damping *= 8
		}
	}
	return best
}
