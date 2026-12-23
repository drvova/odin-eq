package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import win "core:sys/windows"
import rl "vendor:raylib"

import "dsp"

foreign import urlmon "system:Urlmon.lib"

@(default_calling_convention="system", private="file")
foreign urlmon {
	URLDownloadToFileW :: proc(caller: rawptr, url, file: win.LPCWSTR, reserved: u32, callback: rawptr) -> win.HRESULT ---
}

// Finds a headphone among the results of the AutoEq project on GitHub, and opens its EQ or its
// measurement. This is the only part of EQ that uses the internet, and only while its dialog is used.

@(private="file") SITE :: "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"
@(private="file") UNPUBLISHED :: "crinacle" // AutoEq has only the finished EQ for this source, about a quarter of the list
@(private="file") INDEX_FILE :: "autoeq-index.md"
@(private="file") INDEX_AGE :: 30 * 24 * time.Hour

@(private="file")
Fetch_Kind :: enum { Index, Preset, Curve, Target }

@(private="file")
fetch: struct {
	worker:    ^thread.Thread,
	done:      bool, // atomic; from here on the worker touches nothing
	kind:      Fetch_Kind,
	entry:     int, // of `find.list`
	url, file: string, // owned
	data:      []byte, // owned; nil when it failed
}

@(private="file")
find: struct {
	index:  []byte, // owned; `list` points into it
	list:   []dsp.Headphone,
	keys:   [][2]string, // of the name and the source, see dsp.search_key
	failed: bool, // the list could not be loaded
	query:  Text_Input,
	found:  [dynamic]int,
	scroll: f32,
}

open_headphones :: proc() {
	app.dialog = .Headphones
	find.query, find.scroll = {}, 0
	if len(find.list) > 0 { search(); return }
	if path, ok := session_path(INDEX_FILE); ok {
		info, error := os.stat(path, context.temp_allocator)
		if error == nil && time.since(info.modification_time) < INDEX_AGE && index_read(path) { return }
	}
	fetch_start(.Index, SITE + "INDEX.md")
}

// Called every frame, also after the dialog has closed.
headphones_update :: proc() {
	if fetch.worker == nil || !sync.atomic_load(&fetch.done) { return }
	thread.destroy(fetch.worker)
	fetch.worker = nil
	data := fetch.data
	fetch.data = nil
	switch fetch.kind {
	case .Index:
		path, _ := session_path(INDEX_FILE)
		if data != nil && index_use(data) {
			if path != "" { _ = os.write_entire_file(path, data) } // only saves the next download
			return
		}
		delete(data)
		find.failed = !index_read(path) // an old list is better than none
	case .Preset, .Curve, .Target:
		defer delete(data)
		if app.dialog != .Headphones { return } // closed meanwhile, which cancels it
		h := find.list[fetch.entry]
		if data == nil { warn("%s could not be loaded. Check the internet connection.", h.name); return }
		if fetch.kind == .Preset {
			if open_preset_text(h.name, string(data)) { app.dialog = .None }
		} else if path := measurement_file(h, ""); path == "" || os.write_entire_file(path, data) != nil {
			warn("The measurement could not be saved.")
		} else if fetch.kind == .Target {
			if !load_target(path) { return }
			app.dialog = .None
			switch {
			case app.measurement == nil: note("%s is the target now. Load the measurement of your own headphone next.", h.name)
			case !strings.contains(app.measurement_path, fmt.tprintf(", %s", h.source)):
				warn("%s is the target now, but somebody else measured it, so the match will be less exact.", h.name)
			case: note("%s is the target now. Press Auto-EQ to sound like it.", h.name)
			}
		} else if load_measurement(path) {
			app.dialog = .None
			if app.target != nil { return } // the user's own choice
			rows, found := dsp.autoeq_target(string(data), context.temp_allocator)
			target := measurement_file(h, ", target")
			if found && os.write_entire_file(target, rows) == nil && load_target(target) {
				note("Loaded %s and the target AutoEq used for it. Press Auto-EQ to fit.", h.name)
			}
		}
	}
}

// The session reads measurements again from their files, so a downloaded one is kept as a file.
@(private="file")
measurement_file :: proc(h: dsp.Headphone, suffix: string) -> string {
	folder, ok := session_path("measurements")
	if !ok || (!os.exists(folder) && os.make_directory(folder) != nil) { return "" }
	name := transmute([]byte)fmt.tprintf("%s, %s%s.csv", h.name, h.source, suffix)
	for &c in name { if c < ' ' || strings.index_byte(`<>:"/\|?*`, c) >= 0 { c = '_' } }
	path, _ := os.join_path({folder, string(name)}, context.temp_allocator)
	return path
}

@(private="file")
index_read :: proc(path: string) -> bool {
	data, error := os.read_entire_file(path, context.allocator)
	if error != nil { return false }
	if !index_use(data) { delete(data); return false }
	return true
}

// Takes over `data` when it is a list.
@(private="file")
index_use :: proc(data: []byte) -> bool {
	list := dsp.autoeq_index_parse(string(data))
	if len(list) == 0 { delete(list); return false }
	find.index, find.list, find.failed = data, list, false
	find.keys = make([][2]string, len(list))
	for h, i in list {
		find.keys[i] = {dsp.search_key(h.name), dsp.search_key(h.source)}
	}
	search()
	return true
}

