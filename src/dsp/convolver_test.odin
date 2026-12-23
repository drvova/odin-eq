package dsp

import "core:encoding/endian"
import "core:math"
import "core:math/rand"
import "core:testing"

@(private="file")
noise :: proc(count: int) -> []f64 {
	out := make([]f64, count)
	for &v in out { v = rand.float64_range(-1, 1) }
	return out
}

@(test)
convolution_matches_direct_sum :: proc(t: ^testing.T) {
	Case :: struct { taps, factor, block: int, stereo: bool }
	for c in ([]Case{{1, 1, 64, false}, {300, 1, 64, true}, {1000, 4, 32, true}, {511, 2, 128, false}}) {
		left := noise(c.taps); defer delete(left)
		right := noise(c.taps) if c.stereo else left
		defer if c.stereo { delete(right) }
		cv: Convolver
		convolver_init(&cv, {left, right}, c.factor, c.block)
		defer convolver_destroy(&cv)

		COUNT :: 1500
		input, out := make([]Frame, COUNT), make([]Frame, COUNT * c.factor)
		defer { delete(input); delete(out) }
		for &f in input { f = {rand.float64_range(-1, 1), rand.float64_range(-1, 1)} }
		for at := 0; at < COUNT; at += 37 { // block sizes that never line up
			n := min(37, COUNT - at)
			convolver_run(&cv, input[at:][:n], out[at * c.factor:][:n * c.factor])
		}
		worst: f64
		for i in 0 ..< (COUNT - c.block) * c.factor {
			want: Frame
			for k := i % c.factor; k < c.taps && k <= i; k += c.factor {
				x := input[(i - k) / c.factor]
				want += {x[0] * left[k], x[1] * right[k]}
			}
			got := out[i + c.block * c.factor]
			worst = max(worst, abs(got[0] - want[0]), abs(got[1] - want[1]))
		}
		testing.expectf(t, worst < 1e-12, "%v: error %v", c, worst)
	}
}

// Magnitude of the whole filter at a frequency given in units of the source rate.
@(private="file")
kernel_db :: proc(h: []f64, factor: int, freq: f64) -> f64 {
	re, im: f64
	for v, i in h {
		a := math.TAU * math.mod(freq * f64(i) / f64(factor), 1)
		re += v * math.cos(a)
		im += v * math.sin(a)
	}
	return 20 * math.log10(max(math.hypot(re, im) / f64(factor), 1e-15))
}

@(private="file")
check_kernel :: proc(t: ^testing.T, taps, factor: int) {
	h := upsample_kernel(taps, factor); defer delete(h)
	edge := 0.5 - upsample_transition(taps, 1)
	for f in ([]f64{0, 0.25, edge}) {
		db := kernel_db(h, factor, f)
		testing.expectf(t, abs(db) < 1e-4, "%d x%d: passband %v dB at %v", taps, factor, db, f)
	}
	for f in ([]f64{0.5, 0.75, 1}) {
		db := kernel_db(h, factor, f)
		testing.expectf(t, db < -(UPSAMPLE_STOPBAND_DB - 5), "%d x%d: stopband %v dB at %v", taps, factor, db, f)
	}
}

@(test)
upsampling_filter_short :: proc(t: ^testing.T) { check_kernel(t, 2048, 8) }
@(test)
upsampling_filter_long :: proc(t: ^testing.T) { check_kernel(t, 32_768, 8) }
@(test)
upsampling_filter_extreme :: proc(t: ^testing.T) { check_kernel(t, 458_752, 8) }

@(test)
upsampled_sine_is_clean :: proc(t: ^testing.T) {
	FACTOR :: 4
	h := upsample_kernel(2048, FACTOR); defer delete(h)
	cv: Convolver
	convolver_init(&cv, {h, h}, FACTOR, 512); defer convolver_destroy(&cv)
	COUNT :: 8192
	input, out := make([]Frame, COUNT), make([]Frame, COUNT * FACTOR)
	defer { delete(input); delete(out) }
	freq := 19_000.0 / 48_000
	for &f, i in input { f = math.sin(math.TAU * freq * f64(i)) }
	convolver_run(&cv, input, out)
	delay := f64(1024 + 512)
	worst: f64
	for i in 4 * 4096 ..< COUNT * FACTOR {
		want := math.sin(math.TAU * freq * (f64(i) / FACTOR - delay))
		worst = max(worst, abs(out[i][0] - want))
	}
	testing.expectf(t, worst < 1e-6, "error %v", worst)
}

