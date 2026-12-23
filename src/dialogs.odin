package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import rl "vendor:raylib"

import "audio"
import "dsp"

draw_engine_dialog :: proc(w, h: f32) {
	Row :: struct { label, value: string, color: rl.Color } // without a label the value takes the whole width
	rows := make([dynamic]Row, context.temp_allocator)
	e := app.engine
	needs_routing := e.running && !app.block.active && !source_is_default()
	switch {
	case app.block.active:
		append(&rows, Row{value = block_status(), color = theme.warn})
		append(&rows, Row{value = "It uses your input device in exclusive mode, which locks out every other app.", color = theme.text})
		append(&rows, Row{value = "To free it, do one of these:", color = theme.muted})
		append(&rows, Row{value = "·  Turn off exclusive mode in its settings.", color = theme.text})
		release := "·  Resume playback there, or close it." if audio.engine_uses_cable(app.source) else "·  Close it, or set it to play to another device."
		append(&rows, Row{value = release, color = theme.text})
		if strings.contains(strings.to_lower(app.block.holder, context.temp_allocator), "tidal") {
			append(&rows, Row{value = "In TIDAL, also turn off volume normalization; it can change the level after a pause.", color = theme.text})
		}
		append(&rows, Row{value = "EQ continues by itself within a few seconds.", color = theme.muted})
	case !e.running:
		message, color := engine_status()
		append(&rows, Row{value = message, color = color})
		if app.block.waiting { append(&rows, Row{value = "EQ starts by itself once the device is back.", color = theme.muted}) }
	case:
		if needs_routing {
			append(&rows, Row{value = "Apps are not playing through EQ yet.", color = theme.warn})
			append(&rows, Row{value = "Send apps to EQ changes the Windows output to the input below. It changes back when EQ stops.", color = theme.muted})
		}
		dropouts := audio.engine_dropouts(e)
		clock := ", clock-synced" if audio.engine_clock_synced(e) else ""
		append(&rows, Row{"Input", app.source, theme.text})
		append(&rows, Row{"", fmt.tprintf("%v kHz%s", e.source_rate / 1000, clock), theme.muted})
		if app.source_volume < 0.995 {
			append(&rows, Row{"", fmt.tprintf("Its Windows volume is %.0f %%, which makes everything quieter. Set it to 100 %%.", app.source_volume * 100), theme.warn})
		}
		append(&rows, Row{"Output", app.output, theme.text})
		append(&rows, Row{"", fmt.tprintf("%v kHz, %s", e.sample_rate / 1000, output_mode()), theme.muted})
		append(&rows, Row{"Delay", fmt.tprintf("about %.0f ms", e.latency * 1000), theme.text})
		append(&rows, Row{"Dropouts", fmt.tprint(dropouts), theme.warn if dropouts > 0 else theme.text})
	}

	ROW :: 24
	r := dialog_frame("Engine", w, h, 620, 56 + f32(len(rows)) * ROW + 72)
	y := r.y + 56
	labelled := false // from the first label on, values line up beside the labels
	for row in rows {
		labelled ||= row.label != ""
		left: f32 = 104 if labelled else 20
		text({r.x + 20, y, 80, 22}, row.label, theme.muted, .Small)
		area := rl.Rectangle{r.x + left, y, r.width - left - 20, 22}
		text_fitted(area, row.value, row.color, .Small)
		if hovered(area) && text_width(row.value, .Small) > area.width { tooltip(row.value) }
		y += ROW
	}

	y = r.y + r.height - 52
	restart :: proc() {
		app.dialog = .None
		stop_audio()
		refresh_devices()
		start_audio()
	}
	RESTART_TIP :: "Looks for the devices again, then starts"
	if !audio_wanted() { // asks for the devices first when there are none yet
		start := rl.Rectangle{r.x + r.width - 160, y, 140, 36}
		explain(start, RESTART_TIP)
		if button({"engine-close", 0}, {r.x + 20, y, 120, 36}, "Close") { app.dialog = .None }
		if primary_button({"engine-restart", 0}, start, "Start engine") { restart() }
		return
	}
	explain({r.x + 20, y, 140, 36}, RESTART_TIP)
	if button({"engine-restart", 0}, {r.x + 20, y, 140, 36}, "Restart engine") { restart() }
	if (needs_routing || app.source_volume < 0.995) && button({"engine-sound", 0}, {r.x + 168, y, 140, 36}, "Sound settings") { open_sound_settings() }
	right := r.x + r.width - 20
	if !needs_routing {
		if primary_button({"engine-close", 0}, {right - 120, y, 120, 36}, "Close") { app.dialog = .None }
		return
	}
	if button({"engine-close", 0}, {right - 240, y, 80, 36}, "Close") { app.dialog = .None }
	if primary_button({"engine-route", 0}, {right - 152, y, 152, 36}, "Send apps to EQ") { route_now() }
}

