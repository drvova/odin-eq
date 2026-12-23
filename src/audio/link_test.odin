package audio

import "core:math"
import "core:testing"

@(private="file")
FS :: 48_000.0

// Runs a sine through the link with the writer clock off by `ppm`, delivered in
// uneven bursts, and returns the residual after removing the best-fit sine.
@(private="file")
simulate :: proc(t: ^testing.T, ppm, freq: f64) -> (residual_db, level_db, final_fill: f64) {
	l := new(Link); defer free(l)
	link_init(l, FS, 0.030)
	SECONDS :: 30
	BLOCK   :: 480
	written, dry: int
	due: f64
	tail := make([dynamic][2]f64); defer delete(tail)
	for block in 0 ..< SECONDS * 100 {
		due += BLOCK * (1 + ppm / 1e6)
		if block % 3 != 1 { // deliver late every third period
			chunk: [BLOCK * 3]Sample_Pair
			n := int(due) - written
			for &f, i in chunk[:n] { f = f32(0.5 * math.sin(math.TAU * freq * f64(written + i) / FS)) }
			link_write(l, chunk[:n])
			written += n
		}
		out: [BLOCK][2]f64
		link_read(l, out[:])
		if block > 100 && !l.primed { dry += 1 }
		if block >= (SECONDS - 1) * 100 { append(&tail, ..out[:]) }
	}
	testing.expectf(t, dry == 0, "%v ppm: ran dry %d times", ppm, dry)
	testing.expectf(t, l.dropped == 0, "%v ppm: dropped %d frames", ppm, l.dropped)

	// Fit in short windows: the corrected rate makes the exact pitch differ slightly.
	worst: f64 = -300
	WINDOW :: 480
	for start := 0; start + WINDOW <= len(tail); start += WINDOW {
		w := math.TAU * freq * (1 + ppm / 1e6) / FS
		ss, sc, cc, xs, xc: f64
		for f, i in tail[start:][:WINDOW] {
			s, c := math.sin(w * f64(i)), math.cos(w * f64(i))
			ss += s * s; sc += s * c; cc += c * c; xs += f[0] * s; xc += f[0] * c
		}
		det := ss * cc - sc * sc
		a, b := (xs * cc - xc * sc) / det, (xc * ss - xs * sc) / det
		e: f64
		for f, i in tail[start:][:WINDOW] {
			d := f[0] - a * math.sin(w * f64(i)) - b * math.cos(w * f64(i))
			e += d * d
		}
		worst = max(worst, 10 * math.log10(e / WINDOW / 0.125 + 1e-30))
		level_db = 20 * math.log10(math.hypot(a, b) / 0.5)
	}
	return worst, level_db, l.fill - l.target
}

@(test)
clock_drift_is_absorbed :: proc(t: ^testing.T) {
	for ppm in ([]f64{-300, 0, 300}) {
		residual, level, _ := simulate(t, ppm, 1000)
		testing.expectf(t, residual < -70, "%v ppm: residual %v dB", ppm, residual)
		testing.expectf(t, abs(level) < 0.01, "%v ppm: level %v dB", ppm, level)
	}
}

@(test)
treble_survives_resampling :: proc(t: ^testing.T) {
	_, level, _ := simulate(t, 200, 19_000)
	testing.expectf(t, abs(level) < 0.05, "19 kHz level %v dB", level)
}

@(test)
silence_then_resume :: proc(t: ^testing.T) {
	l := new(Link); defer free(l)
	link_init(l, FS, 0.030)
	ones: [480]Sample_Pair
	for &f in ones { f = 1 }
	out: [480][2]f64
	link_read(l, out[:])
	testing.expect_value(t, out[479], [2]f64{0, 0})
	for _ in 0 ..< 10 { link_write(l, ones[:]); link_read(l, out[:]) }
	testing.expectf(t, abs(out[479][0] - 1) < 1e-6, "playing: %v", out[479][0])
	for _ in 0 ..< 20 { link_read(l, out[:]) }
	testing.expect_value(t, out[479], [2]f64{0, 0})
	for _ in 0 ..< 10 { link_write(l, ones[:]); link_read(l, out[:]) }
	testing.expectf(t, abs(out[479][0] - 1) < 1e-6, "resumed: %v", out[479][0])
}

@(test)
stalled_reader_recovers_latency :: proc(t: ^testing.T) {
	l := new(Link); defer free(l)
	link_init(l, FS, 0.030)
	block: [480]Sample_Pair
	out: [480][2]f64
	for _ in 0 ..< 10 { link_write(l, block[:]); link_read(l, out[:]) }
	for _ in 0 ..< 200 { link_write(l, block[:]) }
	testing.expect(t, l.dropped > 0)
	link_read(l, out[:])
	backlog := f64(l.write_pos - l.read_pos)
	testing.expectf(t, backlog <= l.target, "backlog %v, target %v", backlog, l.target)
}
