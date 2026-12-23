package audio

import "core:math"

import "../dsp"

// Automatic headroom (AHR): lowers the output only as far as needed to keep it from
// clipping, then holds that level so that music is never pumped up and down. Finished
// audio is delayed slightly, which leaves time to turn down smoothly before a peak.

//
// Peaks between samples count too: a converter reconstructs the curve through the samples,
// which can rise above all of them.

@(private) LOOKAHEAD :: 96 // source frames, 2 ms at 48 kHz

@(private="file") PEAK_RATE :: 8  // points checked per source frame
@(private)        REACH     :: 16 // samples used on either side of a point between two
@(private="file") MARGIN    :: 0.001 // interpolation error; exact full scale must not trigger

@(private)
Headroom :: struct {
	past:   [REACH]dsp.Frame, // left `delay` last, before gain
	delay:  [LOOKAHEAD * MAX_FACTOR]dsp.Frame,
	count:  int, // frames of `delay` in use
	between: [PEAK_RATE - 1][2 * REACH]f64, // interpolation filters
	points:  int, // of `between` in use; 0 when the output rate is high enough by itself
	limit: f64, // highest gain that has kept every peak below full scale
	gain:  f64, // in effect at the end of the last block
	rise:  f64, // largest increase per block
}

@(private)
headroom_init :: proc(h: ^Headroom, source_rate: f64, factor: int) {
	RISE_DB :: 3.0 // per second
	h^ = {}
	h.count = LOOKAHEAD * factor
	h.limit, h.gain = 1, 1
	h.rise = math.pow(10, RISE_DB / 20 * BLOCK / source_rate)
	h.points = max(PEAK_RATE / factor - 1, 0)
	for &taps, p in h.between[:h.points] { between_taps(&taps, f64(p + 1) / f64(h.points + 1)) }
}

// The filter that finds the value between two samples, at `offset` of the way to the next.
@(private)
between_taps :: proc(taps: ^[2 * REACH]f64, offset: f64) {
	BETA :: 6.0 // Kaiser window
	sum: f64
	for &tap, i in taps {
		t := f64(i - REACH + 1) - offset
		x := t / REACH
		tap = math.sin(math.PI * t) / (math.PI * t) * dsp.bessel_i0(BETA * math.sqrt(max(1 - x * x, 0)))
		sum += tap
	}
	for &tap in taps { tap /= sum }
}

// Highest level between the samples of past, delay and block, except after the last REACH
// samples; those are still in the delay next time.
@(private="file")
peak_between :: proc(h: ^Headroom, block: []dsp.Frame) -> (peak: f64) {
	if h.points == 0 { return 0 }
	buffer: [REACH + (LOOKAHEAD + BLOCK) * PEAK_RATE / 2]dsp.Frame
	copy(buffer[:], h.past[:])
	copy(buffer[REACH:], h.delay[:h.count])
	copy(buffer[REACH + h.count:], block)
	signal := buffer[:REACH + h.count + len(block)]
	for start in 0 ..= len(signal) - 2 * REACH {
		window := signal[start:][:2 * REACH]
		for &taps in h.between[:h.points] {
			value: dsp.Frame
			for tap, i in taps { value += tap * window[i] }
			peak = max(peak, abs(value[0]), abs(value[1]))
		}
	}
	return peak * (1 - MARGIN)
}

// `release` forgets the peaks so far, because the sound has been adjusted since.
// Without a peak above full scale the samples pass through unaltered, only delayed.
@(private)
headroom_run :: proc(h: ^Headroom, on, release: bool, block: []dsp.Frame) {
	assert(len(block) >= h.count + REACH)
	delay := h.delay[:h.count]
	if release || !on { h.limit = 1 }
	if on {
		peak := peak_between(h, block)
		for f in delay { peak = max(peak, abs(f[0]), abs(f[1])) }
		for f in block { peak = max(peak, abs(f[0]), abs(f[1])) }
		if peak > 1 { h.limit = min(h.limit, (1 - 1e-9) / peak) } // rounding must not end above 1
	}

	copy(h.past[:], block[len(block) - h.count - REACH:])
	tail: [LOOKAHEAD * MAX_FACTOR]dsp.Frame
	copy(tail[:], block[len(block) - h.count:])
	copy(block[h.count:], block[:len(block) - h.count]) // copy handles the overlap
	copy(block, delay)
	copy(delay, tail[:h.count])

	from, to := h.gain, min(h.limit, h.gain * h.rise)
	h.gain = to
	if from == 1 && to == 1 { return }
	// Everything that leaves during the ramp was already safe at the old gain. The ramp
	// ends early because peaks between the delay's last REACH samples are only known now,
	// and each depends on REACH samples before it.
	ramp := h.count - 2 * REACH
	step := (to - from) / f64(ramp)
	for &frame, i in block[:ramp] { frame *= from + step * f64(i + 1) }
	for &frame in block[ramp:] { frame *= to }
}