draw_stereo_import_dialog :: proc(w, h: f32) {
	r := dialog_frame("Import left and right measurements", w, h, 520, 246)
	text({r.x + 20, r.y + 48, r.width - 40, 20}, "For headphones measured per channel. Level differences are kept.", theme.muted, .Small)
	y := r.y + 82
	for name, side in ([2]string{"Left", "Right"}) {
		text({r.x + 20, y, 60, 34}, name, theme.muted)
		path := app.import_paths[side]
		if button({"import-side", side}, {r.x + 80, y, 110, 34}, "Choose…") {
			choose_import_path(side)
		}
		file := filepath.base(path) if path != "" else "No file"
		area := rl.Rectangle{r.x + 204, y, r.width - 224, 34}
		text_fitted(area, file, theme.text if path != "" else theme.muted, .Small)
		if text_width(file, .Small) > area.width { explain(area, file) }
		y += 46
	}
	y = r.y + r.height - 52
	if button({"import-cancel", 0}, {r.x + 20, y, 120, 36}, "Cancel") { app.dialog = .None }
	ready := app.import_paths[0] != "" && app.import_paths[1] != ""
	if primary_button({"import-apply", 0}, {r.x + r.width - 160, y, 140, 36}, "Import", enabled = ready) {
		if load_stereo_measurement(app.import_paths[0], app.import_paths[1]) { app.dialog = .None }
	}
}

draw_auto_eq_dialog :: proc(w, h: f32) {
	r := dialog_frame("Auto-EQ", w, h, 480, 370)
	inner := rl.Rectangle{r.x + 20, 0, r.width - 40, 34}
	y := r.y + 50
	source := "Corrects left and right separately toward your target." if app.right != nil else "Corrects your measurement toward your target."
	text({inner.x, y, inner.width, 20}, source, theme.muted, .Small)
	y += 30

	inner.y = y
	mode := 1 if app.fit_precise else 0
	explain(inner, "Bands: filters you can edit. Precise: one filter that follows the measurement closely")
	if segmented({"fit-type", 0}, inner, &mode, {"Bands", "Precise (convolution)"}) { app.fit_precise = mode == 1 }
	y += 50

	fitted := 0
	for b in app.eq.bands[:app.eq.count] { if b.fitted && !dsp.band_edited(b) { fitted += 1 } }
	own := app.eq.count - fitted
	text({inner.x, y, inner.width, 18}, "Your current bands", theme.muted, .Small)
	inner.y = y + 20
	keep := 0 if app.fit_replace else 1
	if segmented({"fit-mode", 0}, inner, &keep, {"Clear all", "Keep on top"}) { app.fit_replace = keep == 0 }
	y += 60
	effect := fmt.tprintf("Removes your %s first.", counted(app.eq.count, "band")) if app.fit_replace else
		fmt.tprintf("Keeps %s you added or edited. Replaces the other Auto-EQ results.", counted(own, "band"))
	text({inner.x, y, inner.width, 20}, effect, theme.muted, .Small)
	y += 32

	explain({inner.x, y, 210, 54}, "Only for Bands" if app.fit_precise else "The most bands Auto-EQ may add")
	text({inner.x, y, 200, 18}, "Max bands" if app.right == nil else "Max bands per channel", theme.muted, .Small)
	number_field({"fit-bands", 0}, {inner.x, y + 20, 210, 34}, &app.fit_bands, 1, 20, .Count, enabled = !app.fit_precise)
	explain({inner.x + 230, y, 210, 54}, "The most Auto-EQ may boost or cut at any frequency")
	text({inner.x + 230, y, 200, 18}, "Max correction", theme.muted, .Small)
	number_field({"fit-limit", 0}, {inner.x + 230, y + 20, 210, 34}, &app.fit_limit, 1, 18, .Limit_DB)
	y = r.y + r.height - 78
	if app.fit_precise && dsp.impulse_loaded(&app.impulse) && !app.precise {
		text({inner.x, y, inner.width, 20}, "This replaces the loaded convolution file.", theme.warn, .Small)
	}
	y = r.y + r.height - 52
	if button({"fit-cancel", 0}, {inner.x, y, 120, 36}, "Cancel") { app.dialog = .None }
	if primary_button({"fit-apply", 0}, {r.x + r.width - 160, y, 140, 36}, "Apply") {
		apply_auto_eq()
		app.dialog = .None
	}
}

