package audio

import "core:math"
import "core:sync"

import "../dsp"

// Loudness as broadcasters measure it: ITU-R BS.1770 with the gates of EBU R 128, the range
// of EBU Tech 3342 and the true peak between samples.

@(private="file") STEPS_PER_SECOND :: 10
@(private="file") GATE_STEPS  :: 4  // 400 ms, overlapping by three quarters
@(private="file") SHORT_STEPS :: 30 // 3 s

@(private="file") FLOOR :: -70.0 // LUFS; anything quieter never counts
@(private="file") BINS_PER_LU :: 10
@(private="file") BINS :: 90 * BINS_PER_LU // from FLOOR up; louder ones share the last

@(private="file") PEAK_POINTS :: 4 // per sample

NO_LOUDNESS :: math.NEG_INF_F64

// Each is NO_LOUDNESS until enough music has played.
Loudness_Reading :: struct {
	short, integrated: f64, // LUFS, over the last 3 s and since the reset
	range:             f64, // LU between the quiet and the loud parts
	peak:              f64, // dBTP, the highest since the reset
}

@(private="file")
Biquad :: struct { b: [3]f64, a: [2]f64, s: [2]dsp.Frame }

@(private)
Loudness :: struct {
	weighting: [2]Biquad, // a shelf for the head, then a high-pass
	step_size: int, // frames
	count:     int, // frames in the current step
	sum:       f64,
	energy:    f64, // weighted, the mean of the last block
	steps:     [SHORT_STEPS]f64, // mean energy of the latest ones, a ring
	total:     int, // steps so far
	// How many windows had each loudness, so that hours of music need no more memory.
	gated:     [BINS]struct { count: int, energy: f64 },
	ranged:    [BINS]int,
	between:   [PEAK_POINTS - 1][2 * REACH]f64,
	past:      [2 * REACH - 1]dsp.Frame,
	peak:      f64, // linear
	fresh:     bool, // `past` is from before the reset
	shown:     [4]u32, // atomic f32 bits, in the order of Loudness_Reading
	reset:     bool, // atomic
}

@(private)
loudness_init :: proc(l: ^Loudness, rate: f64) {
	l^ = {}
	l.step_size = int(math.round(rate / STEPS_PER_SECOND))
	// The filters of BS.1770, whose table is for 48 kHz only, at any rate.
	{
		k, q := math.tan(math.PI * 1681.974450955533 / rate), 0.7071752369554196
		high := math.pow(10, 3.999843853973347 / 20)
		band := math.pow(high, 0.4996667741545416)
		a0 := 1 + k / q + k * k
		l.weighting[0].b = {(high + band * k / q + k * k) / a0, 2 * (k * k - high) / a0, (high - band * k / q + k * k) / a0}
		l.weighting[0].a = {2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0}
	}
	{
		k, q := math.tan(math.PI * 38.13547087602444 / rate), 0.5003270373238773
		a0 := 1 + k / q + k * k
		l.weighting[1].b = {1, -2, 1}
		l.weighting[1].a = {2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0}
	}
	for &taps, p in l.between { between_taps(&taps, f64(p + 1) / PEAK_POINTS) }
	loudness_clear(l)
}

// Starts a new measurement. The filters go on, because the music does.
@(private="file")
loudness_clear :: proc(l: ^Loudness) {
	l.count, l.sum, l.total, l.peak = 0, 0, 0, 0
	l.fresh = true
	l.gated, l.ranged = {}, {}
	for &bits in l.shown { sync.atomic_store(&bits, transmute(u32)f32(NO_LOUDNESS)) }
}

@(private)
loudness_run :: proc(l: ^Loudness, block: []dsp.Frame) {
	if sync.atomic_exchange(&l.reset, false) { loudness_clear(l) }
	measure_peak(l, block)
	l.energy = 0
	for frame in block {
		x := frame
		for &f in l.weighting {
			y := f.b[0] * x + f.s[0]
			f.s[0] = f.b[1] * x - f.a[0] * y + f.s[1]
			f.s[1] = f.b[2] * x - f.a[1] * y
			x = y
		}
		energy := x[0] * x[0] + x[1] * x[1]
		l.sum += energy
		l.energy += energy / f64(len(block))
		l.count += 1
		if l.count == l.step_size { finish_step(l) }
	}
}

