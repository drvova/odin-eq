package main

import "core:slice"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"

// Presets that come with an app: when it comes to the front, EQ opens its preset. That stays while
// the user looks at other windows, until another such app comes to the front or this one closes.
// Then the EQ from before returns.

MAX_APP_PRESETS :: 9 // as many as the dialog shows

App_Preset :: struct {
	file:   string, // of the program, such as "game.exe"
	name:   string, // as shown
	preset: string, // in the library, "" until chosen
}

@(private="file") Program :: struct { process: u32, file, name: string }

@(private="file")
follow: struct {
	next_check: f64,
	active:     bool, // the preset of `file` is in use
	file:       string, // owned
	process:    u32,
	slot:       int, // the output and preset it chose; anything else is the user's choice since
	preset:     int,
	before:     Edit,
	open:       [dynamic]Program, // to choose from in the dialog, owned
}

follow_update :: proc() {
	INTERVAL :: 0.5 // seconds
	if rl.GetTime() < follow.next_check || rl.IsMouseButtonDown(.LEFT) { return }
	follow.next_check = rl.GetTime() + INTERVAL
	if app.dialog == .App_Presets && !ui.menu_open { list_open_programs() }
	if len(app.app_presets) == 0 && !follow.active { return }

	if follow.active && !running(follow.process) { follow_end() }
	front := program_of_window(win.GetForegroundWindow())
	if front.file == "" || (follow.active && strings.equal_fold(front.file, follow.file)) { return }
	for entry in app.app_presets {
		if entry.preset == "" || !strings.equal_fold(entry.file, front.file) { continue }
		commit_history(now = true)
		if !follow.active || overruled() { follow.before = {app.eq, app.filter, app.preset} }
		library_open(entry.preset)
		follow.active, follow.process, follow.slot, follow.preset = true, front.process, app.slot, app.preset
		set_string(&follow.file, entry.file)
		commit_history(now = true)
		compile() // at once: while minimized, drawing sleeps until the next message
		return
	}
}

// Brings back the EQ from before the app, unless the user has chosen another preset or output since.
follow_end :: proc() {
	if !follow.active { return }
	follow.active = false
	if overruled() || (app.eq == follow.before.eq && app.preset == follow.before.preset) { return }
	commit_history(now = true)
	app.eq, app.preset = follow.before.eq, follow.before.preset
	select_band(-1)
	commit_history(now = true)
	compile()
	note("%s closed. The EQ from before is back.", follow.file)
}

@(private="file")
overruled :: proc() -> bool { return app.slot != follow.slot || app.preset != follow.preset }

@(private="file")
running :: proc(id: u32) -> bool {
	STILL_ACTIVE :: 259
	process := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, id)
	if process == nil { return false }
	defer win.CloseHandle(process)
	code: win.DWORD
	return bool(win.GetExitCodeProcess(process, &code)) && code == STILL_ACTIVE
}

// Empty for EQ itself. The strings are temporary.
@(private="file")
program_of_window :: proc(window: win.HWND) -> (program: Program) {
	id: win.DWORD
	win.GetWindowThreadProcessId(window, &id)
	if id == 0 || id == win.GetCurrentProcessId() { return }
	name, file, _ := audio.program_of(id)
	if strings.equal_fold(file, "ApplicationFrameHost.exe") {
		// The frame around a Store app. The app itself is a window inside.
		inner := id
		win.EnumChildWindows(window, proc "system" (child: win.HWND, l: win.LPARAM) -> win.BOOL {
			host := (^win.DWORD)(uintptr(l))
			id: win.DWORD
			win.GetWindowThreadProcessId(child, &id)
			if id == host^ { return true }
			host^ = id
			return false
		}, win.LPARAM(uintptr(&inner)))
		if inner == id { return }
		id = inner
		name, file, _ = audio.program_of(id)
	}
	return {id, file, name}
}

