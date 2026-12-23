package main

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"
import "vst3"

// VST 3 plugins in the sound path, before upsampling and EQ. All outputs share them.
//
// They run inside EQ, so one that crashes takes EQ along. If that happens soon after plugins
// were loaded, the next start leaves them off, so that the user can always get back in.

Insert :: struct {
	path, class, name, vendor: string, // owned
	on:       bool,
	plugin:   ^vst3.Plugin, // nil when it is not loaded
	error:    string, // why not; a constant
	settings: [2]string, // owned, base64; as last read from the plugin
}

@(private="file") Request :: enum { None, File, Class, Toggle, Open, Lower, Remove }

@(private="file")
state: struct {
	found:       []vst3.Found,
	choices:     [dynamic]string, // owned names of the effects in `chosen`
	choice_ids:  [dynamic]vst3.Uid,
	chosen:      string, // owned; a file with several effects, "" otherwise
	// What the user clicked. It waits until the frame is drawn, because plugins may use
	// OpenGL and process messages at any time.
	request:     Request,
	index:       int,
	proven_at:   f64, // when plugins that run count as harmless, 0 when none are on trial
	gl_device:   win.HDC,
	gl_context:  win.HGLRC,
}

@(private="file") TRIAL_FILE :: "plugins-starting"

@(private="file")
trial_begin :: proc() {
	SECONDS :: 10
	state.proven_at = rl.GetTime() + SECONDS
	if path, ok := session_path(TRIAL_FILE); ok { _ = os.write_entire_file(path, "") }
}

@(private="file")
trial_end :: proc() {
	if state.proven_at == 0 { return }
	state.proven_at = 0
	if path, ok := session_path(TRIAL_FILE); ok { os.remove(path) }
}

plugins_update :: proc() {
	if state.gl_context == nil { state.gl_device, state.gl_context = win.wglGetCurrentDC(), win.wglGetCurrentContext() }
	if state.request != .None && !rl.IsMouseButtonDown(.LEFT) {
		request := state.request
		state.request = .None
		serve_request(request, state.index)
	}
	restart := false
	for &insert in app.inserts {
		if insert.plugin == nil { continue }
		vst3.update(insert.plugin, app.engine.running)
		if insert.plugin.restart && !app.engine.running { vst3.prepare(insert.plugin, 48_000) }
		restart |= insert.plugin.restart
	}
	if restart { restart_audio() }
	if state.proven_at > 0 && rl.GetTime() > state.proven_at { trial_end() }
	if win.wglGetCurrentContext() != state.gl_context { win.wglMakeCurrent(state.gl_device, state.gl_context) }
}

plugins_destroy :: proc() {
	audio.engine_stop(app.engine)
	for &insert in app.inserts { insert_delete(&insert) }
	delete(app.inserts)
	vst3.scan_delete(state.found)
	trial_end()
}

// Those that are loaded, for the engine.
loaded_plugins :: proc() -> []^vst3.Plugin {
	list := make([dynamic]^vst3.Plugin, context.temp_allocator)
	for insert in app.inserts { if insert.plugin != nil { append(&list, insert.plugin) } }
	return list[:]
}

@(private="file")
insert_delete :: proc(insert: ^Insert) {
	if insert.plugin != nil { vst3.unload(insert.plugin) }
	for text in ([?]string{insert.path, insert.class, insert.name, insert.vendor, insert.settings[0], insert.settings[1]}) { delete(text) }
}

@(private="file")
insert_load :: proc(insert: ^Insert) {
	class, ok := vst3.class_from_text(insert.class)
	if !ok { insert.error = "is no longer in its file"; return }
	trial_begin()
	halves: [2][]byte
	for text, i in insert.settings {
		if text != "" { halves[i], _ = base64.decode(text, allocator = context.temp_allocator) }
	}
	insert.plugin, insert.error = vst3.load(insert.path, class, halves)
	if insert.plugin == nil { return }
	set_string(&insert.name, insert.plugin.name)
	set_string(&insert.vendor, insert.plugin.vendor)
}

