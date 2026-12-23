package dsp

// Ears lose bass, and a little treble, as sound gets quieter. These filters give it back: they
// follow the difference between the equal-loudness contours of ISO 226, with 80 phon as the
// normal level, to within 1 dB.

QUIET_STAGES :: 5
QUIET_STEP   :: 10.0 // dB

// The boost always stays below what the volume takes away, so it cannot clip.
@(private="file", rodata)
QUIET_BANDS := [QUIET_STAGES]Band{
	{type = .Low_Shelf,  enabled = true, freq = 17.70,   q = 0.5},
	{type = .Low_Shelf,  enabled = true, freq = 74.70,   q = 0.5},
	{type = .Low_Shelf,  enabled = true, freq = 261.45,  q = 0.5},
	{type = .Peak,       enabled = true, freq = 2646.14, q = 0.43},
	{type = .High_Shelf, enabled = true, freq = 9839.13, q = 0.99},
}

// Their gains, for every QUIET_STEP below the normal level. The contours end at 20 phon.
@(private="file", rodata)
QUIET_GAINS := [7][QUIET_STAGES]f64{
	{},
	{1.94, 1.76, 2.81, -0.33, 1.60},
	{3.92, 3.55, 5.54, -0.68, 3.16},
	{5.99, 5.42, 8.11, -1.06, 4.65},
	{8.26, 7.41, 10.39, -1.52, 6.00},
	{11.05, 9.56, 12.14, -2.07, 7.06},
	{15.31, 11.78, 12.85, -2.81, 7.57},
}

// `below_db` is how far the volume is under the normal level. At or above it all filters are zero.
quiet_filters :: proc(below_db, sample_rate: f64) -> (filters: [QUIET_STAGES]Coeffs) {
	if below_db <= 0 { return }
	at := min(below_db / QUIET_STEP, len(QUIET_GAINS) - 1)
	step := min(int(at), len(QUIET_GAINS) - 2)
	for &c, i in filters {
		band := QUIET_BANDS[i]
		low, high := QUIET_GAINS[step][i], QUIET_GAINS[step + 1][i]
		band.gain = low + (high - low) * (at - f64(step))
		c = coeffs_make(band, sample_rate)
	}
	return
}
