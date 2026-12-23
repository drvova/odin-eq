package audio

import "core:math"
import "core:testing"

import "../dsp"

@(private="file")
settled :: proc(m: Monitor, volume_db: f64, frame: dsp.Frame) -> dsp.Frame {
	state: Monitor_State
	target := monitor_target(m, volume_db, 48_000)
	block: [BLOCK]dsp.Frame
	for _ in 0 ..< 100 {
		for &f in block { f = frame }
		monitor_run(&state, target, 0.01, block[:])
	}
	return block[BLOCK - 1]
}

@(test)
listening_picks_the_right_part :: proc(t: ^testing.T) {
	heard := [Listen]dsp.Frame{.Stereo = {0.5, 0.25}, .Mono = {0.375, 0.375}, .Sides = {0.125, -0.125}, .Left = {0.5, 0}, .Right = {0, 0.25}}
	for want, listen in heard { testing.expect_value(t, settled({listen = listen}, 0, {0.5, 0.25}), want) }
}

@(test)
dim_adds_to_the_volume_and_mute_wins :: proc(t: ^testing.T) {
	got := settled({dim = true, dim_db = -20}, -20, {1, 1})
	testing.expectf(t, math.abs(got[0] - 0.01) < 1e-9 && got[0] == got[1], "%v", got)
	testing.expect_value(t, settled({dim_db = -20}, 0, {1, 1}), dsp.Frame{1, 1}) // only while on
	testing.expect_value(t, settled({dim = true, dim_db = -20, mute = true}, 0, {1, 1}), dsp.Frame{})
}

// A constant input shows every step of the gain as a step of the output.
@(test)
switching_what_is_heard_does_not_click :: proc(t: ^testing.T) {
	state: Monitor_State
	block: [BLOCK]dsp.Frame
	last: dsp.Frame
	for listen in Listen {
		target := monitor_target({listen = listen, dim = listen == .Sides, dim_db = -20}, 0, 48_000)
		for _ in 0 ..< 20 {
			for &f in block { f = {1, -1} }
			monitor_run(&state, target, 0.005, block[:])
			for f in block {
				testing.expect(t, abs(f[0] - last[0]) < 0.011 && abs(f[1] - last[1]) < 0.011)
				last = f
			}
		}
	}
}
