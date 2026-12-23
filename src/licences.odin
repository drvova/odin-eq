package main

import "core:strings"
import rl "vendor:raylib"

@(private="file") Licence :: struct { title, terms: string }
@(private="file", rodata)
LICENCES := [?]Licence{
	{"Odin EQ", #load("../LICENSE.txt", string)},
	{"Instrument Sans, the font", #load("assets/InstrumentSans-LICENSE.txt", string)},
	{"Lucide, the icons", #load("assets/Lucide-LICENSE.txt", string)},
	{"Libraries", #load("assets/Libraries-LICENSE.txt", string)},
}

@(private="file") Row :: struct {
	text:  string, // part of LICENCES
	title: bool,
}
@(private="file") licences: struct {
	rows:   [dynamic]Row,
	scale:  f32, // the font scale that `rows` were broken for
	scroll: f32,
}

// Breaks the licences into rows once, because measuring all of them takes too long for every frame.
@(private="file")
break_licences :: proc(width: f32) {
	clear(&licences.rows)
	for licence, i in LICENCES {
		if i > 0 { append(&licences.rows, Row{}, Row{}) }
		append(&licences.rows, Row{licence.title, true}, Row{})
		terms := strings.trim_space(licence.terms)
		for line in strings.split_lines_iterator(&terms) {
			start, end := 0, 0 // line[start:end] fits
			for at in 0 ..= len(line) {
				if at < len(line) && line[at] != ' ' { continue }
				if end > start && text_width(line[start:at], .Small) > width {
					append(&licences.rows, Row{line[start:end], false})
					start = end + 1
				}
				end = at
			}
			append(&licences.rows, Row{line[start:end], false})
		}
	}
	licences.scale = ui.font_scale
}

draw_licences_dialog :: proc(w, h: f32) {
	ROW, VISIBLE :: 20, 24
	r := dialog_frame("Licences", w, h, 640, 41 + 16 + VISIBLE * ROW + 72)
	list := rl.Rectangle{r.x + 20, r.y + 57, r.width - 40, VISIBLE * ROW}
	if licences.scale != ui.font_scale { break_licences(list.width - 12) }
	overflow := f32(len(licences.rows)) * ROW - list.height
	if hovered(r) { licences.scroll -= rl.GetMouseWheelMove() * ROW * 3 }
	licences.scroll = clamp(licences.scroll, 0, overflow)
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	first := int(licences.scroll / ROW)
	for row, i in licences.rows[first:min(first + VISIBLE + 1, len(licences.rows))] {
		if row.text == "" { continue }
		at := rl.Rectangle{list.x, list.y + f32(first + i) * ROW - licences.scroll, list.width, ROW}
		if row.title { text(at, row.text) } else { text(at, row.text, theme.muted, .Small) }
	}
	rl.EndScissorMode()
	scroll_mark(r.x + r.width - 10, list.y + 2, list.height - 4, overflow, licences.scroll)
	if primary_button({"licences-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Done") { app.dialog = .None }
}
