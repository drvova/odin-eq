// Equalizer model, filter mathematics and preset text format.
// This package has no audio-device or UI dependencies.
package dsp

import "core:math"
import "core:math/cmplx"

// A memory bound rather than a design limit: every state, program and processor
// has a fixed size, so the audio thread never allocates.
MAX_BANDS :: 512

FREQ_MIN :: 20.0
FREQ_MAX :: 20_000.0
GAIN_MAX :: 24.0
Q_MIN    :: 0.1
Q_MAX    :: 20.0

Filter_Type :: enum { Peak, Low_Shelf, High_Shelf }
Channel     :: enum { Both, Left, Right, Mid, Side }

Band :: struct {
	type:    Filter_Type,
	channel: Channel,
	enabled: bool,
	freq:    f64, // Hz
	gain:    f64, // dB
	q:       f64,
	// Made by Auto-EQ, so the next fit replaces it instead of stacking on top.
	fitted:  bool,
	origin:  Origin, // what Auto-EQ made, to tell later edits by hand; zero unless fitted
	// Processor stage owned by this band. It stays fixed while other bands are
	// added or removed, so their filter memory is never handed to another band.
	slot:    int,
}

Origin :: struct {
	type:          Filter_Type,
	channel:       Channel,
	freq, gain, q: f64,
}

// Entries at and beyond `count` are always zeroed, which keeps `==` meaningful.
State :: struct {
	bands:       [MAX_BANDS]Band,
	count:       int,
	preamp:      f64, // dB; ignored while auto_preamp is set
	auto_preamp: bool,
	tilt:        f64,
	contrast:    f64,
	tilt_range:  Tilt_Range,
}

band_add :: proc(s: ^State, band: Band) -> (index: int, ok: bool) {
	if s.count == MAX_BANDS { return -1, false }
	used: [MAX_BANDS]bool
	for b in s.bands[:s.count] { used[b.slot] = true }

	b := band_clamped(band)
	for in_use, slot in used {
		if !in_use { b.slot = slot; break }
	}
	index = s.count
	s.bands[index] = b
	s.count += 1
	return index, true
}

band_remove :: proc(s: ^State, index: int) {
	copy(s.bands[index:s.count - 1], s.bands[index + 1:s.count])
	s.count -= 1
	s.bands[s.count] = {}
}

// Marks a band as Auto-EQ's own work, as it is now.
band_mark_fitted :: proc(b: ^Band) {
	b.fitted = true
	b.origin = {b.type, b.channel, b.freq, b.gain, b.q}
}

// Compares at the precision of the preset format, so saving is not an edit.
band_edited :: proc(b: Band) -> bool {
	o := b.origin
	return b.fitted && (!b.enabled || b.type != o.type || b.channel != o.channel ||
		abs(b.freq - o.freq) > 0.011 || abs(b.gain - o.gain) > 0.011 || abs(b.q - o.q) > 0.0011)
}

// Drops earlier Auto-EQ bands that a new fit on `channel` would double up on.
// Left and right, like mid and side, are independent and keep each other's.
//
// Edits made by hand stay, as bands of the user's own: the edited band plus the exact
// inverse of the original, which together are the change that was made.
fitted_remove :: proc(s: ^State, channel: Channel) {
	independent :: proc(a, b: Channel) -> bool {
		return (a == .Left && b == .Right) || (a == .Right && b == .Left) ||
		       (a == .Mid && b == .Side) || (a == .Side && b == .Mid)
	}
	for i := s.count - 1; i >= 0; i -= 1 {
		b := s.bands[i]
		if !b.fitted || independent(b.origin.channel, channel) { continue }
		band_remove(s, i)
		if !band_edited(b) { continue }
		o := b.origin
		if b.enabled {
			own := b
			own.fitted, own.origin = false, {}
			band_add(s, own)
		}
		band_add(s, {type = o.type, channel = o.channel, enabled = true, freq = o.freq, gain = -o.gain, q = o.q})
	}
}

band_clamped :: proc(band: Band) -> Band {
	b := band
	b.freq = clamp(b.freq, FREQ_MIN, FREQ_MAX)
	b.gain = clamp(b.gain, -GAIN_MAX, GAIN_MAX)
	b.q    = clamp(b.q, Q_MIN, Q_MAX)
	return b
}

// State-variable filter coefficients (Andrew Simper, Cytomic). The magnitude
// response equals the RBJ cookbook biquads used by Equalizer APO, but the filter
// memory stays valid while coefficients move, so bands can be dragged live.
Coeffs :: struct { g, k, m0, m1, m2: f64 }

coeffs_make :: proc(b: Band, sample_rate: f64) -> Coeffs {
	a := math.pow(10, b.gain / 40)
	g := math.tan(math.PI * b.freq / REFERENCE_RATE)
	c: Coeffs
	switch b.type {
	case .Peak:
		k := 1 / (b.q * a)
		c = {g, k, 1, k * (a * a - 1), 0}
	case .Low_Shelf:
		k := 1 / b.q
		c = {g / math.sqrt(a), k, 1, k * (a - 1), a * a - 1}
	case .High_Shelf:
		k := 1 / b.q
		c = {g * math.sqrt(a), k, a * a, k * (1 - a) * a, 1 - a * a}
	}
	if sample_rate != REFERENCE_RATE { c = coeffs_match(c, b.freq, sample_rate) }
	return c if b.enabled else coeffs_bypassed(c)
}