@(private="file")
serve_request :: proc(request: Request, index: int) {
	switch request {
	case .None:
	case .File:
		path, name := state.found[index].path, state.found[index].name
		trial_begin()
		classes, error := vst3.classes(path)
		switch {
		case error != "":       warn("%s %s.", name, error)
		case len(classes) == 0: warn("%s has no effects, only instruments.", name)
		case len(classes) == 1: add(path, classes[0].id, classes[0].name)
		case:
			forget_choices()
			set_string(&state.chosen, path)
			for c in classes { append(&state.choices, strings.clone(c.name)); append(&state.choice_ids, c.id) }
		}
	case .Class:
		add(state.chosen, state.choice_ids[index], state.choices[index])
		forget_choices()
	case .Toggle:
		insert := &app.inserts[index]
		insert.on = !insert.on
		if insert.plugin != nil { vst3.set_on(insert.plugin, insert.on); return }
		if !insert.on { return }
		insert_load(insert)
		if insert.plugin == nil { insert.on = false; warn("%s %s.", insert.name, insert.error); return }
		restart_audio()
	case .Open:
		if error := vst3.editor_open(app.inserts[index].plugin, win.HWND(rl.GetWindowHandle())); error != "" { warn("%s %s.", app.inserts[index].name, error) }
	case .Lower:
		app.inserts[index], app.inserts[index + 1] = app.inserts[index + 1], app.inserts[index]
		restart_audio()
	case .Remove:
		wanted := audio_wanted()
		if wanted { stop_audio() }
		insert_delete(&app.inserts[index])
		ordered_remove(&app.inserts, index)
		if wanted { start_audio() }
	}
}

@(private="file")
forget_choices :: proc() {
	for name in state.choices { delete(name) }
	clear(&state.choices)
	clear(&state.choice_ids)
	set_string(&state.chosen, "")
}

@(private="file")
add :: proc(path: string, class: vst3.Uid, name: string) {
	insert := Insert{path = strings.clone(path), class = strings.clone(vst3.class_text(class)), name = strings.clone(name), on = true}
	insert_load(&insert)
	if insert.plugin == nil {
		warn("%s %s.", insert.name, insert.error)
		insert_delete(&insert)
		return
	}
	append(&app.inserts, insert)
	restart_audio()
	vst3.editor_open(insert.plugin, win.HWND(rl.GetWindowHandle())) // some have none
}

// ---- Settings file ----

Saved_Plugin :: struct { path, class, name, vendor: string, on: bool, settings: [2]string }

// Texts stay with their owner.
plugins_session :: proc() -> []Saved_Plugin {
	list := make([]Saved_Plugin, len(app.inserts), context.temp_allocator)
	for &insert, i in app.inserts {
		if insert.plugin != nil && insert.plugin.dirty {
			for half, h in vst3.settings(insert.plugin) {
				encoded, _ := base64.encode(half, allocator = context.temp_allocator)
				set_string(&insert.settings[h], encoded)
			}
		}
		list[i] = {insert.path, insert.class, insert.name, insert.vendor, insert.on, insert.settings}
	}
	return list
}

plugins_restore :: proc(list: []Saved_Plugin) {
	trial := session_path(TRIAL_FILE) or_else ""
	crashed := trial != "" && os.exists(trial)
	for saved, i in list {
		if i == audio.MAX_PLUGINS { break }
		insert := Insert{
			path = strings.clone(saved.path), class = strings.clone(saved.class), name = strings.clone(saved.name), vendor = strings.clone(saved.vendor),
			on = saved.on && !crashed, settings = {strings.clone(saved.settings[0]), strings.clone(saved.settings[1])},
		}
		if insert.on {
			insert_load(&insert)
			if insert.plugin == nil { insert.on = false; warn("%s %s.", insert.name, insert.error) }
		}
		append(&app.inserts, insert)
	}
	if !crashed { return }
	os.remove(trial)
	if len(list) > 0 { warn("EQ closed unexpectedly after loading plugins, so they are off now.") }
}

