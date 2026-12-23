package dsp

import "core:math"

Frame :: [2]f64

@(private) SMOOTH_BLOCK   :: 16    // frames between coefficient updates
@(private) SMOOTH_SECONDS :: 0.010 // one-pole time constant
@(private) SETTLED        :: 1e-7

@(private)
Stage :: struct {
	current, target: Coeffs,
	a1, a2, a3:      f64,
	ic1, ic2:        f64, // integrator memory
	running:         bool,
}

// Real-time filter chain. `processor_set` and `processor_run` must be called from
// the same thread; neither allocates nor blocks.
Processor :: struct {
	stages:    [4][STAGE_COUNT]Stage,
	running:   [4][STAGE_COUNT]int, // ordered slot indices, including release tails
	count:     [4]int,
	gain:      f64,
	gain_goal: f64,
	wet:       f64, // 1 = equalized, 0 = bypassed
	wet_goal:  f64,
	alpha:     f64,
}

processor_init :: proc(p: ^Processor, sample_rate: f64) {
	p^ = {
		alpha     = 1 - math.exp(-SMOOTH_BLOCK / (SMOOTH_SECONDS * sample_rate)),
		gain      = 0, // fades in from silence
		gain_goal = 1,
		wet       = 1,
		wet_goal  = 1,
	}
}

processor_set :: proc(p: ^Processor, program: ^Program) {
	p.gain_goal = program.gain
	p.wet_goal  = 0 if program.bypass else 1
	for side in 0 ..< len(p.stages) {
		// The previous last slot may still need to fade out after a deletion
		// or a channel change. Never move its integrators to the new lane.
		n := program.slots
		if p.count[side] > 0 { n = max(n, p.running[side][p.count[side] - 1] + 1) }
		p.count[side] = 0
		for c, slot in program.stages[side][:n] {
			stage := &p.stages[side][slot]
			if c.g != 0 {
				if !stage.running {
					stage^ = {current = coeffs_bypassed(c), running = true}
				}
				stage.target = c
			} else if stage.running {
				stage.target = coeffs_bypassed(stage.current)
			}
			if stage.running {
				p.running[side][p.count[side]] = slot
				p.count[side] += 1
			}
		}
	}
}

// Preamp still applies while bypassed, so toggling bypass never jumps louder by
// the amount of headroom the preamp was reserving.
processor_run :: proc(p: ^Processor, frames: []Frame) {
	for start := 0; start < len(frames); start += SMOOTH_BLOCK {
		block := frames[start:min(start + SMOOTH_BLOCK, len(frames))]
		dry: [SMOOTH_BLOCK]Frame
		copy(dry[:], block)

		lane_run(p, block, 0)
		lane_run(p, block, 1)
		// Even a unity encode/decode loses low bits on asymmetric signals.
		// Stay in L/R unless an M/S filter is active or still fading out.
		if p.count[2] != 0 || p.count[3] != 0 {
			for &f in block { f = {(f[0] + f[1]) * 0.5, (f[0] - f[1]) * 0.5} }
			lane_run(p, block, 2)
			lane_run(p, block, 3)
			for &f in block { f = {f[0] + f[1], f[0] - f[1]} }
		}

		// Arrive exactly, so that a flat setting leaves samples unaltered.
		if abs(p.gain_goal - p.gain) < 1e-12 { p.gain = p.gain_goal }
		if abs(p.wet_goal - p.wet) < 1e-12 { p.wet = p.wet_goal }
		gain_step := (p.gain_goal - p.gain) * p.alpha / f64(len(block))
		wet_step  := (p.wet_goal - p.wet) * p.alpha / f64(len(block))
		for &frame, i in block {
			p.gain += gain_step
			p.wet  += wet_step
			if p.wet == 0 {
				frame = dry[i]
			} else if p.wet != 1 {
				frame = dry[i] + (frame - dry[i]) * p.wet
			}
			frame *= p.gain
		}
	}
}

@(private)
lane_run :: proc(p: ^Processor, block: []Frame, side: int) {
	// Compact in place as fades finish. A sparse chain (e.g. one tilt
	// shelf beyond the user bank) costs only its running stages per block.
	kept := 0
	for slot, i in p.running[side][:p.count[side]] {
		stage := &p.stages[side][slot]
		stage_run(stage, block, side % 2, p.alpha)
		if stage.running {
			if kept != i { p.running[side][kept] = slot }
			kept += 1
		}
	}
	p.count[side] = kept
}

@(private)
stage_run :: proc(s: ^Stage, block: []Frame, side: int, alpha: f64) {
	from := s.current
	if s.current != s.target || s.a1 == 0 {
		c, t := &s.current, s.target
		// Tuning and damping are ratios. Moving them linearly would cover most of
		// the octaves of a large sweep in the first step, which is audible.
		c.g  *= math.pow(t.g / c.g, alpha)
		c.k  *= math.pow(t.k / c.k, alpha)
		c.m0 += (t.m0 - c.m0) * alpha
		c.m1 += (t.m1 - c.m1) * alpha
		c.m2 += (t.m2 - c.m2) * alpha
		if abs(t.g / c.g - 1) < SETTLED && abs(t.k / c.k - 1) < SETTLED && abs(t.m0 - c.m0) < SETTLED &&
		   abs(t.m1 - c.m1) < SETTLED && abs(t.m2 - c.m2) < SETTLED {
			c^ = t
		}
		s.a1 = 1 / (1 + c.g * (c.g + c.k))
		s.a2 = c.g * s.a1
		s.a3 = c.g * s.a2
	}
	if from == s.target && from == coeffs_bypassed(from) {
		s.running = false
		return
	}

	// The mix is ramped per sample; stepping it per block is audible as zipper noise.
	to := s.current
	scale := 1 / f64(len(block))
	d0, d1, d2 := (to.m0 - from.m0) * scale, (to.m1 - from.m1) * scale, (to.m2 - from.m2) * scale
	m0, m1, m2 := from.m0, from.m1, from.m2
	for &frame in block {
		m0 += d0
		m1 += d1
		m2 += d2
		v0 := frame[side]
		v3 := v0 - s.ic2
		v1 := s.a1 * s.ic1 + s.a2 * v3
		v2 := s.ic2 + s.a2 * s.ic1 + s.a3 * v3
		s.ic1 = 2 * v1 - s.ic1
		s.ic2 = 2 * v2 - s.ic2
		frame[side] = m0 * v0 + m1 * v1 + m2 * v2
	}
}
