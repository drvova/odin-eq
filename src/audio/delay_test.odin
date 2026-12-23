package audio

import "core:testing"

import "../dsp"

@(test)
delay_holds_each_side_back :: proc(t: ^testing.T) {
	d := new(Delay); defer free(d)
	d.fade = 1
	target := delay_frames({0, 2}, 48_000)
	testing.expect_value(t, target, [2]int{0, 96})
	testing.expect_value(t, delay_frames({1000, -5}, 768_000), [2]int{76_800, 0})
	block: [BLOCK]dsp.Frame
	last: dsp.Frame
	for b in 0 ..< 20 {
		for &f in block { f = 0.5 } // steady, so that any step is a click
		if b == 10 { target = {48, 0} }
		delay_run(d, target, 48_000, block[:])
		for f in block { if b > 2 { testing.expect(t, abs(f[0] - last[0]) < 0.002 && abs(f[1] - last[1]) < 0.002) }; last = f }
	}
	block = {}
	block[0] = {1, 2}
	delay_run(d, target, 48_000, block[:])
	testing.expect(t, block[48][0] == 1 && block[0][1] == 2 && block[48][1] == 0)
}

@(test)
no_delay_leaves_samples_unaltered :: proc(t: ^testing.T) {
	d := new(Delay); defer free(d)
	d.fade = 1
	block: [BLOCK]dsp.Frame
	for &f, i in block { f = {f64(i) / 7, -f64(i) / 3} }
	before := block
	delay_run(d, {}, 48_000, block[:])
	testing.expect_value(t, block, before)
}
