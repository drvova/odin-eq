package dsp

import "core:math"
import "core:strings"
import "core:testing"

@(private="file") RATE :: 48_000.0

@(private="file")
db :: proc(ratio: f64) -> f64 { return 20 * math.log10(max(ratio, 1e-9)) }

// The change to a 1 kHz tone with these levels on the left and right, once settled.
@(private="file")
change_db :: proc(band: Band, levels: [2]f64) -> (change: [2]f64) {
	s: State
	band_add(&s, band)
	program, _ := program_make(&s, RATE)
	program.gain = 1
	p := new(Processor); defer free(p)
	processor_init(p, RATE)
	processor_set(p, &program)
	amplitude := Frame{math.pow(10, levels[0] / 20), math.pow(10, levels[1] / 20)}
	peak: Frame
	block: [240]Frame // whole periods
	for n in 0 ..< 200 {
		for &f, i in block { f = amplitude * math.sin(math.TAU * f64(i) / 48) }
		processor_run(p, block[:])
		if n >= 150 { for f in block { peak = {max(peak[0], f[0]), max(peak[1], f[1])} } }
	}
	return {db(peak[0] / amplitude[0]), db(peak[1] / amplitude[1])}
}

@(test)
dynamic_bands_work_only_above_the_threshold :: proc(t: ^testing.T) {
	for type in Filter_Type {
		if !has_gain(type) { continue }
		// A shelf listens far inside its range here, where it reaches its full gain.
		freq := 1000.0
		if type == .Low_Shelf { freq = 8000 }
		if type == .High_Shelf { freq = 100 }
		for gain in ([]f64{-12, 6}) {
			b := Band{type = type, enabled = true, freq = freq, gain = gain, q = 1, is_dynamic = true, threshold = -30}
			for want in ([][2]f64{{-40, 0}, {-22, 4}, {-3, abs(gain)}}) {
				got := change_db(b, {want[0], want[0]})
				testing.expectf(t, abs(got[0] - math.sign(gain) * want[1]) < 0.3, "%v %v dB at %v dB: %v", type, gain, want[0], got)
			}
		}
	}
}

@(test)
linked_dynamic_bands_keep_the_stereo_image :: proc(t: ^testing.T) {
	b := Band{type = .Peak, enabled = true, freq = 1000, gain = -12, q = 1, is_dynamic = true, threshold = -30}
	got := change_db(b, {-20, -50})
	testing.expectf(t, abs(got[0] + 5) < 0.3 && abs(got[0] - got[1]) < 0.01, "%v", got)
	b.channel = .Right
	testing.expect(t, abs(change_db(b, {-20, -50})[1]) < 0.01) // hears only its own side
}

@(test)
idle_dynamic_bands_leave_samples_unaltered :: proc(t: ^testing.T) {
	s: State
	band_add(&s, {type = .Peak, enabled = true, freq = 1000, gain = -12, q = 1, is_dynamic = true, threshold = 0})
	program, _ := program_make(&s, RATE)
	program.gain = 1
	p := new(Processor); defer free(p)
	processor_init(p, RATE)
	processor_set(p, &program)
	block: [256]Frame
	for n in 0 ..< 300 {
		for &f, i in block { f = 0.1 * math.sin(f64(n * 256 + i) * 0.1) }
		wanted := block
		processor_run(p, block[:])
		if n == 299 { testing.expect(t, block == wanted) }
	}
}

// Loud and quiet music by turns. The tone is slow enough that a click stands out of its slope.
@(test)
dynamic_bands_move_without_clicks :: proc(t: ^testing.T) {
	s: State
	band_add(&s, {type = .Low_Shelf, enabled = true, freq = 400, gain = -18, q = 0.7, is_dynamic = true, threshold = -40})
	program, _ := program_make(&s, RATE)
	program.gain = 1
	p := new(Processor); defer free(p)
	processor_init(p, RATE)
	processor_set(p, &program)
	block: [256]Frame
	last, slope, kink: f64
	for n in 0 ..< 600 {
		for &f, i in block {
			at := f64(n * 256 + i) / RATE
			f = (0.505 + 0.495 * math.sin(math.TAU * 2 * at)) * math.sin(math.TAU * 40 * at)
		}
		processor_run(p, block[:])
		for f in block {
			if n > 100 { kink = max(kink, abs(f[0] - last - slope)) }
			slope, last = f[0] - last, f[0]
		}
	}
	testing.expectf(t, kink < 0.0005, "slope changed by %v in one sample", kink)
}

@(test)
automatic_preamp_does_not_rely_on_dynamic_cuts :: proc(t: ^testing.T) {
	boost := Band{type = .Peak, enabled = true, freq = 1000, gain = 6, q = 1}
	cut := Band{type = .Peak, enabled = true, freq = 1000, gain = -6, q = 1, is_dynamic = true, threshold = -30}
	s := State{auto_preamp = true}
	band_add(&s, boost)
	band_add(&s, cut)
	_, preamp := program_make(&s, RATE)
	testing.expectf(t, abs(preamp + 6) < 0.01, "%v", preamp)
}

@(test)
dynamic_bands_survive_the_preset_format :: proc(t: ^testing.T) {
	s: State
	band_add(&s, {type = .Peak, enabled = true, freq = 3000, gain = -6, q = 2, is_dynamic = true, threshold = -34.5})
	band_add(&s, {type = .Low_Shelf, freq = 100, gain = 4, q = 0.7, is_dynamic = true, threshold = -20, channel = .Side})
	band_add(&s, {type = .Peak, enabled = true, freq = 500, gain = 2, q = 1, channel = .Side})
	text := preset_format(&s, 0)
	defer delete(text)
	got, skipped := preset_parse(text)
	testing.expect(t, got == s && skipped == 0, text)
	// Any other program reads the comments as nothing and must find these two off.
	testing.expect_value(t, strings.count(text, ": OFF"), 2)
}