@(private="file")
finish_step :: proc(l: ^Loudness) {
	l.steps[l.total % SHORT_STEPS] = l.sum / f64(l.count)
	l.total += 1
	l.count, l.sum = 0, 0
	if l.total >= GATE_STEPS {
		energy := recent(l, GATE_STEPS)
		if i, ok := bin(level(energy)); ok { l.gated[i].count += 1; l.gated[i].energy += energy }
	}
	short := NO_LOUDNESS
	if l.total >= SHORT_STEPS {
		short = level(recent(l, SHORT_STEPS))
		if i, ok := bin(short); ok { l.ranged[i] += 1 }
	}
	reading := [4]f64{short, integrated(l), range(l), 20 * math.log10(l.peak) if l.peak > 0 else NO_LOUDNESS}
	for v, i in reading { sync.atomic_store(&l.shown[i], transmute(u32)f32(v)) }
}

@(private)
level :: proc(energy: f64) -> f64 { return -0.691 + 10 * math.log10(energy) if energy > 0 else NO_LOUDNESS }

@(private="file")
recent :: proc(l: ^Loudness, steps: int) -> (energy: f64) {
	for i in 1 ..= steps { energy += l.steps[(l.total - i) % SHORT_STEPS] }
	return energy / f64(steps)
}

@(private="file")
bin :: proc(lufs: f64) -> (index: int, ok: bool) {
	if lufs < FLOOR { return 0, false }
	return min(int((lufs - FLOOR) * BINS_PER_LU), BINS - 1), true
}

// The mean of everything less than 10 LU below the mean of everything above the floor.
@(private="file")
integrated :: proc(l: ^Loudness) -> f64 {
	mean :: proc(l: ^Loudness, from: int) -> f64 {
		energy, count := 0.0, 0
		for b in l.gated[from:] { energy += b.energy; count += b.count }
		return level(energy / f64(count)) if count > 0 else NO_LOUDNESS
	}
	from, ok := bin(mean(l, 0) - 10)
	return mean(l, from if ok else 0)
}

// From the 10th to the 95th percentile of what is less than 20 LU below the mean.
@(private="file")
range :: proc(l: ^Loudness) -> f64 {
	energy, count := 0.0, 0
	for n, i in l.ranged {
		energy += f64(n) * math.pow(10, (FLOOR + (f64(i) + 0.5) / BINS_PER_LU) / 10)
		count += n
	}
	if count == 0 { return NO_LOUDNESS }
	from, ok := bin(10 * math.log10(energy / f64(count)) - 20)
	if !ok { from = 0 }
	count = 0
	for n in l.ranged[from:] { count += n }
	at :: proc(bins: []int, rank: int) -> int {
		passed := 0
		for n, i in bins { passed += n; if passed > rank { return i } }
		return len(bins) - 1
	}
	low, high := at(l.ranged[from:], int(math.round(f64(count - 1) * 0.10))), at(l.ranged[from:], int(math.round(f64(count - 1) * 0.95)))
	return f64(high - low) / BINS_PER_LU
}

@(private="file")
measure_peak :: proc(l: ^Loudness, block: []dsp.Frame) {
	assert(len(block) >= len(l.past) && len(block) <= BLOCK)
	buffer: [2 * REACH - 1 + BLOCK]dsp.Frame
	copy(buffer[:], l.past[:])
	copy(buffer[len(l.past):], block)
	copy(l.past[:], block[len(block) - len(l.past):])
	for f, start in block {
		l.peak = max(l.peak, abs(f[0]), abs(f[1]))
		if l.fresh && start < len(l.past) { continue }
		window := buffer[start:][:2 * REACH]
		for &taps in l.between {
			value: dsp.Frame
			for tap, i in taps { value += tap * window[i] }
			l.peak = max(l.peak, abs(value[0]), abs(value[1]))
		}
	}
	l.fresh = false
}
