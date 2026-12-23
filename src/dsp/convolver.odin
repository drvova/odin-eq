package dsp

import "core:math"

// Uniformly partitioned FFT convolution in 64-bit precision.
//
// Produces `factor` output frames per input frame, each from its own polyphase
// branch of the kernel, so the same code serves impulse responses (factor 1) and
// upsampling. Both channels travel through one complex transform as left + i*right.
Convolver :: struct {
	fft:        FFT,
	block:      int, // input frames per transform; also the added delay
	parts:      int,
	factor:     int,

	// Spectra indexed [branch][part][bin]: half the sum and half the difference of
	// the left and right kernels. The difference is empty when both are equal.
	sum, diff:  [2][]f64, // [re, im]
	history:    [2][]f64, // [part][bin], a ring of input spectra
	newest:     int,

	input:      [2][]f64, // previous block followed by the current one
	work:       [2][]f64,
	ready:      []Frame, // block * factor
	pos:        int,
}

// `kernels` hold interleaved polyphase taps at the output rate. Pass the same slice
// twice when both channels share a kernel.
convolver_init :: proc(c: ^Convolver, kernels: [2][]f64, factor, block: int) {
	length := len(kernels[0])
	assert(length > 0 && length == len(kernels[1]))
	taps := (length + factor - 1) / factor
	size := 2 * block
	c^ = {
		block  = block,
		factor = factor,
		parts  = (taps + block - 1) / block,
		fft    = fft_make(size),
		ready  = make([]Frame, block * factor),
	}
	stereo := raw_data(kernels[0]) != raw_data(kernels[1])
	for i in 0 ..< 2 {
		c.sum[i] = make([]f64, factor * c.parts * size)
		if stereo { c.diff[i] = make([]f64, factor * c.parts * size) }
		c.history[i] = make([]f64, c.parts * size)
		c.input[i] = make([]f64, size)
		c.work[i] = make([]f64, size)
	}

	scale := 1 / f64(size) // the inverse transform is unscaled
	for branch in 0 ..< factor {
		for part in 0 ..< c.parts {
			at := (branch * c.parts + part) * size
			for i in 0 ..< block {
				tap := (part * block + i) * factor + branch
				if tap >= length { break }
				l, r := kernels[0][tap], kernels[1][tap]
				c.sum[0][at + i] = (l + r) * 0.5 * scale
				if stereo { c.diff[0][at + i] = (l - r) * 0.5 * scale }
			}
			fft_run(&c.fft, c.sum[0][at:][:size], c.sum[1][at:][:size])
			if stereo { fft_run(&c.fft, c.diff[0][at:][:size], c.diff[1][at:][:size]) }
		}
	}
}

convolver_destroy :: proc(c: ^Convolver) {
	fft_destroy(&c.fft)
	for i in 0 ..< 2 {
		delete(c.sum[i])
		delete(c.diff[i])
		delete(c.history[i])
		delete(c.input[i])
		delete(c.work[i])
	}
	delete(c.ready)
	c^ = {}
}

// `out` receives len(input) * factor frames, `block` input frames late. `input` and
// `out` may be the same slice when the factor is 1.
convolver_run :: proc(c: ^Convolver, input, out: []Frame) {
	assert(len(out) == len(input) * c.factor)
	for frame, i in input {
		c.input[0][c.block + c.pos] = frame[0]
		c.input[1][c.block + c.pos] = frame[1]
		copy(out[i * c.factor:][:c.factor], c.ready[c.pos * c.factor:][:c.factor])
		c.pos += 1
		if c.pos == c.block {
			convolver_transform(c)
			c.pos = 0
		}
	}
}

@(private="file")
convolver_transform :: proc(c: ^Convolver) {
	size := 2 * c.block
	c.newest = (c.newest + 1) % c.parts
	for i in 0 ..< 2 {
		copy(c.history[i][c.newest * size:][:size], c.input[i])
		copy(c.input[i][:c.block], c.input[i][c.block:])
	}
	fft_run(&c.fft, c.history[0][c.newest * size:][:size], c.history[1][c.newest * size:][:size])

	for branch in 0 ..< c.factor {
		re, im := c.work[0], c.work[1]
		for i in 0 ..< size { re[i] = 0; im[i] = 0 }
		for part in 0 ..< c.parts {
			from := ((c.newest - part + c.parts) % c.parts) * size
			at := (branch * c.parts + part) * size
			xr, xi := c.history[0][from:][:size], c.history[1][from:][:size]
			accumulate(re, im, xr, xi, c.sum[0][at:][:size], c.sum[1][at:][:size])
			if c.diff[0] != nil {
				accumulate_mirrored(re, im, xr, xi, c.diff[0][at:][:size], c.diff[1][at:][:size])
			}
		}
		fft_run(&c.fft, im, re) // swapped arrays: inverse
		for i in 0 ..< c.block { c.ready[i * c.factor + branch] = {re[c.block + i], im[c.block + i]} }
	}
}

@(private="file")
accumulate :: proc(re, im, xr, xi, hr, hi: []f64) #no_bounds_check {
	for i in 0 ..< len(re) {
		re[i] += xr[i] * hr[i] - xi[i] * hi[i]
		im[i] += xr[i] * hi[i] + xi[i] * hr[i]
	}
}

// Uses conj(X[-k]), which isolates left minus i*right from the packed spectrum.
@(private="file")
accumulate_mirrored :: proc(re, im, xr, xi, hr, hi: []f64) #no_bounds_check {
	mask := len(re) - 1
	for i in 0 ..< len(re) {
		j := (len(re) - i) & mask
		re[i] += xr[j] * hr[i] + xi[j] * hi[i]
		im[i] += xr[j] * hi[i] - xi[j] * hr[i]
	}
}

// ---- Upsampling ----

UPSAMPLE_STOPBAND_DB :: 140.0

// Width of the filter's transition band in Hz, all of it below Nyquist.
upsample_transition :: proc(taps_per_branch: int, sample_rate: f64) -> f64 {
	return (UPSAMPLE_STOPBAND_DB - 8) / (2.285 * math.TAU) / f64(taps_per_branch) * sample_rate
}

// Linear-phase Kaiser-windowed sinc with taps_per_branch * factor taps. Its delay is
// taps_per_branch / 2 input frames. Attenuation is complete at the source Nyquist.
upsample_kernel :: proc(taps_per_branch, factor: int, allocator := context.allocator) -> []f64 {
	length := taps_per_branch * factor
	h := make([]f64, length, allocator)
	beta := 0.1102 * (UPSAMPLE_STOPBAND_DB - 8.7)
	cutoff := 1 - upsample_transition(taps_per_branch, 1) // relative to Nyquist
	center := length / 2
	norm := cutoff / bessel_i0(beta)
	for i in 0 ..< center {
		x := f64(i) / f64(center)
		t := math.PI * cutoff * f64(i) / f64(factor)
		v := norm * bessel_i0(beta * math.sqrt(1 - x * x)) * (1 if i == 0 else math.sin(t) / t)
		h[center + i] = v
		h[center - i] = v
	}
	return h
}

bessel_i0 :: proc(x: f64) -> f64 {
	sum, term, k := 1.0, 1.0, 1.0
	for term > sum * 1e-17 {
		term *= (x / (2 * k)) * (x / (2 * k))
		sum += term
		k += 1
	}
	return sum
}
