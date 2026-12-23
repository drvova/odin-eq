package main

import "core:fmt"
import "core:strings"
import win "core:sys/windows"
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
@(private="file") about: struct {
	rows:    [dynamic]Row,
	scale:   f32, // the font scale that `rows` were broken for
	scroll:  f32,
	version: string, // owned; read once from the exe
}

// Breaks the licences into rows once, because measuring all of them takes too long for every frame.
@(private="file")
break_licences :: proc(width: f32) {
	clear(&about.rows)
	for licence, i in LICENCES {
		if i > 0 { append(&about.rows, Row{}, Row{}) }
		append(&about.rows, Row{licence.title, true}, Row{})
		terms := strings.trim_space(licence.terms)
		for line in strings.split_lines_iterator(&terms) {
			start, end := 0, 0 // line[start:end] fits
			for at in 0 ..= len(line) {
				if at < len(line) && line[at] != ' ' { continue }
				if end > start && text_width(line[start:at], .Small) > width {
					append(&about.rows, Row{line[start:end], false})
					start = end + 1
				}
				end = at
			}
			append(&about.rows, Row{line[start:end], false})
		}
	}
	about.scale = ui.font_scale
}

draw_about_dialog :: proc(w, h: f32) {
	ROW, VISIBLE :: 20, 19
	r := dialog_frame("About", w, h, 640, 41 + 118 + VISIBLE * ROW + 72)
	list := rl.Rectangle{r.x + 20, r.y + 159, r.width - 40, VISIBLE * ROW}
	if about.scale != ui.font_scale { break_licences(list.width - 12) }
	if about.version == "" { set_string(&about.version, program_version()) }

	draw_logo({list.x, r.y + 63, 60, 36})
	text({list.x + 78, r.y + 55, 60, 30}, "Odin", theme.text, .Logo)
	text({list.x + 79 + text_width("Odin", .Logo), r.y + 55, 40, 30}, "EQ", theme.accent_fill, .Logo)
	text({list.x + 78, r.y + 87, 350, 20}, fmt.tprintf("Version %s. Copyright (c) 2026 drvova", about.version), theme.muted, .Small)
	page := rl.Rectangle{list.x + list.width - 120, r.y + 63, 120, 36}
	if hovered(page) { tooltip("Opens the page of Odin EQ in your browser: new versions, help and the code") }
	if button({"about-page", 0}, page, "GitHub page") { win.ShellExecuteW(nil, "open", "https://github.com/drvova/odin-eq", nil, nil, win.SW_SHOWNORMAL) }
	section({list.x, r.y + 119, list.width, 28}, "Licences")

	overflow := f32(len(about.rows)) * ROW - list.height
	if hovered(r) { about.scroll -= rl.GetMouseWheelMove() * ROW * 3 }
	about.scroll = clamp(about.scroll, 0, overflow)
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	first := int(about.scroll / ROW)
	for row, i in about.rows[first:min(first + VISIBLE + 1, len(about.rows))] {
		if row.text == "" { continue }
		at := rl.Rectangle{list.x, list.y + f32(first + i) * ROW - about.scroll, list.width, ROW}
		if row.title { text(at, row.text) } else { text(at, row.text, theme.muted, .Small) }
	}
	rl.EndScissorMode()
	scroll_mark(r.x + r.width - 10, list.y + 2, list.height - 4, overflow, about.scroll)
	if primary_button({"about-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Done") { app.dialog = .None }
}
