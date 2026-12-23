package dsp

import "core:encoding/endian"
import "core:math"

IMPULSE_POINTS :: 512
IMPULSE_MAX_SECONDS :: 20

// A convolution impulse response and its magnitude response for display.
Impulse :: struct {
	sample_rate: f64,
	samples:     [2][]f64, // the same slice twice for a mono file
	curves:      [2]Curve, // power average around each point
	peaks:       [2]Curve, // largest bin around each point; bounds the headroom
}

impulse_destroy :: proc(m: ^Impulse) {
	if raw_data(m.samples[1]) != raw_data(m.samples[0]) { delete(m.samples[1]) }
	delete(m.samples[0])
	for side in 0 ..< 2 {
		delete(m.curves[side])
		delete(m.peaks[side])
	}
	m^ = {}
}

impulse_loaded :: proc(m: ^Impulse) -> bool { return m.samples[0] != nil }

// Reads a mono or stereo WAV file: 16, 24 or 32-bit PCM, or 32 or 64-bit float.
impulse_parse :: proc(data: []byte) -> (m: Impulse, error: string) {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WAVE" { return {}, "is not a WAV file" }
	format, channels, depth: int
	audio: []byte
	for at := 12; at + 8 <= len(data); {
		id := string(data[at:][:4])
		size := int(endian.unchecked_get_u32le(data[at + 4:]))
		body := data[at + 8:][:min(size, len(data) - at - 8)]
		switch id {
		case "fmt ":
			if len(body) < 16 { return {}, "has a damaged header" }
			format = int(endian.unchecked_get_u16le(body))
			channels = int(endian.unchecked_get_u16le(body[2:]))
			m.sample_rate = f64(endian.unchecked_get_u32le(body[4:]))
			depth = int(endian.unchecked_get_u16le(body[14:]))
			if format == 0xFFFE && len(body) >= 26 { format = int(endian.unchecked_get_u16le(body[24:])) }
		case "data":
			audio = body
		}
		at += 8 + size + size & 1
	}
	is_float := format == 3 && (depth == 32 || depth == 64)
	is_pcm := format == 1 && (depth == 16 || depth == 24 || depth == 32)
	if !is_float && !is_pcm { return {}, "uses an unsupported WAV encoding" }
	if channels != 1 && channels != 2 { return {}, "must be mono or stereo" }
	if m.sample_rate < 8000 || m.sample_rate > 768_000 { return {}, "has an unsupported sample rate" }
	bytes := depth / 8
	count := len(audio) / (bytes * channels)
	if count == 0 { return {}, "contains no audio" }
	if f64(count) > IMPULSE_MAX_SECONDS * m.sample_rate { return {}, "is too long to be an impulse response" }

	for channel in 0 ..< channels {
		samples := make([]f64, count)
		for &s, i in samples {
			b := audio[(i * channels + channel) * bytes:][:bytes]
			switch {
			case is_float && depth == 32: s = f64(transmute(f32)endian.unchecked_get_u32le(b))
			case is_float:                s = transmute(f64)endian.unchecked_get_u64le(b)
			case depth == 16:             s = f64(i16(endian.unchecked_get_u16le(b))) / (1 << 15)
			case depth == 24:             s = f64(i32(u32(b[0]) << 8 | u32(b[1]) << 16 | u32(b[2]) << 24)) / (1 << 31)
			case:                         s = f64(i32(endian.unchecked_get_u32le(b))) / (1 << 31)
			}
			if math.is_nan(s) || math.is_inf(s) { s = 0 }
		}
		m.samples[channel] = samples
	}
	if channels == 1 { m.samples[1] = m.samples[0] }
	impulse_analyze(&m)
	return m, ""
}