// Every word has to occur in the name or the source. Those where all of them start a word come first.
@(private="file")
search :: proc() {
	clear(&find.found)
	find.scroll = 0
	words := strings.fields(text_input_string(&find.query), context.temp_allocator)
	for &word in words { word = dsp.search_key(word, context.temp_allocator) }
	for wanted in ([]dsp.Match{.Start, .Inside}) {
		for key, i in find.keys {
			worst := dsp.Match.Start
			for word in words { worst = min(worst, max(dsp.search_match(key[0], word), dsp.search_match(key[1], word))) }
			if worst == wanted { append(&find.found, i) }
		}
	}
}

@(private="file")
fetch_start :: proc(kind: Fetch_Kind, url: string, entry := 0) {
	file, ok := session_path("download.tmp")
	if fetch.worker != nil || !ok { return }
	set_string(&fetch.url, url)
	set_string(&fetch.file, file)
	fetch.kind, fetch.entry, fetch.done = kind, entry, false
	find.failed = false
	fetch.worker = thread.create_and_start(fetch_thread)
}

@(private="file")
fetch_thread :: proc() {
	defer sync.atomic_store(&fetch.done, true)
	defer free_all(context.temp_allocator)
	if URLDownloadToFileW(nil, win.utf8_to_wstring(fetch.url), win.utf8_to_wstring(fetch.file), 0, nil) >= 0 {
		data, error := os.read_entire_file(fetch.file, context.allocator)
		if error == nil && len(data) > 0 { fetch.data = data }
	}
	os.remove(fetch.file)
}

@(private="file")
fetch_entry :: proc(kind: Fetch_Kind, entry: int) {
	path := find.list[entry].path
	name := path[strings.last_index_byte(path, '/') + 1:]
	fetch_start(kind, fmt.tprintf("%s%s/%s%s", SITE, path, name, "%20ParametricEQ.txt" if kind == .Preset else ".csv"), entry)
}

draw_headphones_dialog :: proc(w, h: f32) {
	ROW, VISIBLE, KEYS :: 46, 8, 304 // the width of the buttons in a row
	r := dialog_frame("Find headphones", w, h, 680, 41 + 12 + 48 + VISIBLE * ROW + 64)
	x, y, width := r.x + 20, r.y + 53, r.width - 40
	busy := fetch.worker != nil
	if text_input({x, y, width, 34}, &find.query, "Name, for example hd 600 oratory1990") { search() }
	y += 48

	list := rl.Rectangle{x - 8, y, width + 16, VISIBLE * ROW}
	middle := rl.Rectangle{x, y + list.height / 2 - 30, width, 24}
	switch {
	case busy && fetch.kind == .Index: text(middle, "Loading the list from GitHub…", theme.muted, .Body, .Center)
	case find.failed:
		text(middle, "The list could not be loaded. Check the internet connection.", theme.text, .Body, .Center)
		if button({"headphones-retry", 0}, {x + width / 2 - 60, middle.y + 34, 120, 34}, "Try again") { fetch_start(.Index, SITE + "INDEX.md") }
	case len(find.found) == 0: text(middle, "Nothing found. Try fewer words.", theme.muted, .Body, .Center)
	}
	overflow := max(0, f32(len(find.found)) * ROW - list.height)
	if hovered(list) { find.scroll -= rl.GetMouseWheelMove() * ROW }
	find.scroll = clamp(find.scroll, 0, overflow)
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	blocked := ui.blocked
	ui.blocked ||= busy || !hovered(list) // rows scrolled out of the list take no input
	first := int(find.scroll / ROW)
	for entry, i in find.found[first:min(first + VISIBLE + 1, len(find.found))] {
		row := rl.Rectangle{x, y + f32(first + i) * ROW - find.scroll, width, ROW}
		item := find.list[entry]
		text_fitted({x, row.y + 4, width - KEYS - 10, 20}, item.name)
		text_fitted({x, row.y + 23, width - KEYS - 10, 18}, item.source, theme.muted, .Small)
		loading := busy && fetch.kind != .Index && fetch.entry == entry
		if loading { text({x + width - KEYS, row.y, KEYS, ROW}, "Loading…", theme.muted, .Small, .Right); continue }
		if button({"headphone-eq", entry}, {x + width - 90, row.y + 7, 90, 32}, "Use EQ") { fetch_entry(.Preset, entry) }
		if strings.has_prefix(item.source, UNPUBLISHED) {
			text({x + width - KEYS, row.y, KEYS - 104, ROW}, "Measurement not published", theme.muted, .Small, .Right)
			continue
		}
		measurement := rl.Rectangle{x + width - KEYS, row.y + 7, 112, 32}
		if hovered(measurement) { tooltip("Load the measurement for Auto-EQ, and a target if you have none") }
		if button({"headphone-curve", entry}, measurement, "Measurement") { fetch_entry(.Curve, entry) }
		target := rl.Rectangle{x + width - 186, row.y + 7, 90, 32}
		if hovered(target) { tooltip("Make Auto-EQ aim for the sound of this headphone. Choose the same person as for your own") }
		if button({"headphone-target", entry}, target, "As target") { fetch_entry(.Target, entry) }
	}
	ui.blocked = blocked
	rl.EndScissorMode()
	if overflow > 0 { scroll_mark(r.x + r.width - 10, list.y + 2, list.height - 4, overflow, find.scroll) }

	y = r.y + r.height - 52
	count := fmt.tprintf("%d results. ", len(find.found)) if len(find.found) > 0 else ""
	text({x, y, 400, 36}, fmt.tprintf("%sFrom the AutoEq project by Jaakko Pasanen.", count), theme.muted, .Small)
	if primary_button({"headphones-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Close") { app.dialog = .None }
}