// ---- First steps ----

open_setup :: proc() {
	refresh_devices()
	if app.setup[1] == "" {
		for d in app.engine.devices { if d.is_default { set_string(&app.setup[1], d.name) } }
	}
	if app.setup[0] == "" { set_string(&app.setup[0], likely_unused_device(app.setup[1])) }
	app.dialog = .Setup
}

// Only a suggestion: virtual cables first, then screens, whose speakers are rarely used.
@(private="file")
likely_unused_device :: proc(except: string) -> string {
	for d in app.engine.devices { if d.name != except && audio.engine_uses_cable(d.name) { return d.name } }
	for hint in ([]string{"cable", "virtual", "nvidia", "amd", "display"}) {
		for d in app.engine.devices {
			if d.name != except && strings.contains(strings.to_lower(d.name, context.temp_allocator), hint) { return d.name }
		}
	}
	for d in app.engine.devices { if d.name != except { return d.name } }
	return ""
}

draw_setup_dialog :: proc(w, h: f32) {
	r := dialog_frame("Set up EQ", w, h, 560, 300)
	y := r.y + 50
	for s in ([]string{
		"Apps play to an output you don't listen to. EQ picks the sound up there and plays it",
		"to your headphones.",
	}) {
		text({r.x + 20, y, r.width - 40, 20}, s, theme.muted, .Small)
		y += 20
	}
	y += 16
	names := make([]string, len(app.engine.devices), context.temp_allocator)
	for d, i in app.engine.devices { names[i] = d.name }
	for label, i in ([2]string{"Unused output", "Your headphones"}) {
		explain({r.x + 20, y, r.width - 40, 34}, "An output you do not listen to, such as a virtual cable" if i == 0 else "The output you listen to")
		text({r.x + 20, y, 130, 34}, label)
		choice, _ := dropdown({"setup", i}, {r.x + 160, y, r.width - 180, 34}, app.setup[i] if app.setup[i] != "" else "Choose…", names, boxed = true)
		if choice >= 0 && choice < len(names) { set_string(&app.setup[i], names[choice]) }
		y += 46
	}
	y += 4
	hint, color := "The Windows output changes to the unused one while EQ runs, and back afterwards.", theme.muted
	ready := app.setup[0] != "" && app.setup[1] != "" && app.setup[0] != app.setup[1]
	if len(names) < 2 {
		hint, color = "This PC has only one output. Install a virtual audio cable to get a second one.", theme.warn
	} else if !ready {
		hint, color = "Choose two different outputs.", theme.warn
	}
	text_fitted({r.x + 20, y, r.width - 40, 20}, hint, color, .Small)

	y = r.y + r.height - 52
	if button({"setup-later", 0}, {r.x + 20, y, 120, 36}, "Later") { app.dialog = .None }
	if primary_button({"setup-start", 0}, {r.x + r.width - 160, y, 140, 36}, "Start EQ", enabled = ready) {
		app.dialog = .None
		stop_audio()
		set_string(&app.source, app.setup[0])
		set_string(&app.output, app.setup[1])
		query_capabilities()
		start_audio()
		if app.engine.running { route_now() }
	}
}

// ---- Volume mixer ----

