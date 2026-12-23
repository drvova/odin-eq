package dsp

import "core:compress/deflate"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf16"

// Reads the filter table of oratory1990's EQ sheets into the text format preset_parse
// takes. Not a general PDF reader: it relies on the layout all of those sheets share, one
// page whose table is stored row by row.
//
// `moved` counts bands below FREQ_MIN, which preset_parse raises to it. The result lives
// in the temporary allocator.
pdf_preset :: proc(data: []byte) -> (preset: string, moved: int, ok: bool) {
	context.allocator = context.temp_allocator
	cells := pdf_text(string(data))
	b := strings.builder_make()
	bands := 0
	for cell, i in cells {
		if cell == "Preamp gain:" {
			for value in cells[i + 1:min(i + 8, len(cells))] {
				if !strings.has_suffix(value, " dB") { continue }
				fmt.sbprintf(&b, "Preamp: %s\n", decimal_point(value))
				break
			}
			continue
		}
		if !strings.has_prefix(cell, "Band ") || i + 4 >= len(cells) { continue }
		type: string
		switch cells[i + 1] {
		case "PEAK":       type = "PK"
		case "LOW_SHELF":  type = "LSC"
		case "HIGH_SHELF": type = "HSC"
		case:              continue // an unused band
		}
		// A row that cannot be read stays in, so that preset_parse reports it.
		freq, gain, q := decimal_point(cells[i + 2]), decimal_point(cells[i + 3]), decimal_point(cells[i + 4])
		if hz, _ := strconv.parse_f64(strings.trim_suffix(freq, " Hz")); hz > 0 && hz < FREQ_MIN { moved += 1 }
		bands += 1
		fmt.sbprintf(&b, "Filter %d: ON %s Fc %s Gain %s Q %s\n", bands, type, freq, gain, q)
	}
	return strings.to_string(b), moved, bands > 0
}

@(private="file")
decimal_point :: proc(s: string) -> string {
	replaced, _ := strings.replace_all(strings.trim_space(s), ",", ".")
	return replaced
}

@(private="file")
Object :: struct { dictionary, stream: string } // `stream` is decompressed, "" without one

// The strings of a document in the order they are stored, one per text block.
@(private="file")
pdf_text :: proc(data: string) -> []string {
	objects := make(map[int]Object)
	rest := data
	for {
		at := strings.index(rest, " 0 obj")
		if at < 0 { break }
		start := at
		for start > 0 && rest[start - 1] >= '0' && rest[start - 1] <= '9' { start -= 1 }
		number, number_ok := strconv.parse_int(rest[start:at], 10)
		rest = rest[at + len(" 0 obj"):]
		if !number_ok { continue }
		end := strings.index(rest, "endobj")
		if end < 0 { break }
		objects[number] = pdf_object(rest[:end])
		rest = rest[end:]
	}

	// Letters may be numbered per font, which then brings a table back to Unicode.
	fonts := make(map[string][256]rune)
	for _, object in objects {
		_, _, list := strings.partition(object.dictionary, "/Font <<")
		if list == "" { _, _, list = strings.partition(object.dictionary, "/Font<<") }
		list, _, _ = strings.partition(list, ">>")
		spaced, _ := strings.replace_all(list, "/", " /")
		words := strings.fields(spaced)
		for i := 0; i + 1 < len(words); i += 1 {
			if words[i][0] != '/' { continue }
			font := strconv.parse_int(words[i + 1], 10) or_continue
			_, _, table := strings.partition(objects[font].dictionary, "/ToUnicode ")
			number, _, _ := strings.partition(table, " ")
			map_object := strconv.parse_int(number, 10) or_continue
			fonts[words[i][1:]] = unicode_table(objects[map_object].stream)
		}
	}

	cells := make([dynamic]string)
	for _, object in objects { read_page(object.stream, &fonts, &cells) }
	return cells[:]
}

