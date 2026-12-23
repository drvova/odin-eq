package audio

import "core:math"
import "core:testing"

import "../dsp"

@(test)
integer_encoding :: proc(t: ^testing.T) {
	COUNT :: 48_000
	input := make([]dsp.Frame, COUNT); defer delete(input)
	bytes := make([]byte, COUNT * 8); defer delete(bytes)
	STEP :: 1.0 / (1 << 23)
	for &f in input { f = {0.25 + 0.3 * STEP, -2} } // a level between two steps, and an overload
	d := Dither{1}
	encode(input, raw_data(bytes), .Int24, &d)
	mean: f64
	for i in 0 ..< COUNT {
		b := bytes[i * 6:]
		mean += f64(i32(u32(b[0]) << 8 | u32(b[1]) << 16 | u32(b[2]) << 24) >> 8) / COUNT
		testing.expect_value(t, [3]byte{b[3], b[4], b[5]}, [3]byte{0, 0, 0x80})
	}
	// Dither preserves detail finer than one step; plain rounding would lose it.
	testing.expectf(t, abs(mean / (1 << 23) - input[0][0]) < 0.02 * STEP, "mean error %v steps", mean - input[0][0] / STEP)

	silence := [2]dsp.Frame{}
	encode(silence[:], raw_data(bytes), .Int32, &d)
	testing.expect_value(t, ([^]u64)(raw_data(bytes))[0], 0)
	top := [1]dsp.Frame{{1, -1}}
	encode(top[:], raw_data(bytes), .Int32, &d)
	testing.expect(t, ([^]i32)(raw_data(bytes))[0] > 0x7FFF_FF00, "full scale must not wrap")
}

@(test)
noise_levels_and_slope :: proc(t: ^testing.T) {
	RATE :: 96_000.0
	g := new(Generator); defer free(g)
	generator_init(g, RATE)
	block := make([]dsp.Frame, 1 << 18); defer delete(block)
	for signal in ([]Signal{.Pink_Noise, .Octave_Noise, .Third_Octave_Noise}) {
		tone := Tone{on = true, signal = signal, freq = 4000, level_db = -20, channel = .Left}
		for &f in block { f = 0 }
		generator_run(g, tone, block)
		power: f64
		tail := block[len(block) / 2:]
		for f in tail { power += f[0] * f[0] / f64(len(tail)); testing.expect(t, abs(f[1]) < 1e-3) }
		db := 10 * math.log10(power)
		testing.expectf(t, abs(db + 20) < 1.5, "%v level %v dB", signal, db)
	}
	// Equal power per octave: compare octave bands of pink noise three octaves apart.
	f := dsp.fft_make(1 << 18); defer dsp.fft_destroy(&f)
	re, im := make([]f64, 1 << 18), make([]f64, 1 << 18)
	defer { delete(re); delete(im) }
	generator_run(g, {on = true, signal = .Pink_Noise, freq = 1000, level_db = 0}, block)
	for v, i in block { re[i] = v[0] }
	dsp.fft_run(&f, re, im)
	octave :: proc(re, im: []f64, from: f64) -> (power: f64) {
		lo := int(from / RATE * f64(len(re)))
		for i in lo ..< 2 * lo { power += re[i] * re[i] + im[i] * im[i] }
		return
	}
	d := 10 * math.log10(octave(re, im, 8000) / octave(re, im, 1000))
	testing.expectf(t, abs(d) < 1.5, "octaves differ by %v dB", d)
}

@(test)
output_ring_counts_dropouts :: proc(t: ^testing.T) {
	r := new(Out_Ring); defer free(r)
	out_ring_init(r, 100)
	block: [60]dsp.Frame
	out_ring_write(r, block[:])
	out_ring_read(r, block[:])
	testing.expect_value(t, r.read_pos, 0) // still filling, not a dropout
	testing.expect_value(t, r.dropouts, 0)
	out_ring_write(r, block[:])
	testing.expect(t, !out_ring_wants(r))
	for _ in 0 ..< 3 { out_ring_read(r, block[:]) }
	testing.expect_value(t, r.dropouts, 1)
}

@(test)
unsupported_rates_name_an_alternative :: proc(t: ^testing.T) {
	c: Capabilities // a DAC without the 44.1 kHz family
	for rate, i in RATES { if rate % 48_000 == 0 && rate <= 384_000 { c.exclusive[i] = .Int32 } }
	testing.expect_value(t, rate_error(&c, 48_000, 8), "")
	testing.expect_value(t, rate_error(&c, 44_100, 2), "This output has no exclusive 88.2 kHz mode. Set the captured device to 48 kHz in Windows.")
	none: Capabilities
	testing.expect(t, rate_error(&none, 48_000, 1) != "")
}

@(test)
invalid_samples_become_silence :: proc(t: ^testing.T) {
	block := [3]dsp.Frame{{0.5, math.nan_f64()}, {math.inf_f64(1), -0.25}, {1, math.inf_f64(-1)}}
	discard_invalid(block[:])
	testing.expect_value(t, block, [3]dsp.Frame{{0.5, 0}, {0, -0.25}, {1, 0}})
}

@(test)
tone_reaches_every_channel :: proc(t: ^testing.T) {
	block := make([]dsp.Frame, 48_000); defer delete(block)
	g := new(Generator); defer free(g)
	for want, channel in ([dsp.Channel][2]f64{.Both = {1, 1}, .Left = {1, 0}, .Right = {0, 1}, .Mid = {1, 1}, .Side = {1, -1}}) {
		generator_init(g, 48_000)
		for &f in block { f = {0.5, 0.5} }
		generator_run(g, {on = true, freq = 1000, channel = channel}, block)
		power, product: f64
		for f in block[24_000:] { power += f[0] * f[0] + f[1] * f[1]; product += 2 * f[0] * f[1] }
		testing.expectf(t, abs(power / 24_000 - (abs(want[0]) + abs(want[1])) / 2) < 1e-3, "%v: power %v", channel, power / 24_000)
		testing.expectf(t, abs(product / 24_000 - want[0] * want[1]) < 1e-3, "%v: phase %v", channel, product / 24_000)
		generator_run(g, {on = true, freq = 1000, channel = channel, pan_db = 6}, block)
		testing.expectf(t, abs(abs(g.gains[0]) - abs(want[0]) * 0.5012) < 1e-3 && abs(abs(g.gains[1]) - abs(want[1])) < 1e-3, "%v: moved right %v", channel, g.gains)
		generator_run(g, {channel = channel, freq = 1000}, block) // off again
		testing.expectf(t, g.gains == {} || abs(g.gains[0]) + abs(g.gains[1]) < 1e-7, "%v does not stop", channel)
	}
}
