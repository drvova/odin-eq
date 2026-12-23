package dsp

import "core:math"

Tilt_Range :: enum { Full, Broad, Mid }
TILT_PIVOT   :: 633.0
TILT_MAX     :: 3.0
CONTRAST_MAX :: 12.0

// One complementary pair per octave. The half-octave offsets place the pivot
// between the first pair, so a positive tilt cuts bass and lifts treble.
// A fixed position per shelf keeps its smoothing history across range changes.
shaping_bands :: proc(s: ^State) -> (bands: [12]Band) {
	shelf :: proc(kind: Filter_Type, freq, gain: f64) -> Band {
		return {type = kind, enabled = true, freq = freq, gain = gain, q = 0.5}
	}
	if s.tilt != 0 {
		octaves := [Tilt_Range]int{.Full = 5, .Broad = 3, .Mid = 2}
		for i in 0 ..< octaves[s.tilt_range] {
			ratio := math.sqrt(2.0) * f64(int(1) << u32(i))
			bands[2 * i]     = shelf(.Low_Shelf, TILT_PIVOT / ratio, -s.tilt)
			bands[2 * i + 1] = shelf(.High_Shelf, TILT_PIVOT * ratio, s.tilt)
		}
	}
	if s.contrast != 0 {
		bands[10] = shelf(.Low_Shelf, 160, s.contrast)
		bands[11] = shelf(.High_Shelf, 2500, s.contrast)
	}
	return
}