@(private="file")
pdf_object :: proc(body: string) -> (o: Object) {
	at := strings.index(body, "stream")
	if at < 0 { return {dictionary = body} }
	o.dictionary = body[:at]
	raw := strings.trim_left(body[at + len("stream"):], "\r\n")
	if !strings.contains(o.dictionary, "/FlateDecode") || strings.contains(o.dictionary, "/Image") { return }
	LARGEST :: 16 << 20 // about thirty times that of any sheet
	output: [dynamic]byte
	if deflate.decompress_zlib(&output, transmute([]byte)raw, options = {max_output_size = LARGEST}) == nil { o.stream = string(output[:]) }
	return
}

// Reads "<21><23><0043>" ranges and "<21> <0043>" single entries of a ToUnicode map.
@(private="file")
unicode_table :: proc(source: string) -> (table: [256]rune) {
	hex :: proc(s: ^string) -> (value: int, ok: bool) {
		_, _, after := strings.partition(s^, "<")
		digits, _, next := strings.partition(after, ">")
		s^ = next
		if len(digits) == 8 { // a surrogate pair
			high := strconv.parse_int(digits[:4], 16) or_return
			low := strconv.parse_int(digits[4:], 16) or_return
			return int(utf16.decode_surrogate_pair(rune(high), rune(low))), true
		}
		return strconv.parse_int(digits, 16)
	}
	for kind in ([]string{"bfrange", "bfchar"}) {
		rest := source
		for {
			_, _, after := strings.partition(rest, fmt.tprintf("begin%s", kind))
			block, _, next := strings.partition(after, fmt.tprintf("end%s", kind))
			if after == "" { break }
			rest = next
			for line in strings.split_lines_iterator(&block) {
				entry := line
				first := hex(&entry) or_continue
				last := first
				if kind == "bfrange" { last = hex(&entry) or_continue }
				target := hex(&entry) or_continue
				for code in max(first, 0) ..= min(last, 255) { table[code] = rune(target + code - first) }
			}
		}
	}
	return
}

// Appends the text of every block, "BT ... ET". Of the other operators only "/Name size Tf"
// matters, which chooses the font.
@(private="file")
read_page :: proc(source: string, fonts: ^map[string][256]rune, cells: ^[dynamic]string) {
	b := strings.builder_make()
	letters: ^[256]rune // of the current font; nil when it uses ordinary letters
	font: string // the last name seen
	for i := 0; i < len(source); {
		switch source[i] {
		case '(':
			i += 1
			for i < len(source) && source[i] != ')' {
				code: u8
				code, i = string_byte(source, i)
				letter := rune(code) if letters == nil else letters[code]
				if letter != 0 { strings.write_rune(&b, letter) }
			}
			i += 1
		case ' ', '\t', '\r', '\n', '[', ']', ')':
			i += 1
		case:
			start := i
			for i += 1; i < len(source) && !strings.contains_rune(" \t\r\n[]()/", rune(source[i])); { i += 1 }
			switch word := source[start:i]; word {
			case "BT": strings.builder_reset(&b)
			case "Tf": letters = &fonts[font]
			case "ET": append(cells, strings.clone(strings.trim_space(strings.to_string(b))))
			case:      if word[0] == '/' { font = word[1:] }
			}
		}
	}
}

// One character of a string in parentheses, which may be escaped.
@(private="file")
string_byte :: proc(source: string, at: int) -> (code: u8, next: int) {
	if source[at] != '\\' || at + 1 == len(source) { return source[at], at + 1 }
	i := at + 1
	switch source[i] {
	case 'n': return '\n', i + 1
	case 'r': return '\r', i + 1
	case 't': return '\t', i + 1
	case 'b': return 8, i + 1
	case 'f': return 12, i + 1
	case '0' ..= '7':
		value := 0
		for next = i; next < min(i + 3, len(source)) && source[next] >= '0' && source[next] <= '7'; next += 1 {
			value = value * 8 + int(source[next] - '0')
		}
		return u8(value), next
	}
	return source[i], i + 1
}
