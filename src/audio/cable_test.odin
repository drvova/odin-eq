package audio

import "core:math"
import "core:testing"

import "../dsp"

// The cable's queue as the driver produces it, read in bursts by an output device
// whose clock disagrees with the PC's.
@(test)
steering_locks_to_the_output_clock :: proc(t: ^testing.T) {
	for rate in ([]f64{44_100, 48_000, 768_000}) {
		for drift in ([]f64{-300e-6, 0, 300e-6}) {
			s := Steering{rate = rate, target = 0.020 * rate, fill = 0.030 * rate}
			queued := s.fill
			trim: i32
			owed, lowest, highest, mean, wander: f64
			updates := 0
			lowest = 1e9
			SECONDS :: 120
			for period in 0 ..< SECONDS * 100 {
				queued += rate / 100 * (1 + f64(trim) * 1e-9)
				owed += rate / 100 * (1 + drift)
				for owed >= BLOCK {
					owed -= BLOCK
					queued -= BLOCK
					trim = steering_update(&s, queued, BLOCK)
					lowest = min(lowest, queued)
					if period > SECONDS * 50 {
						highest = max(highest, queued)
						mean += f64(trim) * 1e-9
						wander = max(wander, abs(f64(trim) * 1e-9 - drift))
						updates += 1
					}
				}
			}
			testing.expectf(t, lowest > 0, "%v Hz, drift %v: queue ran dry (%v)", rate, drift, lowest)
			testing.expectf(t, highest < 0.040 * rate, "%v Hz, drift %v: queue grew to %v", rate, drift, highest)
			// Reading in blocks makes the trim ripple around the drift; 100 ppm is 0.17 cent.
			mean /= f64(updates)
			testing.expectf(t, abs(mean - drift) < 5e-6, "%v Hz: mean trim %v for drift %v", rate, mean, drift)
			testing.expectf(t, wander < 100e-6, "%v Hz, drift %v: trim wanders by %v", rate, drift, wander)
		}
	}
}

// With no filters and no volume change, samples must leave EQ unaltered.
@(test)
flat_path_is_bit_exact :: proc(t: ^testing.T) {
	COUNT :: 96_000 // the entry fade settles within the first half
	Case :: struct { encoding: Encoding, container: int, mask: u32 }
	cases := []Case{{.Int32, 32, ~u32(0)}, {.Int24_In_32, 32, 0xFFFF_FF00}, {.Int24, 24, ~u32(0)}, {.Int16, 16, ~u32(0)}}
	source, result := make([]u32, COUNT * 2), make([]u32, COUNT * 2)
	frames := make([]dsp.Frame, COUNT)
	p := new(dsp.Processor)
	state: dsp.State
	program := new(dsp.Program)
	defer { delete(source); delete(result); delete(frames); free(p); free(program) }
	program^, _ = dsp.program_make(&state, 48_000, nil)
	for c in cases {
		x := u32(0x1234_5678)
		for &v in source {
			x ~= x << 13; x ~= x >> 17; x ~= x << 5
			v = x & c.mask
		}
		decode(([^]byte)(raw_data(source))[:COUNT * 2 * c.container / 8], c.container, frames)
		dsp.processor_init(p, 48_000)
		dsp.processor_set(p, program)
		volume: f64
		dsp.processor_run(p, frames)
		for &frame in frames {
			approach(&volume, 1, 1 - math.exp(-1 / (0.010 * 48_000.0)))
			frame *= volume
		}
		d := Dither{1}
		encode(frames, ([^]byte)(raw_data(result)), c.encoding, &d)
		words := COUNT * 2 * c.container / 32
		different := 0
		for i in words / 2 ..< words { if source[i] != result[i] { different += 1 } }
		testing.expectf(t, different == 0, "%v: %d of %d words differ", c.encoding, different, words / 2)
	}
}

@(test)
cable_is_recognized_by_name :: proc(t: ^testing.T) {
	testing.expect(t, is_cable("Speakers (Odin EQ Cable)"))
	testing.expect(t, is_cable("Speakers (2- Odin EQ Cable)")) // Windows numbers reinstalled devices
	testing.expect(t, !is_cable("Speakers (Realtek(R) Audio)"))
}