@(private="file")
wav :: proc(format, channels, depth: u16, rate: u32, payload: []byte) -> []byte {
	b := make([]byte, 44 + len(payload))
	copy(b, "RIFF"); copy(b[8:], "WAVEfmt ")
	endian.unchecked_put_u32le(b[4:], u32(36 + len(payload)))
	endian.unchecked_put_u32le(b[16:], 16)
	endian.unchecked_put_u16le(b[20:], format)
	endian.unchecked_put_u16le(b[22:], channels)
	endian.unchecked_put_u32le(b[24:], rate)
	endian.unchecked_put_u16le(b[34:], depth)
	copy(b[36:], "data")
	endian.unchecked_put_u32le(b[40:], u32(len(payload)))
	copy(b[44:], payload)
	return b
}

@(test)
impulse_files_are_read :: proc(t: ^testing.T) {
	pcm24 := wav(1, 2, 24, 48_000, {0, 0, 0x40, 0, 0, 0xC0}); defer delete(pcm24)
	m, error := impulse_parse(pcm24); defer impulse_destroy(&m)
	testing.expect_value(t, error, "")
	testing.expect_value(t, m.samples[0][0], 0.5)
	testing.expect_value(t, m.samples[1][0], -0.5)
	testing.expectf(t, abs(curve_at(m.curves[0], 1000) + 6.0206) < 0.001, "level %v", curve_at(m.curves[0], 1000))

	mono := wav(1, 1, 16, 44_100, {0, 0x40}); defer delete(mono)
	n, mono_error := impulse_parse(mono); defer impulse_destroy(&n)
	testing.expect_value(t, mono_error, "")
	testing.expect_value(t, n.samples[1][0], 0.5)

	quad := wav(1, 4, 16, 48_000, {0, 0, 0, 0, 0, 0, 0, 0}); defer delete(quad)
	_, quad_error := impulse_parse(quad)
	testing.expect(t, quad_error != "")
	for cut in 0 ..< len(pcm24) { // truncated files must fail or load, never crash
		x, _ := impulse_parse(pcm24[:cut])
		impulse_destroy(&x)
	}
}

@(test)
impulse_resampling_keeps_response :: proc(t: ^testing.T) {
	// A decaying 1 kHz resonance, converted both ways.
	src := make([]f64, 4000); defer delete(src)
	level :: proc(h: []f64, freq, rate: f64) -> f64 {
		re, im: f64
		for v, i in h { a := math.TAU * freq * f64(i) / rate; re += v * math.cos(a); im += v * math.sin(a) }
		return 20 * math.log10(math.hypot(re, im))
	}
	for rates in ([][2]f64{{44_100, 48_000}, {96_000, 48_000}}) {
		for &v, i in src { v = math.exp(-f64(i) / 200) * math.sin(math.TAU * 1000 * f64(i) / rates[0]) }
		out := impulse_resampled(src, rates[0], rates[1]); defer delete(out)
		for f in ([]f64{100, 1000, 10_000}) {
			d := level(out, f, rates[1]) - level(src, f, rates[0])
			testing.expectf(t, abs(d) < 0.02, "%v at %v Hz: %v dB", rates, f, d)
		}
	}
}

@(test)
auto_preamp_covers_convolution :: proc(t: ^testing.T) {
	file := wav(3, 1, 32, 48_000, {0, 0, 0, 0x40}); defer delete(file) // a single tap of 2.0
	m, _ := impulse_parse(file); defer impulse_destroy(&m)
	s: State
	s.auto_preamp = true
	band_add(&s, {enabled = true, freq = 1000, gain = 6, q = 1})
	_, db := program_make(&s, 48_000, &m)
	testing.expectf(t, abs(db + 12.0206) < 0.001, "preamp %v", db)
}
