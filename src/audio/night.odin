package audio

import "core:math"

import "../dsp"

// Night mode: turns the music down while it is louder than a limit, and leaves the rest alone.
// It never turns anything up, so it cannot clip.

@(private="file") WINDOW_SECONDS :: 0.400 // the momentary loudness of BS.1770, here as a one-pole average
@(private="file") SUDDEN_SECONDS :: 0.040
@(private="file") SUDDEN_DB      :: 6.0 // how far a short burst may rise above the limit
@(private="file") RISE_DB        :: 4.0 // per second, back up; slower than speech, so that it does not pump

@(private)
Night :: struct {
	average, sudden: f64, // energy
	gain_db:         f64, // at the end of the last block, 0 or less
}

// `energy` is the weighted mean energy of this block of music, see loudness_run.
@(private)
night_run :: proc(n: ^Night, on: bool, limit_lufs, energy, seconds: f64, block: []dsp.Frame) {
	n.average += (energy - n.average) * (1 - math.exp(-seconds / WINDOW_SECONDS))
	n.sudden += (energy - n.sudden) * (1 - math.exp(-seconds / SUDDEN_SECONDS))
	goal := 0.0
	if on { goal = min(limit_lufs - max(level(n.average), level(n.sudden) - SUDDEN_DB), 0) }
	from := n.gain_db
	n.gain_db = min(goal, from + RISE_DB * seconds)
	if from == 0 && n.gain_db == 0 { return }
	start, end := math.pow(10, from / 20), math.pow(10, n.gain_db / 20)
	for &frame, i in block { frame *= start + (end - start) * f64(i + 1) / f64(len(block)) }
}
