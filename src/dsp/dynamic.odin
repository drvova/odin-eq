package dsp

import "core:math"

// A dynamic band works only while the music is loud in its own range: above the threshold it
// changes the level by half of what is over, until it reaches the band's gain.
//
// The filter is mixed from its full and its flat form. Both share tuning and damping, so the
// gain at the centre is exact and the mix can move at any speed without side effects.

THRESHOLD_MIN     :: -80.0 // dB; a full-scale sine reads 0
THRESHOLD_DEFAULT :: -30.0

@(private="file") AVERAGE_SECONDS :: 0.010
@(private="file") RELEASE_SECONDS :: 0.150
@(private="file") SILENCE         :: 1e-12 // power

Dynamic :: struct {
	on:        bool,
	type:      Filter_Type,
	channel:   Channel,
	threshold: f64,
	gain:      f64,
	g, k:      f64, // of the filter that listens
}

@(private)
Detector :: struct {
	using band: Dynamic,
	full:       [4]Coeffs, // by lane, zero where the band does not work
	ic1, ic2:   Frame,
	average:    Frame, // power
	held:       f64, // power, rises at once and falls slowly
	share:      f64, // of the full filter
}

@(private)
dynamic_make :: proc(b: Band, sample_rate: f64) -> Dynamic {
	return {
		on = true, type = b.type, channel = b.channel, threshold = b.threshold, gain = b.gain,
		g = math.tan(math.PI * min(b.freq, 0.45 * sample_rate) / sample_rate),
		k = 1 / b.q if b.type == .Peak else math.SQRT_TWO,
	}
}

// `share` 0 is flat and 1 the filter itself.
coeffs_share :: proc(c: Coeffs, share: f64) -> Coeffs {
	return {c.g, c.k, 1 + (c.m0 - 1) * share, c.m1 * share, c.m2 * share}
}

dynamic_share :: proc(d: Dynamic, level_db: f64) -> f64 {
	reached := clamp((level_db - d.threshold) / 2, 0, abs(d.gain))
	return (math.pow(10, math.sign(d.gain) * reached / 20) - 1) / (math.pow(10, d.gain / 20) - 1)
}

// What a dynamic band hears now, in dB, and how much of its filter works.
processor_dynamic :: proc(p: ^Processor, slot: int) -> (level_db, share: f64) {
	d := &p.detectors[slot]
	return 10 * math.log10(max(d.held, SILENCE)), d.share
}

// Listens to the sound before the EQ, so that no other band shifts the threshold. A linked band
// follows the louder side and treats both alike, which keeps the stereo image in place.
@(private)
detector_run :: proc(d: ^Detector, block: []Frame, sample_rate: f64) {
	average := 1 - math.exp(-1 / (AVERAGE_SECONDS * sample_rate))
	a1 := 1 / (1 + d.g * (d.g + d.k))
	for frame in block {
		v0 := frame
		if d.channel == .Mid || d.channel == .Side { v0 = {(frame[0] + frame[1]) * 0.5, (frame[0] - frame[1]) * 0.5} }
		v1 := (d.ic1 + (v0 - d.ic2) * d.g) * a1
		v2 := d.ic2 + v1 * d.g
		d.ic1, d.ic2 = 2 * v1 - d.ic1, 2 * v2 - d.ic2
		heard: Frame
		switch d.type {
		case .Peak:       heard = v1 * d.k
		case .Low_Shelf:  heard = v2
		case .High_Shelf: heard = v0 - v1 * d.k - v2
		case .High_Pass, .Low_Pass, .Notch: unreachable() // never dynamic
		}
		d.average += (2 * heard * heard - d.average) * average
	}
	power: f64
	switch d.channel {
	case .Both:         power = max(d.average[0], d.average[1])
	case .Left, .Mid:   power = d.average[0]
	case .Right, .Side: power = d.average[1]
	}
	d.held = max(power, d.held * math.exp(-f64(len(block)) / (RELEASE_SECONDS * sample_rate)), SILENCE)
	d.share = dynamic_share(d, 10 * math.log10(d.held))
}
