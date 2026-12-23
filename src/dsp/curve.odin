package dsp

import "core:math"
import "core:slice"
import "core:strings"

Point :: struct { freq, db: f64 }

// A measured or target frequency response, sorted by frequency and shifted so its
// midrange averages 0 dB.
Curve :: []Point

// Accepts rows of "frequency, level[, ...]" separated by comma, semicolon or
// whitespace, with a decimal point or comma. Rows that do not start with two numbers
// (headers, comments) are ignored. Fails when fewer than two usable rows remain.
curve_parse :: proc(text: string, allocator := context.allocator) -> (curve: Curve, ok: bool) {
	curve = curve_read(text, allocator) or_return
	curve_shift(curve, -curve_level(curve))
	return curve, true
}

// Left and right measurements of one headphone. Both move by the same amount, so a
// level difference between the channels survives.
curve_parse_pair :: proc(left, right: string, allocator := context.allocator) -> (pair: [2]Curve, ok: bool) {
	pair[0] = curve_read(left, allocator) or_return
	pair[1], ok = curve_read(right, allocator)
	if !ok {
		delete(pair[0], allocator)
		return {}, false
	}
	shift := -(curve_level(pair[0]) + curve_level(pair[1])) / 2
	for curve in pair { curve_shift(curve, shift) }
	return pair, true
}

// The lower and upper edge of a preferred range, from rows of "frequency, level, level".
// Both move by the same amount, so that their middle averages 0 dB over the midrange.
curve_parse_bounds :: proc(text: string, allocator := context.allocator) -> (bounds: [2]Curve, ok: bool) {
	bounds[0] = curve_read(text, allocator) or_return
	bounds[1], ok = curve_read(text, allocator, column = 2)
	if !ok {
		delete(bounds[0], allocator)
		return {}, false
	}
	levels := [2]f64{curve_level(bounds[0]), curve_level(bounds[1])}
	for curve in bounds { curve_shift(curve, -(levels[0] + levels[1]) / 2) }
	if levels[0] > levels[1] { bounds[0], bounds[1] = bounds[1], bounds[0] }
	return bounds, true
}

@(private="file")
curve_read :: proc(text: string, allocator := context.allocator, column := 1) -> (curve: Curve, ok: bool) {
	points := make([dynamic]Point, allocator)
	it := strings.trim_prefix(text, "\ufeff")
	for line in strings.split_lines_iterator(&it) {
		freq, level := curve_row(line, column) or_continue
		if !(freq > 0) || math.is_inf(freq) || math.is_nan(level) || math.is_inf(level) { continue }
		append(&points, Point{freq, level})
	}
	if len(points) < 2 {
		delete(points)
		return nil, false
	}
	slice.sort_by(points[:], proc(a, b: Point) -> bool { return a.freq < b.freq })
	return points[:], true
}

// The first number of a row and the one in `column`. Commas are decimal when something else separates the
// columns ("20,5; 83,2") and separators otherwise ("20.5,83.2" or "20,83").
@(private="file")
curve_row :: proc(line: string, column: int) -> (freq, level: f64, ok: bool) {
	is_separator :: proc(r: rune) -> bool { return r == ';' || r == ' ' || r == '\t' || r == '"' }
	cells := make([dynamic]string, context.temp_allocator)
	for cell in strings.fields_proc(line, is_separator, context.temp_allocator) {
		if trimmed := strings.trim(cell, ","); trimmed != "" { append(&cells, trimmed) }
	}
	decimal := len(cells) > column && !strings.contains(line, ".")
	if decimal { for cell in cells[:column + 1] { decimal &&= strings.count(cell, ",") <= 1 } }
	if decimal {
		for &cell in cells[:column + 1] { cell, _ = strings.replace(cell, ",", ".", 1, context.temp_allocator) }
	} else {
		columns, _ := strings.join(cells[:], ",", context.temp_allocator)
		clear(&cells)
		append(&cells, ..strings.split(columns, ",", context.temp_allocator))
		if len(cells) <= column { return }
	}
	freq = parse_number(cells[0]) or_return
	level = parse_number(strings.trim_space(cells[column])) or_return
	return freq, level, true
}

// Average over the midrange, 300 Hz to 3 kHz.
@(private="file")
curve_level :: proc(curve: Curve) -> (mean: f64) {
	STEPS :: 64
	for i in 0 ..< STEPS {
		mean += curve_at(curve, 300 * math.pow(f64(10), f64(i) / (STEPS - 1))) / STEPS
	}
	return
}

@(private="file")
curve_shift :: proc(curve: Curve, db: f64) {
	for &p in curve { p.db += db }
}

// Interpolates over log frequency and holds the end values outside the data.
curve_at :: proc(c: Curve, freq: f64) -> f64 {
	if freq <= c[0].freq { return c[0].db }
	if freq >= c[len(c) - 1].freq { return c[len(c) - 1].db }
	lo, hi := 0, len(c) - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if c[mid].freq <= freq { lo = mid } else { hi = mid }
	}
	a, b := c[lo], c[hi]
	t := math.ln(freq / a.freq) / math.ln(b.freq / a.freq)
	return a.db + (b.db - a.db) * t
}
