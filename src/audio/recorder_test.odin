package audio

import "core:os"
import "core:testing"
import "core:time"

import "../dsp"

@(test)
recording_holds_every_sample :: proc(t: ^testing.T) {
	PATH :: "recorder_test.wav"
	defer os.remove(PATH)
	e := new(Engine); defer free(e)
	e.running, e.source_rate = true, 48_000
	value :: proc(n: int) -> dsp.Frame { return {f64(n % 9973) / 9973, -1.5 * f64(n % 7919) / 7919} } // also above full scale
	BLOCKS :: 700 // more than the ring holds
	for _ in 0 ..< 2 { // the second starts where the ring was left
		testing.expect(t, recording_start(e, PATH))
		n := 0
		for i in 0 ..< BLOCKS {
			block: [BLOCK]dsp.Frame
			for &f in block { f = value(n); n += 1 }
			recorder_push(&e.recorder, 48_000, block[:])
			recorder_push(&e.recorder, 44_100, block[:]) // another rate does not belong in the file
			if i % 50 == 0 { time.sleep(60 * time.Millisecond) }
		}
		error, seconds, lost := recording_stop(e)
		testing.expect(t, error == .None && lost == 0 && seconds == f64(n) / 48_000)
		recorder_push(&e.recorder, 48_000, make([]dsp.Frame, BLOCK, context.temp_allocator)) // after the stop

		data, read_error := os.read_entire_file(PATH, context.temp_allocator)
		testing.expect(t, read_error == nil)
		m, problem := dsp.impulse_parse(data)
		defer dsp.impulse_destroy(&m)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, m.sample_rate, 48_000)
		testing.expect_value(t, len(m.samples[0]), n)
		wrong := 0
		for i in 0 ..< min(n, len(m.samples[0])) {
			if f32(m.samples[0][i]) != f32(value(i)[0]) || f32(m.samples[1][i]) != f32(value(i)[1]) { wrong += 1 }
		}
		testing.expect_value(t, wrong, 0)
	}
	testing.expect(t, !recording_start(e, "no such folder/x.wav") && !recording(e))
}
