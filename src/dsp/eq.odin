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

MAX_STEEPER :: 3  // 48 dB per octave
MAX_STEEP   :: 16 // bands with more than 12 dB per octave

// The last three have no gain. The passes cut 12 dB per octave or more, the notch one frequency.
Filter_Type :: enum { Peak, Low_Shelf, High_Shelf, High_Pass, Low_Pass, Notch }
Channel     :: enum { Both, Left, Right, Mid, Side }

Band :: struct {
	type:    Filter_Type,
	channel: Channel,
	enabled: bool,
	freq:    f64, // Hz
	gain:    f64, // dB
	q:       f64,
	is_dynamic: bool, // works only above the threshold, see dynamic.odin
	threshold:  f64, // dB
	steeper:    int, // of a high-pass or low-pass: how many times 12 dB per octave come on top of the first
	extra:      int, // which group of extra stages it then owns, from 1; like `slot`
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

has_gain :: proc(type: Filter_Type) -> bool { return type <= .High_Shelf }

can_steepen :: proc(type: Filter_Type) -> bool { return type == .High_Pass || type == .Low_Pass }

// Whether a band changes the sound.
band_works :: proc(b: Band) -> bool { return b.enabled && (b.gain != 0 || !has_gain(b.type)) }

band_add :: proc(s: ^State, band: Band) -> (index: int, ok: bool) {
	if s.count == MAX_BANDS { return -1, false }
	used: [MAX_BANDS]bool
	for b in s.bands[:s.count] { used[b.slot] = true }

	b := band_clamped(band)
	steeper := b.steeper
	b.steeper, b.extra = 0, 0
	if steeper > 0 && !band_steepen(s, &b, steeper) { return -1, false }
	for in_use, slot in used {
		if !in_use { b.slot = slot; break }
	}
	index = s.count
	s.bands[index] = b
	s.count += 1
	return index, true
}

// Gives a high-pass or low-pass, which may be one of `s`, the slope (steeper + 1) * 12 dB per octave.
// Fails when too many other bands are steep.
band_steepen :: proc(s: ^State, b: ^Band, steeper: int) -> bool {
	if steeper == 0 || b.extra > 0 {
		b.steeper = steeper
		if steeper == 0 { b.extra = 0 }
		return true
	}
	used: [MAX_STEEP + 1]bool
	for other in s.bands[:s.count] { used[other.extra] = true }
	for in_use, extra in used {
		if extra > 0 && !in_use { b.steeper, b.extra = steeper, extra; return true }
	}
	return false
}

// The filters of 12 dB per octave, `steeper` + 1 of them, that make up a band. Together they are a
// Butterworth filter, flat up to the corner, at a Q of 0.71; the band's Q raises or lowers the corner.
band_section :: proc(b: Band, index: int) -> Band {
	section := b
	if b.steeper > 0 {
		count := f64(b.steeper + 1)
		section.q = 0.5 / math.cos(math.PI * (2 * (count - f64(index)) - 1) / (4 * count))
		if index == 0 { section.q *= b.q * math.SQRT_TWO }
		section.slot = b.slot if index == 0 else EXTRA_STAGES + (b.extra - 1) * MAX_STEEPER + index - 1
	}
	return section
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
	return b.fitted && (!b.enabled || b.is_dynamic || b.type != o.type || b.channel != o.channel ||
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
	b.threshold = clamp(b.threshold, THRESHOLD_MIN, 0)
	b.is_dynamic &&= has_gain(b.type)
	b.steeper = clamp(b.steeper, 0, MAX_STEEPER) if can_steepen(b.type) else 0
	if b.steeper == 0 { b.extra = 0 }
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
	case .Low_Pass:
		c = {g, 1 / b.q, 0, 0, 1}
	case .High_Pass, .Notch:
		// Matching would fill in the frequencies they remove completely, so they are only tuned to
		// the rate. Up to 8 kHz they still stay within 2.5 dB.
		c.g, c.k = math.tan(math.PI * min(b.freq, 0.45 * sample_rate) / sample_rate), 1 / b.q
		c.m0, c.m1 = 1, -c.k
		if b.type == .High_Pass { c.m2 = -1 }
	}
	if sample_rate != REFERENCE_RATE && b.type != .High_Pass && b.type != .Notch { c = coeffs_match(c, b.freq, sample_rate) }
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

EXTRA_STAGES :: MAX_BANDS + 12 // after the bands and the shaping
STAGE_COUNT :: EXTRA_STAGES + MAX_STEEP * MAX_STEEPER

// Everything the audio thread needs, precomputed for one sample rate.
Program :: struct {
	stages: [4][STAGE_COUNT]Coeffs, // [lane][slot]; a zero value marks an unused slot
	slots:  int,                    // slots at and beyond this are unused
	dynamics: [MAX_BANDS]Dynamic,   // by slot; `stages` holds their full effect
	gain:   f64,                    // linear preamp
	bypass: bool,
	only_change: bool, // leave what the filters add or take away, without the music itself
}

// Which dynamic bands a response includes, at their full effect.
Dynamics :: enum { All, Boosts, None }

// One lane only (0 = left, 1 = right, 2 = mid, 3 = side), excluding the preamp.
program_response_db :: proc(p: ^Program, side: int, freq, sample_rate: f64, dynamics := Dynamics.All) -> (db: f64) {
	for c, slot in p.stages[side][:p.slots] {
		if c.g == 0 { continue }
		if dynamics != .All && slot < MAX_BANDS && p.dynamics[slot].on && (dynamics == .None || p.dynamics[slot].gain < 0) { continue }
		db += coeffs_response_db(c, freq, sample_rate)
	}
	return
}

// How much louder the program makes music, in dB, excluding the preamp. Assumes equal
// power in every octave, which music comes close to, and unrelated channels. Dynamic bands
// depend on the music, so they are left out.
program_level_db :: proc(p: ^Program, sample_rate: f64) -> f64 {
	STEPS :: 128
	power: f64
	for i in 0 ..< STEPS {
		freq := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, (f64(i) + 0.5) / STEPS)
		gain: [4]f64
		for &g, side in gain { g = math.pow(10, program_response_db(p, side, freq, sample_rate, .None) / 10) }
		power += (gain[0] + gain[1]) / 2 * (gain[2] + gain[3]) / 2 / STEPS
	}
	return 10 * math.log10(power)
}

// Compiles the state and reports the preamp actually applied, in dB.
// `impulse` is an optional convolution whose gain the automatic preamp must cover.
program_make :: proc(s: ^State, sample_rate: f64, impulse: ^Impulse = nil) -> (p: Program, preamp_db: f64) {
	add :: proc(p: ^Program, b: Band, sample_rate: f64) {
		if !band_works(b) { return }
		c := coeffs_make(b, sample_rate)
		p.slots = max(p.slots, b.slot + 1)
		if b.is_dynamic && has_gain(b.type) { p.dynamics[b.slot] = dynamic_make(b, sample_rate) }
		for side in 0 ..< len(p.stages) {
			if affects(b.channel, side) { p.stages[side][b.slot] = c }
		}
	}
	for b in s.bands[:s.count] { for i in 0 ..= b.steeper { add(&p, band_section(b, i), sample_rate) } }

	// Shaping has its own permanent slots, even if the user bank is full.
	shape := shaping_bands(s)
	#assert(MAX_BANDS + len(shape) == EXTRA_STAGES)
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
// frequencies. Dynamic cuts do not count, because a peak can come before they work. The M/S basis change preserves power after decoding.
@(private)
peak_boost_db :: proc(s: ^State, p: ^Program, shape: []Band, sample_rate: f64, impulse: ^Impulse) -> (peak: f64) {
	at :: proc(p: ^Program, freq, sample_rate: f64, impulse: ^Impulse) -> f64 {
		db: [4]f64
		for &v, side in db { v = program_response_db(p, side, freq, sample_rate, .Boosts) }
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
