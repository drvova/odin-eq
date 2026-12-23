package audio

import "../dsp"

// Holds each channel back by its own time, for speakers at different distances.

MAX_DELAY_MS :: 100.0
@(private="file") DELAY_FRAMES :: 1 << 17 // power of two; 0.17 s at 768 kHz

@(private)
Delay :: struct {
	past:     [DELAY_FRAMES]dsp.Frame, // a ring
	at:       int,
	from, to: [2]int, // frames
	fade:     f64, // 1 once `to` is heard alone
}

@(private)
delay_frames :: proc(ms: [2]f64, rate: f64) -> (frames: [2]int) {
	for m, side in ms { frames[side] = min(int(clamp(m, 0, MAX_DELAY_MS) / 1000 * rate + 0.5), DELAY_FRAMES - 1) }
	return
}

// Changes fade from the old time to the new one; sliding would bend the pitch.
@(private)
delay_run :: proc(d: ^Delay, target: [2]int, rate: f64, block: []dsp.Frame) {
	FADE_SECONDS :: 0.02
	step := 1 / (FADE_SECONDS * rate)
	for &frame in block {
		d.past[d.at] = frame
		if d.to != target && d.fade >= 1 { d.from, d.to, d.fade = d.to, target, 0 }
		if d.fade < 1 { d.fade = min(d.fade + step, 1) }
		for &sample, side in frame {
			sample = d.past[(d.at - d.to[side]) & (DELAY_FRAMES - 1)][side]
			if d.fade < 1 { sample = sample * d.fade + d.past[(d.at - d.from[side]) & (DELAY_FRAMES - 1)][side] * (1 - d.fade) }
		}
		d.at = (d.at + 1) & (DELAY_FRAMES - 1)
	}
}
