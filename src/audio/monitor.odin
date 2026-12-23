package audio

import "core:math"

import "../dsp"

// Which part of the sound to hear. Sides is what differs between the channels.
Listen :: enum { Stereo, Mono, Sides, Left, Right }

// Listening controls after EQ, independent of EQ bypass. Zero is transparent.
Monitor :: struct {
	mute, dim, invert, crossfeed: bool,
	listen:                      Listen,
	dim_db:                      f64, // added to the volume while `dim` is on
	headroom:                    bool, // turn down automatically before clipping
	balance_db:                  f64, // positive attenuates left, negative attenuates right
	cutoff_hz, feed_db:          f64, // low-pass corner and opposite/direct ratio in dB at DC
	delay_ms:                    [2]f64, // of left and right, up to MAX_DELAY_MS
	inspect_hz, inspect_q:       f64, // zero Hz releases the audition
	fuller:                      bool, // make up for what ears lose below `normal_db`
	normal_db:                   f64, // the volume at which music sounds right
	night:                       bool, // see night.odin
	night_lufs:                  f64,
}

@(private)
Monitor_Target :: struct {
	mix:        [2]dsp.Frame, // how much of left and right each side gets, including master volume
	headroom:   bool,
	night:      bool,
	night_lufs: f64,
	delay:      [2]int, // frames
	pole, feed: f64,
	g, k:       f64, // warped centre and damping of the inspection band
	quiet:      [dsp.QUIET_STAGES]dsp.Coeffs,
	glide:      f64, // of `quiet`, see dsp.stage_glide
}

@(private)
Monitor_State :: struct {
	mix:            [2]dsp.Frame,
	pole, feed, lp: f64,
	g, k, wet:      f64,
	ic1, ic2:       dsp.Frame,
	quiet:          [2][dsp.QUIET_STAGES]dsp.Stage,
}

// Compile on the publishing thread at the output rate, including upsampling.
@(private)
monitor_target :: proc(m: Monitor, volume_db, rate: f64) -> (target: Monitor_Target) {
	volume := volume_db + (m.dim_db if m.dim else 0)
	target.glide = dsp.stage_glide(rate)
	if m.fuller { target.quiet = dsp.quiet_filters(m.normal_db - volume, rate) }
	if !m.mute {
		switch m.listen {
		case .Stereo: target.mix = {{1, 0}, {0, 1}}
		case .Mono:   target.mix = {{0.5, 0.5}, {0.5, 0.5}}
		case .Sides:  target.mix = {{0.5, -0.5}, {-0.5, 0.5}}
		case .Left:   target.mix = {{1, 0}, {0, 0}}
		case .Right:  target.mix = {{0, 0}, {0, 1}}
		}
		gain := math.pow(10, volume / 20)
		if m.invert { gain = -gain }
		for &side in target.mix { side *= gain }
		if m.balance_db != 0 {
			target.mix[0 if m.balance_db > 0 else 1] *= math.pow(10, -abs(m.balance_db) / 20)
		}
	}
	target.headroom = m.headroom
	target.night, target.night_lufs = m.night, m.night_lufs
	target.delay = delay_frames(m.delay_ms, rate)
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
	quiet_run(s, target, block)
	steady := target.mix == s.mix
	if steady && s.mix == ([2]dsp.Frame{{1, 0}, {0, 1}}) { return }
	for &frame in block {
		if !steady {
			for &side, i in s.mix { for &gain, from in side { approach(&gain, target.mix[i][from], alpha) } }
		}
		left, right := frame * s.mix[0], frame * s.mix[1]
		frame = {left[0] + left[1], right[0] + right[1]}
	}
}

@(private="file")
quiet_run :: proc(s: ^Monitor_State, target: Monitor_Target, block: []dsp.Frame) {
	for &stages, side in s.quiet {
		for &stage, i in stages {
			dsp.stage_aim(&stage, target.quiet[i])
			for start := 0; start < len(block) && stage.running; start += dsp.SMOOTH_BLOCK {
				dsp.stage_run(&stage, block[start:min(start + dsp.SMOOTH_BLOCK, len(block))], side, target.glide)
			}
		}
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