update_mixer :: proc() {
	if ui.dialog != .Mixer { audio.mixer_close(&app.mixer); return }
	device := audio.engine_find_device(app.engine, app.source) or_else nil
	audio.mixer_update(&app.mixer, device, hold = rl.IsMouseButtonDown(.LEFT))
	decay := math.pow(10, -24 * rl.GetFrameTime() / 20) // as in update_meters
	for &a in app.mixer.apps { a.level = max(0 if a.muted else a.peak * a.volume, a.level * decay) }
}

draw_mixer_dialog :: proc(w, h: f32) {
	ROW, VISIBLE :: 46, 7
	apps := app.mixer.apps[:]
	list_height := f32(clamp(len(apps), 2, VISIBLE)) * ROW
	r := dialog_frame("Volume mixer", w, h, 600, 41 + 12 + ROW + 34 + list_height + 68)
	x, y, width := r.x + 20, r.y + 53, r.width - 40

	// How loud everything is afterwards, on the same scale as in the main window.
	explain({x, y, 150, ROW}, "The volume of EQ itself")
	mixer_name({x, y, 150, ROW}, "Everything", app.meter_out)
	wedge({"mixer-volume", 0}, {x + 170, y + 13, 230, 18}, &app.volume_db, -60, 0, theme.accent)
	number_field({"mixer-volume-value", 0}, {x + 408, y + 11, 76, 24}, &app.volume_db, -80, 0, .Decibels, boxed = false, align = .Right)
	if button({"mixer-mute", 0}, {x + width - 66, y + 8, 66, 30}, "Mute", app.monitor.mute, theme.danger) { app.monitor.mute = !app.monitor.mute }
	y += ROW
	section({x, y, width, 34}, "Apps")
	y += 34

	list := rl.Rectangle{x - 8, y, width + 16, list_height}
	if len(apps) == 0 {
		text({x, y + 20, width, 22}, "No app is playing into EQ", theme.text, .Body, .Center)
		text_fitted({x, y + 44, width, 20}, fmt.tprintf("Apps appear here once they play to %s.", app.source if app.source != "" else "the captured device"), theme.muted, .Small, .Center)
	}
	overflow := max(0, f32(len(apps)) * ROW - list_height)
	if hovered(list) { app.mixer_scroll -= rl.GetMouseWheelMove() * ROW }
	app.mixer_scroll = clamp(app.mixer_scroll, 0, overflow)
	if overflow > 0 { rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height)) }
	blocked := ui.blocked
	ui.blocked ||= !hovered(list) && !rl.IsMouseButtonDown(.LEFT) // rows scrolled out of the list take no input
	for &a, i in apps {
		row := rl.Rectangle{x, y + f32(i) * ROW - app.mixer_scroll, width, ROW}
		if row.y + ROW <= list.y || row.y >= list.y + list.height { continue }
		mixer_name({row.x, row.y, 150, ROW}, a.name, a.level)
		percent := f64(a.volume) * 100
		if wedge({"app-volume", i}, {x + 170, row.y + 13, 230, 18}, &percent, 0, 100, theme.faint if a.muted else theme.bands[4]) { audio.mixer_set_volume(&a, f32(percent / 100)) }
		text({x + 408, row.y + 11, 76, 24}, fmt.tprintf("%.0f %%", percent), theme.muted if a.muted else theme.text, .Body, .Right)
		if button({"app-mute", i}, {x + width - 66, row.y + 8, 66, 30}, "Mute", a.muted, theme.danger) { audio.mixer_set_muted(&a, !a.muted) }
	}
	ui.blocked = blocked
	if overflow > 0 {
		rl.EndScissorMode()
		scroll_mark(r.x + r.width - 10, list.y + 2, list.height - 4, overflow, app.mixer_scroll)
	}
	y = r.y + r.height - 52
	text({x, y, 380, 36}, "Windows keeps these app volumes, also when EQ is closed.", theme.muted, .Small)
	if primary_button({"mixer-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done") { app.dialog = .None }
}

// A name above its level.
@(private="file")
mixer_name :: proc(r: rl.Rectangle, name: string, level: f32) {
	area := rl.Rectangle{r.x, r.y + 6, r.width, 20}
	text_fitted(area, name)
	if text_width(name) > area.width { explain(area, name) }
	draw_led_meter({r.x, r.y + 31, r.width, 5}, level, level, false)
}

