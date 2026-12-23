package audio

import "core:math"

import "../dsp"

// Listening controls after EQ, independent of EQ bypass. Zero is transparent.
Monitor :: struct {
	mute, mono, invert, crossfeed: bool,
	headroom:                    bool, // turn down automatically before clipping
	balance_db:                  f64, // positive attenuates left, negative attenuates right
	cutoff_hz, feed_db:          f64, // low-pass corner and opposite/direct ratio in dB at DC
	inspect_hz, inspect_q:       f64, // zero Hz releases the audition
}

@(private)
Monitor_Target :: struct {
	gain:       dsp.Frame, // signed, including master volume
	headroom:   bool,
	mono:       f64,
	pole, feed: f64,
	g, k:       f64, // warped centre and damping of the inspection band
}

@(private)
Monitor_State :: struct {
	gain:           dsp.Frame,
	mono:           f64,
	pole, feed, lp: f64,
	g, k, wet:      f64,
	ic1, ic2:       dsp.Frame,
}

// Compile on the publishing thread at the output rate, including upsampling.
@(private)
monitor_target :: proc(m: Monitor, volume_db, rate: f64) -> (target: Monitor_Target) {
	if !m.mute {
		gain := math.pow(10, volume_db / 20)
		if m.invert { gain = -gain }
		target.gain = gain
		if m.balance_db != 0 {
			target.gain[0 if m.balance_db > 0 else 1] *= math.pow(10, -abs(m.balance_db) / 20)
		}
	}
	target.mono = 1 if m.mono else 0
	target.headroom = m.headroom
	warp :: proc(hz, rate: f64) -> f64 {
		return math.tan(math.PI * clamp(hz, dsp.FREQ_MIN, min(dsp.FREQ_MAX, 0.49 * rate)) / rate)
	}
	if m.crossfeed {
		g := warp(m.cutoff_hz, rate)
		target.pole = g / (1 + g)
		ratio := math.pow(10, min(m.feed_db, 0) / 20)
		target.feed = ratio / (1 + ratio)
	}
	if m.inspect_hz > 0 {
		target.g = warp(m.inspect_hz, rate)
		target.k = 1 / clamp(m.inspect_q, dsp.Q_MIN, dsp.Q_MAX)
	}
	return
}

// One-pole glide that arrives exactly, so that 0 dB leaves samples unaltered.
@(private)
approach :: proc(value: ^f64, goal, alpha: f64) {
	value^ = goal if abs(goal - value^) < 1e-12 else value^ + (goal - value^) * alpha
}

@(private)
monitor_run :: proc(s: ^Monitor_State, target: Monitor_Target, alpha: f64, block: []dsp.Frame) {
	if target.g > 0 || s.wet > 0 { inspect_run(s, target, alpha, block) }
	if target.feed > 0 || s.feed > 0 { crossfeed_run(s, target, alpha, block) }
	if target.mono == 0 && s.mono == 0 && target.gain == s.gain {
		if s.gain == (dsp.Frame{1, 1}) { return }
		for &frame in block { frame *= s.gain }
		return
	}
	for &frame in block {
		approach(&s.mono, target.mono, alpha)
		if s.mono > 0 {
			mid := (frame[0] + frame[1]) * 0.5
			frame = frame * (1 - s.mono) + mid * s.mono
		}
		for &gain, side in s.gain { approach(&gain, target.gain[side], alpha) }
		frame *= s.gain
	}
}

// Feed only the low-passed channel difference. The equal and opposite changes
// preserve the centre at every frequency and leave the high treble stereo.
@(private="file")
crossfeed_run :: proc(s: ^Monitor_State, target: Monitor_Target, alpha: f64, block: []dsp.Frame) {
	if s.feed == 0 { s.pole, s.lp = target.pole, 0 }
	for &frame in block {
		if target.feed > 0 { approach(&s.pole, target.pole, alpha) }
		approach(&s.feed, target.feed, alpha)
		step := (frame[1] - frame[0] - s.lp) * s.pole
		low := s.lp + step
		s.lp = low + step
		frame[0] += low * s.feed
		frame[1] -= low * s.feed
	}
}

// Unity-peak state-variable band-pass. Hold the last tuning while fading out;
// a fresh press starts with empty integrators, not the tail of an old note.
@(private="file")
inspect_run :: proc(s: ^Monitor_State, target: Monitor_Target, alpha: f64, block: []dsp.Frame) {
	if s.wet == 0 {
		s.g, s.k = target.g, target.k
		s.ic1, s.ic2 = 0, 0
	}
	for &frame in block {
		if target.g > 0 {
			approach(&s.g, target.g, alpha)
			old_k := s.k
			approach(&s.k, target.k, alpha)
			// Opening a narrow band must not amplify its stored resonance by the Q ratio.
			if s.k > old_k {
				s.ic1 *= old_k / s.k
				s.ic2 *= old_k / s.k
			}
		}
		approach(&s.wet, 1 if target.g > 0 else 0, alpha)
		v1 := (s.ic1 + (frame - s.ic2) * s.g) / (1 + s.g * (s.g + s.k))
		v2 := s.ic2 + v1 * s.g
		s.ic1, s.ic2 = 2 * v1 - s.ic1, 2 * v2 - s.ic2
		frame = frame * (1 - s.wet) + v1 * (s.k * s.wet)
	}
}
