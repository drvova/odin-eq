package audio

import "core:math"
import "core:sync"

import "../dsp"

Sample_Pair :: [2]f32

@(private) RING_FRAMES :: 1 << 15 // power of two; about 0.7 s at 48 kHz
@(private) TAPS        :: 64
@(private) PHASES      :: 256
@(private) HALF        :: TAPS / 2
@(private) MAX_ADJUST  :: 0.005 // clock correction limit

// Joins two devices that run on independent clocks. The capture thread writes,
// the render thread reads through a windowed-sinc interpolator whose rate is
// nudged to keep the buffer near its target fill, so neither side ever drifts
// into an underrun or overrun.
//
// Exactly one writer thread and one reader thread; no locks, no allocation.
Link :: struct {
	frames:       [RING_FRAMES]Sample_Pair,
	write_pos:    u64, // atomic, written by the writer
	read_pos:     u64, // atomic, written by the reader
	dropped:      u64, // atomic, frames rejected because the reader stalled

	// Reader-only state.
	fraction:     f64,
	fill:         f64, // smoothed
	target:       f64, // frames
	sample_rate:  f64,
	primed:       bool,
	fade:         f64, // ramps in after priming
	kernel:       [PHASES + 1][TAPS]f64,
}

link_init :: proc(l: ^Link, sample_rate, latency_seconds: f64) {
	l^ = {}
	l.sample_rate = sample_rate
	l.target = latency_seconds * sample_rate + HALF
	BETA :: 9.0
	for &row, phase in l.kernel {
		offset := f64(phase) / PHASES
		sum: f64
		values: [TAPS]f64
		for &v, i in values {
			x := f64(i - (HALF - 1)) - offset
			window := dsp.bessel_i0(BETA * math.sqrt(max(0, 1 - (x / HALF) * (x / HALF)))) / dsp.bessel_i0(BETA)
			v = window * (1 if abs(x) < 1e-12 else math.sin(math.PI * x) / (math.PI * x))
			sum += v
		}
		for v, i in values { row[i] = v / sum }
	}
}

link_write :: proc(l: ^Link, input: []Sample_Pair) {
	w := sync.atomic_load_explicit(&l.write_pos, .Relaxed)
	r := sync.atomic_load_explicit(&l.read_pos, .Acquire)
	// The reader still needs HALF frames of history behind its position.
	space := RING_FRAMES - TAPS - int(w - r)
	count := clamp(space, 0, len(input))
	for frame, i in input[:count] { l.frames[(w + u64(i)) % RING_FRAMES] = frame }
	sync.atomic_store_explicit(&l.write_pos, w + u64(count), .Release)
	if count < len(input) { sync.atomic_add(&l.dropped, u64(len(input) - count)) }
}

// Fills `out`, with silence whenever the source has nothing to say. Windows stops
// delivering loopback data while no application is playing, so running dry is a
// normal state: the link re-primes itself when data returns.
link_read :: proc(l: ^Link, out: [][2]f64) {
	w := sync.atomic_load_explicit(&l.write_pos, .Acquire)
	r := l.read_pos

	if !l.primed {
		if f64(w - r) < l.target + HALF {
			for &frame in out { frame = 0 }
			return
		}
		r = w - u64(l.target)
		l.fraction = 0
		l.fill = l.target
		l.primed = true
		l.fade = 0
	}

	// A stalled reader leaves a backlog, which would otherwise persist as latency.
	if f64(w - r) > l.target * 4 {
		r = w - u64(l.target)
		l.fill = l.target
		l.fade = 0
	}

	seconds := f64(len(out)) / l.sample_rate
	l.fill += (f64(w - r) - l.fill) * (1 - math.exp(-seconds / 1.0))
	// Proportional control with a five second time constant: slow enough to be
	// inaudible, and a 100 ppm clock mismatch settles within 24 frames of target.
	rate := 1 + clamp((l.fill - l.target) / (l.sample_rate * 5), -MAX_ADJUST, MAX_ADJUST)
	fade_step := 1 / (0.005 * l.sample_rate)

	for &frame, i in out {
		if w - r <= HALF {
			for &rest in out[i:] { rest = 0 }
			l.primed = false
			break
		}
		l.fade = min(1, l.fade + fade_step)
		frame = link_interpolate(l, r) * l.fade
		l.fraction += rate
		whole := math.floor(l.fraction)
		l.fraction -= whole
		r += u64(whole)
	}
	sync.atomic_store_explicit(&l.read_pos, r, .Release)
}

@(private)
link_interpolate :: proc(l: ^Link, pos: u64) -> [2]f64 {
	scaled := l.fraction * PHASES
	phase  := min(int(scaled), PHASES - 1)
	blend  := scaled - f64(phase)
	a, b := &l.kernel[phase], &l.kernel[phase + 1]
	sum: [2]f64
	first := pos + RING_FRAMES - (HALF - 1) // biased so it cannot wrap below zero
	for i in 0 ..< TAPS {
		weight := a[i] + (b[i] - a[i]) * blend
		s := l.frames[(first + u64(i)) % RING_FRAMES]
		sum += {f64(s[0]) * weight, f64(s[1]) * weight}
	}
	return sum
}