// Taps converted to another sample rate, preserving the frequency response. The
// result is delayed by about a millisecond: interpolation spreads the usually abrupt
// first sample to both sides, and cutting off the earlier side would dull the treble.
impulse_resampled :: proc(samples: []f64, from, to: f64, allocator := context.allocator) -> []f64 {
	if from == to {
		out := make([]f64, len(samples), allocator)
		copy(out, samples)
		return out
	}
	WIDTH :: 64.0 // sinc zero crossings on each side
	BETA  :: 12.0
	ratio := from / to
	cutoff := min(1, 1 / ratio)
	reach := WIDTH / cutoff
	lead := int(math.ceil(reach / ratio))
	out := make([]f64, int(math.ceil(f64(len(samples)) / ratio)) + 2 * lead, allocator)
	window_norm := 1 / bessel_i0(BETA)
	for &y, n in out {
		center := f64(n - lead) * ratio
		for k in max(0, int(math.ceil(center - reach))) ..= min(len(samples) - 1, int(center + reach)) {
			d := f64(k) - center
			u := d / reach
			t := math.PI * cutoff * d
			sinc := 1 if abs(t) < 1e-12 else math.sin(t) / t
			y += samples[k] * sinc * bessel_i0(BETA * math.sqrt(max(0, 1 - u * u))) * window_norm
		}
		y *= cutoff * ratio
	}
	return out
}

// Encodes a stereo WAV file, 32-bit float, which every common convolver reads.
impulse_format :: proc(samples: [2][]f64, sample_rate: int, allocator := context.allocator) -> []byte {
	count := len(samples[0])
	assert(len(samples[1]) == count)
	out := make([]byte, WAV_HEADER + count * 8, allocator)
	header := wav_header(sample_rate, count)
	copy(out, header[:])
	for i in 0 ..< count {
		for side in 0 ..< 2 {
			endian.unchecked_put_u32le(out[WAV_HEADER + i * 8 + side * 4:], transmute(u32)f32(samples[side][i]))
		}
	}
	return out
}

WAV_HEADER :: 58 // RIFF, an 18-byte "fmt " and the "fact" chunk required for float

// The start of a stereo WAV file with `count` frames of 32-bit float.
wav_header :: proc(sample_rate, count: int) -> (header: [WAV_HEADER]byte) {
	size := count * 8
	out := header[:]
	u16le :: proc(b: []byte, v: int) { endian.unchecked_put_u16le(b, u16(v)) }
	u32le :: proc(b: []byte, v: int) { endian.unchecked_put_u32le(b, u32(v)) }
	copy(out, "RIFF"); u32le(out[4:], WAV_HEADER - 8 + size)
	copy(out[8:], "WAVEfmt "); u32le(out[16:], 18)
	u16le(out[20:], 3) // IEEE float
	u16le(out[22:], 2)
	u32le(out[24:], sample_rate)
	u32le(out[28:], sample_rate * 8)
	u16le(out[32:], 8)
	u16le(out[34:], 32)
	copy(out[38:], "fact"); u32le(out[42:], 4); u32le(out[46:], count)
	copy(out[50:], "data"); u32le(out[54:], size)
	return
}

@(private)
impulse_analyze :: proc(m: ^Impulse) {
	size := 32_768 // bins narrower than the lowest display point
	for size < len(m.samples[0]) { size *= 2 }
	f := fft_make(size)
	defer fft_destroy(&f)
	re, im := make([]f64, size), make([]f64, size)
	defer { delete(re); delete(im) }

	for side in 0 ..< 2 {
		for i in 0 ..< size { re[i] = 0; im[i] = 0 }
		copy(re, m.samples[side])
		fft_run(&f, re, im)
		m.curves[side] = make(Curve, IMPULSE_POINTS)
		m.peaks[side] = make(Curve, IMPULSE_POINTS)
		half_step := math.pow(FREQ_MAX / FREQ_MIN, 0.5 / f64(IMPULSE_POINTS - 1))
		for i in 0 ..< IMPULSE_POINTS {
			freq := FREQ_MIN * math.pow(FREQ_MAX / FREQ_MIN, f64(i) / (IMPULSE_POINTS - 1))
			lo := clamp(int(freq / half_step / m.sample_rate * f64(size)), 0, size / 2)
			hi := clamp(int(math.ceil(freq * half_step / m.sample_rate * f64(size))), lo, size / 2)
			total, peak: f64
			for bin in lo ..= hi {
				power := re[bin] * re[bin] + im[bin] * im[bin]
				total += power
				peak = max(peak, power)
			}
			m.curves[side][i] = {freq, 10 * math.log10(max(total / f64(hi - lo + 1), 1e-20))}
			m.peaks[side][i] = {freq, 10 * math.log10(max(peak, 1e-20))}
		}
	}
}