@(private="file")
list_open_programs :: proc() {
	for p in follow.open { delete(p.file); delete(p.name) }
	clear(&follow.open)
	Found :: struct { windows: [64]win.HWND, count: int }
	found: Found
	win.EnumWindows(proc "system" (window: win.HWND, l: win.LPARAM) -> win.BOOL {
		found := (^Found)(uintptr(l))
		hidden: win.DWORD // closed Store apps leave invisible windows that count as visible
		win.DwmGetWindowAttribute(window, u32(win.DWMWINDOWATTRIBUTE.DWMWA_CLOAKED), &hidden, size_of(hidden))
		if !win.IsWindowVisible(window) || hidden != 0 || win.GetWindowTextLengthW(window) == 0 { return true }
		found.windows[found.count] = window
		found.count += 1
		return found.count < len(found.windows)
	}, win.LPARAM(uintptr(&found)))
	next: for window in found.windows[:found.count] {
		p := program_of_window(window)
		if p.file == "" || strings.equal_fold(p.file, "explorer.exe") { continue }
		for known in follow.open { if strings.equal_fold(known.file, p.file) { continue next } }
		for known in app.app_presets { if strings.equal_fold(known.file, p.file) { continue next } }
		append(&follow.open, Program{p.process, strings.clone(p.file), strings.clone(p.name)})
	}
	slice.sort_by(follow.open[:], proc(a, b: Program) -> bool { return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator) })
}

open_app_presets :: proc() {
	app.dialog = .App_Presets
	library_refresh()
	list_open_programs()
}

app_presets_restore :: proc(saved: []App_Preset) {
	for entry in saved[:min(len(saved), MAX_APP_PRESETS)] {
		if entry.file != "" { append(&app.app_presets, App_Preset{strings.clone(entry.file), strings.clone(entry.name), strings.clone(entry.preset)}) }
	}
}

draw_app_presets_dialog :: proc(w, h: f32) {
	ROW :: 46
	r := dialog_frame("Presets by app", w, h, 600, 41 + 12 + 34 + f32(max(len(app.app_presets), 2)) * ROW + 72)
	x, y, width := r.x + 20, r.y + 49, r.width - 40
	text({x, y, width, 20}, "EQ opens the preset when the app comes to the front. When it closes, your EQ returns.", theme.muted, .Small)
	y += 38
	if len(app.app_presets) == 0 { text({x, y, width, 2 * ROW}, "No apps yet", theme.muted, .Body, .Center) }
	remove := -1
	for &entry, i in app.app_presets {
		mid := y + f32(i) * ROW + ROW / 2
		text_fitted({x, mid - 19, 230, 20}, entry.name)
		text_fitted({x, mid, 230, 18}, entry.file, theme.muted, .Small)
		names := app.library[:]
		at, found := slice.linear_search(names, entry.preset)
		label := entry.preset if entry.preset != "" else "Choose a preset"
		choice, _ := dropdown({"app-preset", i}, {x + 244, mid - 16, 272, 32}, label, names, boxed = true, color = theme.text if found else (theme.muted if entry.preset == "" else theme.warn))
		if choice >= 0 && choice < len(names) && choice != at {
			set_string(&entry.preset, names[choice])
			if strings.equal_fold(follow.file, entry.file) { set_string(&follow.file, "") } // so that it opens when the app is in front again
		}
		if entry.preset != "" && !found { explain({x + 244, mid - 16, 272, 32}, "This preset is no longer in the preset folder") }
		if icon_button({"app-preset-remove", i}, {x + width - 32, mid - 14, 28, 28}, .Trash, "Remove", theme.muted) { remove = i }
	}
	if remove >= 0 {
		entry := app.app_presets[remove]
		ordered_remove(&app.app_presets, remove)
		delete(entry.file)
		delete(entry.name)
		delete(entry.preset)
	}

	y = r.y + r.height - 52
	switch {
	case len(app.library) == 0:                      text({x, y, 400, 36}, "Save a preset first. Then an app can use it.", theme.muted, .Small)
	case len(app.app_presets) == MAX_APP_PRESETS:    text({x, y, 400, 36}, "There is no room for more.", theme.muted, .Small)
	case len(follow.open) == 0:                      text({x, y, 400, 36}, "Start an app, and you can add it here.", theme.muted, .Small)
	case:
		names := make([]string, len(follow.open), context.temp_allocator)
		for p, i in follow.open { names[i] = p.name }
		if choice, _ := dropdown({"app-add", 0}, {x, y, 280, 36}, "Add an open app…", names, boxed = true); choice >= 0 && choice < len(names) {
			p := follow.open[choice]
			append(&app.app_presets, App_Preset{strings.clone(p.file), strings.clone(p.name), ""})
		}
	}
	if primary_button({"app-presets-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done") { app.dialog = .None }
}