// ---- Dialog ----

open_plugins :: proc() {
	vst3.scan_delete(state.found)
	state.found = vst3.scan()
	forget_choices()
	app.dialog = .Plugins
}

draw_plugins_dialog :: proc(w, h: f32) {
	ROW :: 46
	r := dialog_frame("Plugins", w, h, 600, 41 + 12 + 34 + f32(max(len(app.inserts), 2)) * ROW + 72)
	x, y, width := r.x + 20, r.y + 49, r.width - 40
	text({x, y, width, 20}, "VST 3 effects, from top to bottom, before the EQ. All outputs share them.", theme.muted, .Small)
	y += 38
	if len(app.inserts) == 0 { text({x, y, width, 2 * ROW}, "No plugins yet", theme.muted, .Body, .Center) }
	for &insert, i in app.inserts {
		p := insert.plugin
		row := rl.Rectangle{x, y + f32(i) * ROW, width, ROW}
		mid := row.y + ROW / 2
		ask :: proc(request: Request, index: int) { state.request, state.index = request, index }
		if icon_button({"plugin-power", i}, {x - 4, mid - 14, 28, 28}, .Power, "Turn off" if insert.on else "Turn on", theme.accent if insert.on else theme.muted) { ask(.Toggle, i) }
		detail, color := insert.vendor, theme.muted
		switch {
		case insert.error != "":                    detail, color = fmt.tprintf("It %s", insert.error), theme.warn
		case p == nil:                              detail = "Not loaded"
		case p.failed:                              detail, color = "It does not accept this sample rate", theme.warn
		case p.latency > 0 && app.engine.running:   detail = fmt.tprintf("%s · adds %.1f ms", insert.vendor, f64(p.latency) / app.engine.source_rate * 1000)
		}
		text_fitted({x + 34, row.y + 4 if detail != "" else mid - 10, 300, 20}, insert.name, theme.text if insert.on else theme.muted)
		text_fitted({x + 34, row.y + 23, 300, 18}, detail, color, .Small)
		if icon_button({"plugin-lower", i}, {x + width - 170, mid - 14, 28, 28}, .Chevron_Down, "Move down", theme.muted, i + 1 < len(app.inserts)) { ask(.Lower, i) }
		if p != nil && button({"plugin-open", i}, {x + width - 132, mid - 15, 88, 30}, "Open", vst3.editor_is_open(p)) { ask(.Open, i) }
		if icon_button({"plugin-remove", i}, {x + width - 32, mid - 14, 28, 28}, .Trash, "Remove", theme.muted) { ask(.Remove, i) }
	}

	y = r.y + r.height - 52
	choosing := len(state.choices) > 0
	names := state.choices[:]
	if !choosing {
		files := make([dynamic]string, context.temp_allocator)
		for f in state.found { append(&files, f.name) }
		names = files[:]
	}
	switch {
	case len(app.inserts) == audio.MAX_PLUGINS: text({x, y, 380, 36}, "There is no room for more.", theme.muted, .Small)
	case len(names) == 0: text({x, y, 400, 36}, "No VST 3 plugins are installed on this PC.", theme.muted, .Small)
	case:
		label := fmt.tprintf("Choose from %s…", filepath.stem(state.chosen)) if choosing else "Add a plugin…"
		// Separate names, so that a list never opens with what was clicked in the other.
		choice, _ := dropdown({"plugin-class" if choosing else "plugin-file", 0}, {x, y, 280, 36}, label, names[:], boxed = true)
		if choice >= 0 && choice < len(names) { state.request, state.index = .Class if choosing else .File, choice }
	}
	if primary_button({"plugins-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done") { app.dialog = .None }
}
