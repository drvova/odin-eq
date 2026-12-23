package audio

import "core:math"
import "core:testing"

import "../dsp"

@(private="file")
play :: proc(l: ^Loudness, rate, freq, level_db, seconds: f64, phase := 0.0) {
	block: [BLOCK]dsp.Frame
	level := math.pow(10, level_db / 20)
	for b in 0 ..< int(seconds * rate / BLOCK) {
		for &f, i in block { f = level * math.sin(math.TAU * freq * f64(b * BLOCK + i) / rate + phase) }
		loudness_run(l, block[:])
	}
}

@(private="file")
shown :: proc(l: ^Loudness) -> (values: [4]f64) {
	for bits, i in l.shown { values[i] = f64(transmute(f32)bits) }
	return
}

// The first signal of EBU Tech 3341, at each rate.
@(test)
loudness_is_the_same_at_every_rate :: proc(t: ^testing.T) {
	for rate in ([]f64{44_100, 48_000, 96_000}) {
		l := new(Loudness); defer free(l)
		loudness_init(l, rate)
		testing.expect_value(t, shown(l)[0], NO_LOUDNESS)
		play(l, rate, 1000, -23, 4)
		got := shown(l)
		testing.expectf(t, abs(got[0] + 23) < 0.1 && abs(got[1] + 23) < 0.1, "%v at %v", got, rate)
	}
}

@(test)
quiet_parts_do_not_count :: proc(t: ^testing.T) {
	l := new(Loudness); defer free(l)
	loudness_init(l, 48_000)
	play(l, 48_000, 1000, -36, 4)
	play(l, 48_000, 1000, -23, 16)
	play(l, 48_000, 1000, -75, 4)
	testing.expectf(t, abs(shown(l)[1] + 23) < 0.1, "%v", shown(l))
}

// The first signal of EBU Tech 3342.
@(test)
range_spans_quiet_to_loud :: proc(t: ^testing.T) {
	l := new(Loudness); defer free(l)
	loudness_init(l, 48_000)
	play(l, 48_000, 1000, -20, 20)
	play(l, 48_000, 1000, -30, 20)
	testing.expectf(t, abs(shown(l)[2] - 10) < 1, "%v", shown(l))
}

// Samples at 45 degrees reach only 0.707 of the curve through them.
@(test)
true_peak_lies_between_samples_until_reset :: proc(t: ^testing.T) {
	l := new(Loudness); defer free(l)
	loudness_init(l, 48_000)
	play(l, 48_000, 12_000, -6, 1, math.PI / 4)
	testing.expectf(t, shown(l)[3] > -6.4 && shown(l)[3] < -5.8, "%v", shown(l))
	l.reset = true
	play(l, 48_000, 1000, -40, 1)
	testing.expectf(t, shown(l)[3] < -30, "%v", shown(l))
}