// Unity response at the same tuning, so a band can fade in or out in place.
coeffs_bypassed :: proc(c: Coeffs) -> Coeffs {
	return {c.g, c.k, 1, 0, 0}
}

coeffs_response_db :: proc(c: Coeffs, freq, sample_rate: f64) -> f64 {
	s := complex(0, math.tan(math.PI * min(freq, 0.4999 * sample_rate) / sample_rate) / c.g)
	h := complex(c.m0, 0) + (complex(c.m1, 0) * s + complex(c.m2, 0)) / (s * s + complex(c.k, 0) * s + 1)
	return 20 * math.log10(max(cmplx.abs(h), 1e-12))
}

// The four lanes are processed in two pairs: physical L/R, then decoded M/S.
// Both is a linked physical filter, never a second application in M/S.
affects :: proc(channel: Channel, side: int) -> bool {
	switch channel {
	case .Both:  return side == 0 || side == 1
	case .Left:  return side == 0
	case .Right: return side == 1
	case .Mid:   return side == 2
	case .Side:  return side == 3
	}
	unreachable()
}

STAGE_COUNT :: MAX_BANDS + 12

// Everything the audio thread needs, precomputed for one sample rate.
Program :: struct {
	stages: [4][STAGE_COUNT]Coeffs, // [lane][slot]; a zero value marks an unused slot
	slots:  int,                    // slots at and beyond this are unused
	gain:   f64,                    // linear preamp
	bypass: bool,
}

// One lane only (0 = left, 1 = right, 2 = mid, 3 = side), excluding the preamp.
program_response_db :: proc(p: ^Program, side: int, freq, sample_rate: f64) -> (db: f64) {
	for c in p.stages[side][:p.slots] {
		if c.g != 0 { db += coeffs_response_db(c, freq, sample_rate) }
	}
	return
}

// How much louder the program makes music, in dB, excluding the preamp. Assumes equal
// power in every octave, which music comes close to, and unrelated channels.
program_level_db :: proc(p: ^Program, sample_rate: f64) -> f64 {
	STEPS :: 128
	power: f64
	for i in 0 ..< STEPS {
		freq := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, (f64(i) + 0.5) / STEPS)
		gain: [4]f64
		for &g, side in gain { g = math.pow(10, program_response_db(p, side, freq, sample_rate) / 10) }
		power += (gain[0] + gain[1]) / 2 * (gain[2] + gain[3]) / 2 / STEPS
	}
	return 10 * math.log10(power)
}

// Compiles the state and reports the preamp actually applied, in dB.
// `impulse` is an optional convolution whose gain the automatic preamp must cover.
program_make :: proc(s: ^State, sample_rate: f64, impulse: ^Impulse = nil) -> (p: Program, preamp_db: f64) {
	add :: proc(p: ^Program, b: Band, sample_rate: f64) {
		if !b.enabled || b.gain == 0 { return }
		c := coeffs_make(b, sample_rate)
		p.slots = max(p.slots, b.slot + 1)
		for side in 0 ..< len(p.stages) {
			if affects(b.channel, side) { p.stages[side][b.slot] = c }
		}
	}
	for b in s.bands[:s.count] { add(&p, b, sample_rate) }

	// Shaping has its own permanent slots, even if the user bank is full.
	shape := shaping_bands(s)
	#assert(MAX_BANDS + len(shape) == STAGE_COUNT)
	for band, i in shape {
		if band.freq == 0 { continue }
		b := band
		b.channel = .Both
		b.slot = MAX_BANDS + i
		add(&p, b, sample_rate)
	}
	preamp_db = -peak_boost_db(s, &p, shape[:], sample_rate, impulse) if s.auto_preamp else s.preamp
	p.gain = math.pow(10, preamp_db / 20)
	return
}

// Bound the cascade at each frequency, not by summing peaks at unrelated
// frequencies. The M/S basis change preserves power after decoding.
@(private)
peak_boost_db :: proc(s: ^State, p: ^Program, shape: []Band, sample_rate: f64, impulse: ^Impulse) -> (peak: f64) {
	at :: proc(p: ^Program, freq, sample_rate: f64, impulse: ^Impulse) -> f64 {
		db: [4]f64
		for &v, side in db { v = program_response_db(p, side, freq, sample_rate) }
		if impulse != nil && impulse_loaded(impulse) {
			for side in 0 ..< 2 { db[side] += curve_at(impulse.peaks[side], freq) }
		}
		return max(db[0], db[1]) + max(db[2], db[3])
	}
	for i in 0 ..< IMPULSE_POINTS {
		f := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / (IMPULSE_POINTS - 1))
		peak = max(peak, at(p, f, sample_rate, impulse))
	}
	// Include band centres so narrow peaks cannot fall between grid points.
	for b in s.bands[:s.count] { peak = max(peak, at(p, b.freq, sample_rate, impulse)) }
	for b in shape {
		if b.freq != 0 { peak = max(peak, at(p, b.freq, sample_rate, impulse)) }
	}
	return
}
