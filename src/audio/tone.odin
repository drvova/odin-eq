package audio

import "core:math"

import "../dsp"

Signal :: enum { Sine, Pink_Noise, Octave_Noise, Third_Octave_Noise }

Tone :: struct {
	on:       bool,
	signal:   Signal,
	channel:  dsp.Channel,
	freq:     f64,
	level_db: f64, // sine: peak; noise: RMS
	pan_db:   f64, // positive attenuates left, negative attenuates right
}

@(private) PINK_SECTIONS :: 7

@(private)
Generator :: struct {
	rate:         f64,
	phase:        f64,
	freq:         f64,
	gains:        dsp.Frame,
	program_gain: f64,
	alpha:        f64,

	random:       Dither,
	pink:         [PINK_SECTIONS]struct { b0, b1, a1, x, y: f64 },
	band:         [2]struct { ic1, ic2: f64 },
	noise_scale:  [Signal]f64, // to unit RMS
}

@(private)
generator_init :: proc(g: ^Generator, rate: f64) {
	g^ = {
		rate         = rate,
		program_gain = 1,
		alpha        = 1 - math.exp(-1 / (0.010 * rate)),
		random       = {0xD1B5_4A32_D192_ED03},
	}
	// -3 dB per octave: one pole every two octaves, each with a zero one octave above.
	for &s, i in g.pink {
		warp :: proc(freq, rate: f64) -> f64 { return math.tan(math.PI * min(freq, 0.45 * rate) / rate) }
		pole := warp(10 * math.pow(f64(4), f64(i)), rate)
		zero := warp(20 * math.pow(f64(4), f64(i)), rate)
		s.b0 = (1 + zero) / (1 + pole)
		s.b1 = (zero - 1) / (1 + pole)
		s.a1 = (pole - 1) / (1 + pole)
	}
	// Measured rather than derived. Pink noise holds equal power per octave, so the
	// band-limited figures are valid at any centre frequency.
	for signal in Signal {
		if signal == .Sine { continue }
		count := int(rate)
		power: f64
		for _ in 0 ..< count {
			v := noise_next(g, signal, math.tan(math.PI * 1000 / rate))
			power += v * v
		}
		g.noise_scale[signal] = 1 / math.sqrt(power / f64(count))
	}
}

// Replaces the program with the test signal, with short fades on every change.
@(private)
generator_run :: proc(g: ^Generator, tone: Tone, block: []dsp.Frame) {
	silent := abs(g.gains[0]) + abs(g.gains[1]) < 1e-7
	if !tone.on && silent && g.program_gain > 1 - 1e-7 { return }
	if silent { g.freq = tone.freq }

	level := math.pow(10, tone.level_db / 20) if tone.on else 0
	goals: dsp.Frame
	switch tone.channel {
	case .Both, .Mid: goals = {level, level}
	case .Left:       goals = {level, 0}
	case .Right:      goals = {0, level}
	case .Side:       goals = {level, -level}
	}
	goals *= {math.pow(10, -max(tone.pan_db, 0) / 20), math.pow(10, min(tone.pan_db, 0) / 20)}
	program_goal := 0.0 if tone.on else 1.0
	warped := math.tan(math.PI * min(g.freq, 0.45 * g.rate) / g.rate)
	for &frame in block {
		g.freq += (tone.freq - g.freq) * g.alpha
		g.gains += (goals - g.gains) * g.alpha
		g.program_gain += (program_goal - g.program_gain) * g.alpha
		v: f64
		if tone.signal == .Sine {
			g.phase += g.freq / g.rate
			g.phase -= math.floor(g.phase)
			v = math.sin(math.TAU * g.phase)
		} else {
			v = noise_next(g, tone.signal, warped) * g.noise_scale[tone.signal]
		}
		frame = frame * g.program_gain + g.gains * v
	}
}

@(private="file")
noise_next :: proc(g: ^Generator, signal: Signal, warped: f64) -> f64 {
	v := dither_next(&g.random)
	for &s in g.pink {
		y := s.b0 * v + s.b1 * s.x - s.a1 * s.y
		s.x, s.y = v, y
		v = y
	}
	damping: f64 // 1/Q of each of two cascaded band-pass filters
	switch signal {
	case .Sine, .Pink_Noise:   return v
	case .Octave_Noise:        damping = 0.7071
	case .Third_Octave_Noise:  damping = 0.2316
	}
	a1 := 1 / (1 + warped * (warped + damping))
	for &s in g.band {
		v3 := v - s.ic2
		v1 := a1 * (s.ic1 + warped * v3)
		v2 := s.ic2 + warped * v1
		s.ic1, s.ic2 = 2 * v1 - s.ic1, 2 * v2 - s.ic2
		v = damping * v1
	}
	return v
}
