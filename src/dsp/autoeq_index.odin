package dsp

import "core:strings"

// One line of the list of all results that the AutoEq project publishes. The strings point into it.
Headphone :: struct {
	name:   string,
	source: string, // who measured it, and on what
	path:   string, // of its folder, encoded for a web address
}

// Reads lines like "- [Name](./folder/Name) by somebody on something" and skips all others. Names
// and folders can hold brackets themselves.
autoeq_index_parse :: proc(text: string, allocator := context.allocator) -> []Headphone {
	list := make([dynamic]Headphone, allocator)
	it := text
	for line in strings.split_lines_iterator(&it) {
		if !strings.has_prefix(line, "- [") { continue }
		middle, end := strings.index(line, "](./"), strings.last_index(line, ") by ")
		if middle < 0 || end < middle + 4 { continue }
		h := Headphone{
			name   = strings.trim_right(line[3:middle], " \u200b"), // some carry an invisible space
			source = strings.trim_space(line[end + 5:]),
			path   = line[middle + 4:end],
		}
		if h.name != "" && strings.contains_rune(h.path, '/') { append(&list, h) }
	}
	return list[:]
}

// The target that AutoEq used, as rows of "frequency, level", from one of its measurement files.
autoeq_target :: proc(text: string, allocator := context.allocator) -> (rows: string, ok: bool) {
	it := text
	column := -1
	for name, i in strings.split(strings.split_lines_iterator(&it) or_return, ",", context.temp_allocator) {
		if strings.trim_space(name) == "target" { column = i }
	}
	if column < 0 { return }
	b := strings.builder_make(allocator)
	for line in strings.split_lines_iterator(&it) {
		cells := strings.split(line, ",", context.temp_allocator)
		if len(cells) <= column { continue }
		strings.write_string(&b, cells[0])
		strings.write_byte(&b, ',')
		strings.write_string(&b, cells[column])
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b), true
}

// What a search looks through: lower-case words, with one space for whatever is between them.
search_key :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	gap := false
	for r in strings.to_lower(s, context.temp_allocator) {
		switch r {
		case 'a' ..= 'z', '0' ..= '9', 0x80 ..= max(rune):
			if gap && strings.builder_len(b) > 0 { strings.write_byte(&b, ' ') }
			strings.write_rune(&b, r)
			gap = false
		case: gap = true
		}
	}
	return strings.to_string(b)
}

Match :: enum { None, Inside, Start }

// Finds `word`, the key of something typed. Spaces do not count, so "hd600" finds "hd 600".
// `Start` is a match from the start of a word, which is what people usually mean.
search_match :: proc(key, word: string) -> (best: Match) {
	for start in 0 ..< len(key) {
		if key[start] == ' ' { continue }
		k, w := start, 0
		for k < len(key) && w < len(word) {
			if key[k] == ' ' { k += 1; continue }
			if word[w] == ' ' { w += 1; continue }
			if key[k] != word[w] { break }
			k += 1; w += 1
		}
		if w < len(word) { continue }
		if start == 0 || key[start - 1] == ' ' { return .Start }
		best = .Inside
	}
	return
}
