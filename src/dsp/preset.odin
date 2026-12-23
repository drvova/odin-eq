package dsp

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

@(private) ENCODE_MS :: "Copy: L=0.5*L+0.5*R R=0.5*L+-0.5*R"
@(private) DECODE_MS :: "Copy: L=L+R R=L+-1*R"
@(private) SHAPE_TAG :: "# Odin EQ shape: "
@(private) FITTED_TAG :: "# Odin EQ auto" // the next filter is Auto-EQ's; its Origin follows

// Reads the Equalizer APO / AutoEq parametric text format. Lines that look like
// settings but are not supported are counted in `skipped`, so the caller can tell
// the user that the result differs from the file.
preset_parse :: proc(text: string) -> (s: State, skipped: int) {
	channel   := Channel.Both
	mid_side  := false
	supported := true // false while inside a "Channel:" section we cannot represent
	fitted    := false
	origin: Origin
	it := strings.trim_prefix(text, "\ufeff")
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, SHAPE_TAG) && channel == .Both && supported && !mid_side {
			read_shape(&s, line[len(SHAPE_TAG):], &it)
			continue
		}
		if strings.has_prefix(line, FITTED_TAG) {
			origin, fitted = read_origin(line[len(FITTED_TAG):])
			continue
		}
		if line == "" || line[0] == '#' { continue }
		if line == ENCODE_MS || line == DECODE_MS {
			if mid_side == (line == ENCODE_MS) { skipped += 1 }
			mid_side = line == ENCODE_MS
			channel, supported = .Both, !mid_side
			continue
		}
		colon := strings.index_byte(line, ':')
		if colon < 0 { skipped += 1; continue }
		key   := strings.trim_space(line[:colon])
		value := strings.trim_space(line[colon + 1:])

		switch {
		case strings.equal_fold(key, "Preamp"):
			number := value
			first, _ := strings.fields_iterator(&number)
			if db, ok := parse_number(first); ok { s.preamp = clamp(db, -60, GAIN_MAX) } else { skipped += 1 }
		case strings.equal_fold(key, "Channel"):
			channel, supported = parse_channel(value)
			if mid_side {
				#partial switch channel {
				case .Left:  channel = .Mid
				case .Right: channel = .Side
				case:        supported = false
				}
			}
			if !supported { skipped += 1 }
		case len(key) >= 6 && strings.equal_fold(key[:6], "Filter"):
			band, ok := parse_filter(value)
			if ok && supported {
				band.channel = channel
				if fitted { band.fitted, band.origin = true, origin }
				_, ok = band_add(&s, band)
			}
			fitted = false
			if !ok || !supported { skipped += 1 }
		case:
			skipped += 1
		}
	}
	if mid_side { skipped += 1 }
	return
}

preset_format :: proc(s: ^State, applied_preamp_db: f64, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "Preamp: %.2f dB\n", applied_preamp_db)
	if s.tilt != 0 || s.contrast != 0 || s.tilt_range != .Full {
		fmt.sbprintf(&b, "%s%.2f %.2f %d\n", SHAPE_TAG, s.tilt, s.contrast, int(s.tilt_range))
		for band in shaping_bands(s) {
			if band.enabled { fmt.sbprintf(&b, "%s\n", filter_line(band, 0)) }
		}
	}

	// Interleaved L/R and M/S filters don't commute. Export in processing order,
	// using APO's simultaneous channel assignments to encode and decode M/S.
	channel := Channel.Both
	n := 0
	for ms in ([2]bool{false, true}) {
		in_matrix := false
		for band in s.bands[:s.count] {
			if ms != (band.channel == .Mid || band.channel == .Side) { continue }
			if ms && !in_matrix {
				fmt.sbprintf(&b, "Channel: all\n%s\n", ENCODE_MS)
				in_matrix = true
			}
			if band.channel != channel {
				channel = band.channel
				names := [Channel]string{.Both = "all", .Left = "L", .Right = "R", .Mid = "L", .Side = "R"}
				fmt.sbprintf(&b, "Channel: %s\n", names[channel])
			}
			n += 1
			if o := band.origin; band.fitted {
				fmt.sbprintf(&b, "%s %d %d %.2f %.2f %.3f\n", FITTED_TAG, int(o.type), int(o.channel), o.freq, o.gain, o.q)
			}
			fmt.sbprintf(&b, "%s\n", filter_line(band, n))
		}
		if in_matrix { fmt.sbprintf(&b, "%s\nChannel: all\n", DECODE_MS) }
	}
	return strings.to_string(b)
}

