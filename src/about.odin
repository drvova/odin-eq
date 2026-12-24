package main

import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "remote"

@(private="file") Licence :: struct { title, terms: string }
@(private="file", rodata)
LICENCES := [?]Licence{
	{"Odin EQ", #load("../LICENSE.txt", string)},
	{"Instrument Sans, the font", #load("assets/InstrumentSans-LICENSE.txt", string)},
	{"Lucide, the icons", #load("assets/Lucide-LICENSE.txt", string)},
	{"Libraries", #load("assets/Libraries-LICENSE.txt", string)},
}

@(private="file") Page :: enum { News, Licences }
@(private="file") Style :: enum { Title, Heading, Text, Item, Item_Rest }
@(private="file") Row :: struct {
	text:    string, // part of LICENCES or of updates.releases, except for titles of releases
	style:   Style,
	release: ^remote.Release, // for the title of one
}
@(private="file") about: struct {
	page:   int, // a Page
	rows:   [Page][dynamic]Row,
	scale:  f32, // the font scale that `rows` were broken for, 0 when they are out of date
	scroll: [Page]f32,
}

@(private="file") INDENT :: 14

open_about :: proc() {
	app.dialog = .About
	about.page, about.scroll = int(Page.News), {}
}

// The releases have changed.
about_stale :: proc() { about.scale = 0; for &rows in about.rows { clear(&rows) } }

// Breaks the texts into rows once, because measuring all of them takes too long for every frame.
@(private="file")
break_texts :: proc(width: f32) {
	about_stale()
	about.scale = ui.font_scale
	news, licences := &about.rows[.News], &about.rows[.Licences]
	for &release, i in updates.releases {
		if i > 0 { append(news, Row{}) }
		append(news, Row{style = .Title, release = &release})
		for note in release.notes {
			style := Style.Text
			#partial switch note.kind {
			case .Heading: style = .Heading
			case .Item:    style = .Item
			}
			break_line(news, note.text, style, width)
		}
	}
	for licence, i in LICENCES {
		if i > 0 { append(licences, Row{}, Row{}) }
		append(licences, Row{text = licence.title, style = .Title}, Row{})
		terms := strings.trim_space(licence.terms)
		for line in strings.split_lines_iterator(&terms) { break_line(licences, line, .Text, width) }
	}
}

@(private="file")
break_line :: proc(rows: ^[dynamic]Row, line: string, style: Style, width: f32) {
	style := style
	room := width - INDENT if style == .Item else width
	start, end := 0, 0 // line[start:end] fits
	for at in 0 ..= len(line) {
		if at < len(line) && line[at] != ' ' { continue }
		if end > start && text_width(line[start:at], .Small) > room {
			append(rows, Row{text = line[start:end], style = style})
			if style == .Item { style = .Item_Rest }
			start = end + 1
		}
		end = at
	}
	append(rows, Row{text = line[start:end], style = style})
}

draw_about_dialog :: proc(w, h: f32) {
	ROW, VISIBLE :: 20, 19
	r := dialog_frame("About", w, h, 640, 41 + 126 + VISIBLE * ROW + 72)
	list := rl.Rectangle{r.x + 20, r.y + 167, r.width - 40, VISIBLE * ROW}
	if about.scale != ui.font_scale { break_texts(list.width - 12) }

	draw_logo({list.x, r.y + 63, 60, 36})
	text({list.x + 78, r.y + 55, 60, 30}, "Odin", theme.text, .Logo)
	text({list.x + 79 + text_width("Odin", .Logo), r.y + 55, 40, 30}, "EQ", theme.accent_fill, .Logo)
	text({list.x + 78, r.y + 87, 250, 20}, fmt.tprintf("Version %s. Copyright (c) 2026 drvova", updates.version), theme.muted, .Small)
	web := rl.Rectangle{list.x + list.width - 112, r.y + 63, 112, 36}
	explain(web, "Opens the page of Odin EQ in your browser: downloads, help and the code")
	if button({"about-page", 0}, web, "GitHub page") { open_page("") }
	draw_update_button({web.x - 120, web.y, 112, 36})

	segmented({"about-view", 0}, {list.x, r.y + 119, 230, 32}, &about.page, {"What's new", "Licences"}, theme.accent)
	text_fitted({list.x + 246, r.y + 119, list.width - 246, 32}, updates_status(), theme.text if updates_available() != nil else theme.muted, .Small, .Right)

	page := Page(about.page)
	rows, scroll := about.rows[page][:], &about.scroll[page]
	if page == .News && len(rows) == 0 {
		text({list.x, list.y + list.height / 2 - 12, list.width, 24}, "Press Check now to load the changes from GitHub.", theme.muted, .Body, .Center)
	}
	overflow := max(0, f32(len(rows)) * ROW - list.height)
	if hovered(r) { scroll^ -= rl.GetMouseWheelMove() * ROW * 3 }
	scroll^ += scroll_keys(ROW, list.height - ROW, overflow)
	scroll^ = clamp(scroll^, 0, overflow)
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	first := int(scroll^ / ROW)
	for row, i in rows[first:min(first + VISIBLE + 1, len(rows))] {
		at := rl.Rectangle{list.x, list.y + f32(first + i) * ROW - scroll^, list.width, ROW}
		if row.release != nil { draw_release_title(at, row.release); continue }
		if row.text == "" { continue }
		if row.style == .Item { text(at, "·", theme.muted, .Small) }
		if row.style == .Item || row.style == .Item_Rest { at.x += INDENT }
		text(at, row.text, theme.muted if row.style >= .Text else theme.text, .Body if row.style == .Title else .Small)
	}
	rl.EndScissorMode()
	if overflow > 0 { scroll_bar({"about-scroll", about.page}, r.x + r.width - 10, list.y + 2, list.height - 4, overflow, scroll) }

	y := r.y + r.height - 52
	automatic := !app.update_by_hand
	automatically := rl.Rectangle{list.x, y + 3, 220, 30}
	explain(automatically, "Once a day EQ asks GitHub for a new version. It downloads one in the background and installs it when EQ starts next, never while you listen")
	if toggle({"about-automatic", 0}, automatically, &automatic, "Update automatically") { updates_by_hand(!automatic) }
	if primary_button({"about-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done") { app.dialog = .None }
}

// How far the keys move a page of text. Holding one repeats it.
@(private="file")
scroll_keys :: proc(row, page, all: f32) -> f32 {
	pressed :: proc(key: rl.KeyboardKey) -> bool { return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key) }
	switch {
	case pressed(.DOWN):      return row
	case pressed(.UP):        return -row
	case pressed(.PAGE_DOWN): return page
	case pressed(.PAGE_UP):   return -page
	case pressed(.HOME):      return -all
	case pressed(.END):       return all
	}
	return 0
}

@(private="file")
draw_release_title :: proc(r: rl.Rectangle, release: ^remote.Release) {
	version := version_text(release.version)
	text(r, version)
	left := r.x + text_width(version) + 10
	state := ", installed" if release.version == updates.own else (", new" if remote.version_newer(release.version, updates.own) else "")
	text({left, r.y, 200, r.height}, fmt.tprintf("%s%s", release.date, state), theme.accent if state != "" else theme.muted, .Small)
}

@(private="file")
draw_update_button :: proc(r: rl.Rectangle) {
	release, busy := updates_available(), updates.download.worker != nil
	switch {
	case busy: primary_button({"about-busy", 0}, r, "Please wait", enabled = false)
	case release == nil:
		explain(r, "Asks GitHub for a new version")
		if button({"about-check", 0}, r, "Check now") { updates_check() }
	case updates.installed:
		explain(r, "The sound stops for a few seconds. Your settings and presets are kept")
		if primary_button({"about-update", 0}, r, "Update now") { updates_install() }
	case:
		explain(r, "This copy was not installed with the setup program, so it cannot update itself. Opens the download page")
		if primary_button({"about-get", 0}, r, "Download") { open_page("/releases/latest") }
	}
}

@(private="file")
open_page :: proc(part: string) {
	win.ShellExecuteW(nil, "open", win.utf8_to_wstring(strings.concatenate({HOME_PAGE, part}, context.temp_allocator)), nil, nil, win.SW_SHOWNORMAL)
}
