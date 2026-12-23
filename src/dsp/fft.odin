package dsp

import "core:math"
import "core:math/bits"

// In-place complex FFT of a power-of-two size, on separate real and imaginary
// arrays. Swapping the two arrays on both input and output yields the inverse
// (unscaled), so one routine serves both directions.
FFT :: struct {
	size:    int,
	cosines: []f64, // twiddles of every stage back to back: 1 + 2 + 4 + ...
	sines:   []f64,
}

fft_make :: proc(size: int, allocator := context.allocator) -> (f: FFT) {
	assert(size >= 2 && size & (size - 1) == 0)
	f.size = size
	f.cosines = make([]f64, size - 1, allocator)
	f.sines = make([]f64, size - 1, allocator)
	for half := 1; half < size; half *= 2 {
		for i in 0 ..< half {
			angle := -math.PI * f64(i) / f64(half)
			f.cosines[half - 1 + i] = math.cos(angle)
			f.sines[half - 1 + i] = math.sin(angle)
		}
	}
	return
}

fft_destroy :: proc(f: ^FFT) {
	delete(f.cosines)
	delete(f.sines)
	f^ = {}
}

fft_run :: proc(f: ^FFT, re, im: []f64) {
	n := f.size
	assert(len(re) == n && len(im) == n)
	#no_bounds_check {
		shift := uint(64 - bits.trailing_zeros(uint(n)))
		for i in 0 ..< n {
			j := int(bits.reverse_bits(u64(i)) >> shift)
			if i < j {
				re[i], re[j] = re[j], re[i]
				im[i], im[j] = im[j], im[i]
			}
		}
		for half := 1; half < n; half *= 2 {
			c, s := f.cosines[half - 1:][:half], f.sines[half - 1:][:half]
			for start := 0; start < n; start += 2 * half {
				ar, ai := re[start:][:half], im[start:][:half]
				br, bi := re[start + half:][:half], im[start + half:][:half]
				for i in 0 ..< half {
					tr := br[i] * c[i] - bi[i] * s[i]
					ti := br[i] * s[i] + bi[i] * c[i]
					br[i], bi[i] = ar[i] - tr, ai[i] - ti
					ar[i], ai[i] = ar[i] + tr, ai[i] + ti
				}
			}
		}
	}
}
