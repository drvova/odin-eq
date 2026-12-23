package audio

import "core:math"
import "core:testing"

import "../dsp"

@(private="file")
Player :: struct { loudness: Loudness, night: Night, at: int }

// Plays a 1 kHz tone through night mode and returns the peak of the last block.
@(private="file")
play :: proc(p: ^Player, on: bool, level_db, seconds: f64) -> (peak_db: f64) {
	RATE :: 48_000.0
	block: [BLOCK]dsp.Frame
	for _ in 0 ..< int(seconds * RATE / BLOCK) {
		for &f in block { f = math.pow(10, level_db / 20) * math.sin(math.TAU * 1000 * f64(p.at) / RATE); p.at += 1 }
		loudness_run(&p.loudness, block[:])
		night_run(&p.night, on, -30, p.loudness.energy, BLOCK / RATE, block[:])
	}
	peak: f64
	for f in block { peak = max(peak, abs(f[0])) }
	return 20 * math.log10(peak)
}

// A 1 kHz sine in both channels has the loudness of its peak level.
@(test)
night_mode_turns_down_only_what_is_too_loud :: proc(t: ^testing.T) {
	p := new(Player); defer free(p)
	loudness_init(&p.loudness, 48_000)
	testing.expect(t, abs(play(p, true, -40, 3) + 40) < 0.01) // below the limit nothing happens
	testing.expect_value(t, p.night.gain_db, 0)
	loud := play(p, true, -10, 3)
	testing.expectf(t, abs(loud + 30) < 0.3, "%v", loud)
	testing.expectf(t, abs(play(p, true, -40, 1) + 40) > 3, "it must not jump back up")
	testing.expect(t, abs(play(p, true, -40, 8) + 40) < 0.01)
}

@(test)
night_mode_catches_sudden_sounds :: proc(t: ^testing.T) {
	p := new(Player); defer free(p)
	loudness_init(&p.loudness, 48_000)
	play(p, true, -45, 3)
	burst := play(p, true, -6, 0.1)
	testing.expectf(t, burst < -20, "%v dB after 0.1 s", burst)
}

@(test)
night_mode_off_leaves_samples_unaltered :: proc(t: ^testing.T) {
	n: Night
	block: [BLOCK]dsp.Frame
	for &f, i in block { f = math.sin(f64(i)) }
	before := block
	for _ in 0 ..< 100 { night_run(&n, false, -30, 1, 0.005, block[:]) }
	testing.expect(t, block == before)
}