// Draws "Ctrl+C, Ctrl+V" as keys, with the alternatives further apart.
@(private="file")
draw_keys :: proc(left, y: f32, shortcuts: string) {
	x, rest := left, shortcuts
	for shortcut in strings.split_iterator(&rest, ", ") {
		keys := shortcut
		for key in strings.split_iterator(&keys, "+") {
			cap := rl.Rectangle{x, y, max(text_width(key, .Small) + 12, 20), 20}
			raised(cap, theme.cap, 5)
			text(cap, key, theme.text, .Small, .Center)
			x += cap.width + 3
		}
		x += 7
	}
}

draw_shortcuts_dialog :: proc(w, h: f32) {
	Row :: [2]string // without keys, the title of a group
	@(static, rodata) left := []Row{
		{"", "Bands"},
		{"Tab, Shift+Tab", "Next or previous band"},
		{"Left, Right", "Frequency"},
		{"Up, Down", "Gain"},
		{"PgUp, PgDn", "Q"},
		{"Shift", "Finer steps"},
		{"I", "Hear only the band's range"},
		{"", "Files and window"},
		{"Ctrl+O, Ctrl+S", "Open, save"},
		{"Ctrl+Shift+S", "Save as"},
		{"V, P", "Volume mixer, plugins"},
		{"R", "Record to a file"},
		{"L", "Light or dark"},
	}
	@(static, rodata) right := []Row{
		{"", "Editing"},
		{"Ctrl+A, Esc", "Select all, select none"},
		{"Delete", "Delete the selected bands"},
		{"Ctrl+C, Ctrl+V", "Copy, paste bands as text"},
		{"Ctrl+Z, Ctrl+Y", "Undo, redo"},
		{"", "Listening"},
		{"Space", "Bypass"},
		{"B", "Compare"},
		{"M, D, N", "Mute, dim, night mode"},
		{"1, 2, 3", "Set the volume to a stored level"},
		{"F2, F3, F4", "Output A, B or C"},
		{"T, G", "Tone generator, meters"},
	}
	ROW, TITLE, COLUMN, GAP :: 28, 36, 340, 32
	r := dialog_frame("Keyboard shortcuts", w, h, 2 * COLUMN + GAP + 40, 48 + 2 * TITLE + f32(max(len(left), len(right)) - 2) * ROW + 70)
	for rows, column in ([2][]Row{left, right}) {
		x, y := r.x + 20 + f32(column) * (COLUMN + GAP), r.y + 48
		for row in rows {
			if row[0] == "" {
				section({x, y, COLUMN, TITLE}, row[1])
				y += TITLE
				continue
			}
			draw_keys(x, y + (ROW - 20) / 2, row[0])
			text({x + 158, y, COLUMN - 158, ROW}, row[1], theme.text, .Small)
			y += ROW
		}
	}
	if button({"shortcuts-hot-keys", 0}, {r.x + 20, r.y + r.height - 52, 120, 36}, "Hot keys…") { app.dialog = .Hot_Keys }
	text({r.x + 152, r.y + r.height - 52, 330, 36}, "for use while another app is in front, also MIDI and OSC", theme.muted, .Small)
	if primary_button({"shortcuts-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Close") { app.dialog = .None }
}

draw_replace_wav_dialog :: proc(w, h: f32) {
	r := dialog_frame("Replace existing files?", w, h, 460, 174)
	name, area := filepath.base(app.wav_base), rl.Rectangle{r.x + 20, r.y + 50, r.width - 40, 22}
	text_fitted(area, name)
	if text_width(name) > area.width { explain(area, name) }
	_, existing := precise_names(app.wav_base)
	message := fmt.tprintf("%s with this name already exist%s.", counted(existing, "WAV file"), "s" if existing == 1 else "")
	text({r.x + 20, r.y + 74, r.width - 40, 20}, message, theme.muted, .Small)
	y := r.y + r.height - 52
	if button({"replace-cancel", 0}, {r.x + 20, y, 120, 36}, "Cancel") { app.dialog = .None }
	if primary_button({"replace-apply", 0}, {r.x + r.width - 140, y, 120, 36}, "Replace") {
		app.dialog = .None
		write_precise_wav(app.wav_base)
	}
}