@(private)
filter_line :: proc(band: Band, n: int) -> string {
	names := [Filter_Type]string{.Peak = "PK", .Low_Shelf = "LSC", .High_Shelf = "HSC"}
	key := fmt.tprintf("Filter %d", n) if n > 0 else "Filter"
	return fmt.tprintf("%s: %s %s Fc %.2f Hz Gain %.2f dB Q %.3f",
		key, "ON" if band.enabled else "OFF", names[band.type], band.freq, band.gain, band.q)
}

// Restore the knobs only if every exported shelf still matches. If someone
// edited the file elsewhere, their filters take precedence over our comment.
@(private)
read_shape :: proc(s: ^State, params: string, remaining: ^string) {
	it := params
	values: [3]f64
	for &v in values {
		token, token_ok := strings.fields_iterator(&it)
		if !token_ok { return }
		parsed, ok := parse_number(token)
		if !ok { return }
		v = parsed
	}
	if abs(values[0]) > TILT_MAX || abs(values[1]) > CONTRAST_MAX ||
	   values[2] < 0 || values[2] >= len(Tilt_Range) || values[2] != math.floor(values[2]) { return }
	shape := State{tilt = values[0], contrast = values[1], tilt_range = Tilt_Range(int(values[2]))}
	lines := remaining^
	for b in shaping_bands(&shape) {
		if !b.enabled { continue }
		line, ok := strings.split_lines_iterator(&lines)
		if !ok || line != filter_line(b, 0) { return }
	}
	s.tilt, s.contrast, s.tilt_range = shape.tilt, shape.contrast, shape.tilt_range
	remaining^ = lines
}

@(private)
read_origin :: proc(params: string) -> (o: Origin, ok: bool) {
	it := params
	v: [5]f64
	for &value in v {
		token := strings.fields_iterator(&it) or_return
		value = parse_number(token) or_return
	}
	type, channel := int(v[0]), int(v[1])
	if type < 0 || type >= len(Filter_Type) || channel < 0 || channel >= len(Channel) { return }
	if v[2] < FREQ_MIN || v[2] > FREQ_MAX || abs(v[3]) > GAIN_MAX || v[4] < Q_MIN || v[4] > Q_MAX { return }
	return {Filter_Type(type), Channel(channel), v[2], v[3], v[4]}, true
}

@(private)
parse_number :: proc(s: string) -> (f64, bool) {
	v, ok := strconv.parse_f64(s)
	return v, ok && !math.is_nan(v) && !math.is_inf(v)
}

@(private)
parse_channel :: proc(value: string) -> (Channel, bool) {
	left, right: bool
	it := value
	for name in strings.fields_iterator(&it) {
		switch {
		case strings.equal_fold(name, "all"): left, right = true, true
		case strings.equal_fold(name, "L"):   left = true
		case strings.equal_fold(name, "R"):   right = true
		case:                                 return .Both, false
		}
	}
	switch {
	case left && right: return .Both, true
	case left:          return .Left, true
	case right:         return .Right, true
	}
	return .Both, false
}

// Example: "ON PK Fc 105 Hz Gain -3.5 dB Q 0.70"
@(private)
parse_filter :: proc(value: string) -> (band: Band, ok: bool) {
	it := value
	state := strings.fields_iterator(&it) or_return
	band.enabled = strings.equal_fold(state, "ON")
	if !band.enabled && !strings.equal_fold(state, "OFF") { return }

	type := strings.fields_iterator(&it) or_return
	switch strings.to_upper(type, context.temp_allocator) {
	case "PK", "PEQ":       band.type = .Peak
	case "LSC", "LSQ", "LS": band.type = .Low_Shelf
	case "HSC", "HSQ", "HS": band.type = .High_Shelf
	case: return
	}

	// Q is mandatory: without it Equalizer APO switches to other shelf definitions.
	has_freq, has_gain, has_q: bool
	for word in strings.fields_iterator(&it) {
		target: ^f64
		seen:   ^bool
		switch {
		case strings.equal_fold(word, "Fc"):   target, seen = &band.freq, &has_freq
		case strings.equal_fold(word, "Gain"): target, seen = &band.gain, &has_gain
		case strings.equal_fold(word, "Q"):    target, seen = &band.q, &has_q
		case strings.equal_fold(word, "Hz"), strings.equal_fold(word, "dB"): continue
		case: return
		}
		number := strings.fields_iterator(&it) or_return
		target^ = parse_number(number) or_return
		seen^ = true
	}
	return band, has_freq && has_gain && has_q && band.freq > 0 && band.q > 0
}
