package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"
import "dsp"

BAND_ROW :: 37

@(private="file", rodata)
CHANNEL_NAMES := [dsp.Channel]string{.Both = "L+R", .Left = "L", .Right = "R", .Mid = "M", .Side = "S"}

// ---- Top bar ----

top_bar :: proc(r: rl.Rectangle) {
	mid := r.y + r.height / 2
	y, h := mid - 17, f32(34)

	draw_logo({r.x + 20, mid - 11, 36, 22})
	text({r.x + 64, y, 50, h}, "Odin", theme.text, .Logo)
	text({r.x + 65 + text_width("Odin", .Logo), y, 40, h}, "EQ", theme.accent_fill, .Logo)
	x := r.x + 165

	// The device and preset menus share whatever the fixed controls leave.
	FIXED :: 165 + 3 * 21 + 2 * 24 + 50 + 34 + 88 + 148 + 34 + 308
	field := clamp((r.width - FIXED) / 3, 118, 230)

	names := make([]string, len(app.engine.devices), context.temp_allocator)
	for d, i in app.engine.devices { names[i] = d.name }
	device :: proc(id: Id, x: ^f32, y, w, h: f32, glyph: Icon, slot: ^string, empty: string, names: []string, tip: string) {
		r := rl.Rectangle{x^ - 2, y, w + 24, h}
		if hovered(r) { tooltip(tip) }
		items := names
		if slot == &app.output {
			items = make([]string, len(names) + 1, context.temp_allocator)
			copy(items, names)
			items[len(names)] = "Turn exclusive mode off" if app.output_config.exclusive else "Turn exclusive mode on"
		}
		choice, opened := dropdown(id, r, slot^ if slot^ != "" else empty, items, boxed = true, color = theme.text if slot^ != "" else theme.muted, lead = 32, divider = len(names))
		icon({x^ + 10, y + h / 2}, glyph, theme.muted)
		if choice >= 0 && choice < len(names) {
			choose_device(slot, names[choice])
		} else if choice == len(names) && slot == &app.output {
			config := app.output_config
			config.exclusive, config.factor = !config.exclusive, 1
			configure_output(config)
		}
		if opened { app.refresh_devices = true }
		x^ += w + 24
	}
	device({"source", 0}, &x, y, field, h, .Capture, &app.source, "Capture from", names, "Capture: an output device you do not listen to")
	icon({x + 7, mid}, .Arrow_Right, theme.faint, 14)
	x += 20
	device({"output", 0}, &x, y, field, h, .Speaker, &app.output, "Play to", names, "Play to: your headphones or DAC")
	x += 12
	thumbnail := rl.Rectangle{x, mid - 9, 46, 18}
	x += 50
	@(static, rodata) preset_actions := []string{"Open preset…", "Save preset", "Save preset as…", "Copy as text", "Paste text", "Save as WAV…", "Start over", "Preset folder…", "Presets by app…", "Find headphones…", "Back up everything…", "Restore a backup…"}
	preset_items := make([dynamic]string, context.temp_allocator)
	append(&preset_items, ..preset_actions)
	append(&preset_items, ..app.library[:])
	preset, changed := app.presets[app.preset], preset_changed()
	label := preset.name if preset.name != "" else "No preset"
	explain({x - 56, y, field + 56, h}, "Presets: open, save or pick one")
	choice, opened := dropdown({"preset", 0}, {x - 56, y, field + 56, h}, label, preset_items[:], boxed = true, lead = 64, divider = len(preset_actions), bins = len(preset_actions))
	draw_response_thumbnail(thumbnail)
	if opened { library_refresh() }
	switch choice {
	case -1:
	case 0: open_preset()
	case 1: save_preset()
	case 2: save_preset_as()
	case 3: copy_bands(all = true)
	case 4: paste_bands()
	case 5: save_precise_wav()
	case 6: reset_eq()
	case 7: choose_preset_folder()
	case 8: open_app_presets()
	case 9: open_headphones()
	case 10: back_up()
	case 11: open_restore()
	case:
		name := app.library[choice - len(preset_actions)]
		if ui.menu_binned { ask_to_delete(name) } else { library_open(name) }
	}
	x += field + 4
	if icon_button({"save", 0}, {x, mid - 14, 28, 28}, .Save, "Save the changes (Ctrl+S)" if changed && preset.path != "" else "Save preset (Ctrl+S)", theme.accent if changed || preset.name == "" else theme.muted) { save_preset() }
	if changed { rl.DrawCircleV({x + 25, mid - 10}, 3, theme.accent) }
	x += 36

	auto := rl.Rectangle{x, y, 80, h}
	ready := app.measurement != nil
	if hovered(auto) { tooltip("Fit filters to the target" if ready else "Load a measurement first") }
	if button({"auto-eq", 0}, auto, "Auto-EQ", tint = theme.accent, on = ready) {
		if ready { app.dialog = .Auto_EQ } else { note("Auto-EQ needs a measurement. Load one first.") }
	}
	x += 88

	@(static, rodata) imports := []string{"Measurement…", "Left and right measurements…", "Headphone to compare…", "Target…", "Preference bounds…", "Convolution…"}
	load := rl.Rectangle{x, y, 142, h}
	explain(load, "Load a measurement, a target or other files")
	picked, _, hot := menu({"import", 0}, load, imports)
	key(load, lit(theme.field, warmth({"import", 0}, hot)), 7, ui.active == Id{"import", 0})
	icon({x + 13, mid}, .File_Up, theme.muted)
	text({x + 27, y, 90, h}, "Measurement")
	icon({x + 131, mid}, .Chevron_Down, theme.muted, 14)
	switch picked {
	case 0: open_measurement()
	case 1: app.dialog = .Stereo_Import
	case 2: open_overlay()
	case 3: open_target()
	case 4: open_bounds()
	case 5: open_impulse()
	}
	x += 150
	if icon_button({"refresh", 0}, {x, mid - 14, 28, 28}, .Refresh, "Refresh devices") { app.refresh_devices = true }

	// Right side: app controls, then window controls.
	x = r.x + r.width
	for glyph, i in ([3]Icon{.Close, .Copy if window_maximized() else .Square, .Minus}) {
		x -= 38
		area := rl.Rectangle{x, mid - 15, 32, 30}
		closing := i == 0 && (hovered(area) || ui.active == Id{"window", 0})
		red := warmth({"window-close", 0}, closing) if i == 0 else 0
		if red > 0 { rounded(area, fade(theme.danger, red)) }
		tips := [3]string{"Quit" if app.close_quits else "Close the window. EQ keeps running beside the clock", "Restore" if window_maximized() else "Maximize", "Minimize"}
		if icon_button({"window", i}, area, glyph, tips[i], color = rl.ColorLerp(theme.muted, rl.WHITE, red) if red > 0 else {}, size = 17 if i == 0 else 14) {
			switch i {
			case 0: window_close()
			case 1: window_toggle_maximized()
			case 2: window_minimize()
			}
		}
	}
	x -= 9
	rule(x, mid - 11, mid + 11)
	x -= 36
	update := updates_available() != nil
	if icon_button({"settings", 0}, {x, mid - 14, 28, 28}, .Settings, "Settings. A new version is ready under About" if update else "Settings") { app.dialog = .Settings }
	if update { rl.DrawCircleV({x + 23, mid - 9}, 3.5, theme.accent) }
	x -= 40
	running := audio_wanted()
	power := theme.warn if app.block.active || app.block.waiting else (theme.good if running else theme.muted)
	centre := rl.Vector2{x + 14, mid}
	if round_button({"power", 0}, centre, 15, running, power, "Stop" if running else "Start", glows = true) { toggle_power() }
	icon(centre, .Power, power)
	x -= 40
	if icon_button({"theme", 0}, {x, mid - 14, 28, 28}, .Sun if app.light else .Moon, "Switch theme (L)") { cycle_theme() }
	x -= 38
	if icon_button({"mixer", 0}, {x, mid - 14, 28, 28}, .Sliders, "Volume mixer: the volume of each app (V)") { app.dialog = .Mixer }

	window_drag_area(r)
}

draw_logo :: proc(r: rl.Rectangle) {
	points: [25]rl.Vector2
	for &p, i in points {
		t := f32(i) / (len(points) - 1)
		level := 0.95 * math.exp(-math.pow((t - 0.68) * 7, 2)) - 0.75 * math.exp(-math.pow((t - 0.3) * 5.5, 2))
		p = {r.x + t * r.width, r.y + r.height * (0.5 - level * 0.5)}
		if i > 0 { fill_between(points[i - 1], p, r.y + r.height * 0.5, theme.accent_fill, 0.45, 0.45) }
	}
	rl.DrawSplineLinear(raw_data(points[:]), len(points), 2.2, theme.accent_fill)
}

@(private="file")
draw_response_thumbnail :: proc(r: rl.Rectangle) {
	points: [24]rl.Vector2
	for &p, i in points {
		t := f64(i) / (len(points) - 1)
		db := dsp.program_response_db(&app.program, 0, dsp.FREQ_MIN * math.pow(dsp.FREQ_MAX / dsp.FREQ_MIN, t), display_rate())
		p = {r.x + f32(t) * r.width, r.y + r.height * f32(0.5 - clamp(db / 24, -0.5, 0.5))}
		if i > 0 { fill_between(points[i - 1], p, r.y + r.height / 2, theme.result, 0.3, 0.05) }
	}
	rl.DrawSplineLinear(raw_data(points[:]), len(points), 1.4, theme.result)
}

unload_target :: proc() {
	delete(app.target)
	app.target = nil
	set_string(&app.target_path, "")
}

// ---- Graph toolbar ----

// Where the toolbar and the readout below it end.
@(private="file")
header_right :: proc(plot: rl.Rectangle) -> f32 { return snap(plot.x + plot.width + 8) }

graph_header :: proc(r: rl.Rectangle, plot: rl.Rectangle) {
	// One grid for the whole row. Its sizes are whole pixels, or equal gaps would come out unequal.
	h, gap, apart := snap(30), snap(4), snap(12)
	y := snap(r.y + 12)
	mid := y + h / 2
	step := h + gap

	// Editing channel, in two groups: physical sides, then the mid/side pair.
	channel_group :: proc(r: rl.Rectangle, index: int, channels: []dsp.Channel, labels: []string) {
		selected := -1
		for c, i in channels { if c == app.channel { selected = i } }
		if segmented({"editor-ch", index}, r, &selected, labels) { app.channel = channels[selected] }
	}
	x := snap(r.x + 21)
	sides, pair := snap(130), snap(102)
	explain({x, y, sides, h}, "Edit the left channel, both or the right")
	channel_group({x, y, sides, h}, 0, {.Left, .Both, .Right}, {"L", "Linked", "R"})
	x += sides + gap
	one_side := app.channel == .Left || app.channel == .Right
	both := shown(.Other_Channel)
	tip := "Hide the other channel's curves" if both else "Show the other channel's curves too"
	if icon_button({"other-channel", 0}, {x, y, h, h}, .Eye if both else .Eye_Off, tip, enabled = one_side) { app.hidden ~= {.Other_Channel} }
	x += step
	explain({x, y, pair, h}, "Edit what both channels share (Mid) or where they differ (Side)")
	channel_group({x, y, pair, h}, 1, {.Mid, .Side}, {"Mid", "Side"})
	x += pair + apart
	if icon_button({"undo", 0}, {x, y, h, h}, .Undo, "Undo (Ctrl+Z)", enabled = app.cursor > 0) { undo() }
	x += step
	if icon_button({"redo", 0}, {x, y, h, h}, .Redo, "Redo (Ctrl+Y)", enabled = app.cursor + 1 < len(app.history)) { redo() }
	x += step
	marked := 0
	for i in 0 ..< app.eq.count { if app.multi[i] { marked += 1 } }
	tip = fmt.tprintf("Delete %d selected (Del)", marked) if marked > 1 else "Delete band (Del)"
	if icon_button({"group-delete", 0}, {x, y, h, h}, .Trash, tip, enabled = marked > 0) { delete_selection() }
	x += h

	// View controls, right-aligned with the plot.
	view_button :: proc(id: Id, cell: rl.Rectangle, on: bool, tip: string) -> (pressed: bool, ink: rl.Color) {
		lit_key(id, cell, on)
		if highlight(id, cell, FRAME_RADIUS) { tooltip(tip) }
		return clicked(id, cell), theme.accent if on else theme.muted
	}
	right := header_right(plot) - h
	pressed, ink := view_button({"list", 0}, {right, y, h, h}, !app.list_hidden, "Show or hide the band list")
	if pressed { app.list_hidden = !app.list_hidden }
	icon({right + h / 2, mid}, .List, ink)
	rule(right - (apart + 1) / 2, mid - 9, mid + 9)

	width := snap(84)
	right -= apart + width
	@(static, rodata) ranges := []f64{6, 12, 20, 24}
	labels := make([]string, len(ranges), context.temp_allocator)
	for v, i in ranges { labels[i] = fmt.tprintf("±%.0f dB", v) }
	explain({right, y, width, h}, "How many dB the graph shows")
	if choice, _ := dropdown({"range", 0}, {right, y, width, h}, fmt.tprintf("±%.0f dB", app.graph.range_db), labels, boxed = true); choice >= 0 {
		app.graph.range_db = ranges[choice]
	}

	right -= step
	pressed, ink = view_button({"all-curves", 0}, {right, y, h, h}, app.graph.all_curves, "Show each band's curve")
	if pressed { app.graph.all_curves = !app.graph.all_curves }
	icon({right + h / 2, mid}, .Curves, ink)

	right -= step
	pressed, ink = view_button({"spectrum", 0}, {right, y, h, h}, app.spectrum, "Show the spectrum of what is playing")
	if pressed { app.spectrum = !app.spectrum }
	for height, i in ([4]f32{6, 13, 9, 14}) {
		rl.DrawRectangleRec(on_pixels({right + h / 2 - 7 + f32(i) * 4, mid + 7 - height, 2, height}), ink)
	}

	right -= step
	pressed, ink = view_button({"meters", 0}, {right, y, h, h}, app.meters_open, "Stereo image and history (G)")
	if pressed { toggle_meters() }
	centre := rl.Vector2{right + h / 2, mid}
	rl.DrawPolyLinesEx(centre, 4, 8, 0, 1.5, ink)
	rl.DrawLineEx(centre - {1.5, 3.5}, centre + {1.5, 3.5}, 1.5, ink)

	right -= step
	recording := audio.recording(app.engine)
	tip = fmt.tprintf("Stop recording (R). %s so far", format_length(audio.recording_seconds(app.engine))) if recording else "Record what plays, after EQ and before the volume (R)"
	pressed, _ = view_button({"record", 0}, {right, y, h, h}, false, tip)
	if pressed { toggle_recording() }
	rl.DrawCircleV({right + h / 2, mid}, 5, theme.danger if recording else theme.muted)
	if recording { rl.DrawRing({right + h / 2, mid}, 7.5, 9, 0, 360, 32, theme.danger) }

	// Target, over the middle of the graph unless the window is too narrow for that.
	loaded := app.target != nil
	label := filepath.stem(app.target_path) if loaded else "Choose target"
	w := min(text_width(label) + (56 if loaded else 42), right - x - 2 * apart)
	t := rl.Rectangle{clamp(plot.x + (plot.width - w) / 2, x + apart, right - apart - w), y, w, h}
	clear := rl.Rectangle{t.x + w - 25, mid - 11, 22, 22}
	hot := !(loaded && hovered(clear)) && (hovered(t) || ui.active == Id{"target", 0})
	warm := warmth({"target", 0}, hot)
	sunken(t, 7, warm)
	visible := loaded && shown(.Target)
	icon({t.x + 14, mid}, .Eye if visible else (.Eye_Off if loaded else .File_Up), theme.muted)
	text_fitted({t.x + 30, y, w - (54 if loaded else 40), h}, label, theme.text if visible else rl.ColorLerp(theme.muted, theme.text, warm))
	if loaded {
		if icon_button({"target-clear", 0}, clear, .Close, "Remove target", size = 14) { unload_target() }
	}
	if hot { tooltip(fmt.tprintf("%s %s", "Hide" if visible else "Show", label) if loaded else "Load the curve that Auto-EQ should aim for") }
	if clicked({"target", 0}, t) { if loaded { app.hidden ~= {.Target} } else { open_target() } }

	legend({r.x + 21, r.y + 51, r.width, 26}, plot)
}

@(private="file")
legend :: proc(r: rl.Rectangle, plot: rl.Rectangle) {
	mid := r.y + r.height / 2
	readout_left := draw_readout(r, plot)
	x := r.x
	// Left out when it would run into the readout; the controls show the same state.
	entry_fits :: proc(x, limit: f32, label: string) -> bool { return x + text_width(label) + 25 <= limit }
	entry :: proc(x: ^f32, r: rl.Rectangle, limit: f32, label: string, color: rl.Color) {
		if !entry_fits(x^, limit, label) { return }
		mid := r.y + r.height / 2
		rl.DrawRectangleRec({x^, mid - 1, 18, 2}, color)
		text({x^ + 25, r.y, 120, r.height}, label, color)
		x^ += text_width(label) + 43
	}
	// Shows or hides a curve by a click on its label, which is drawn afterwards.
	toggled :: proc(kind: Curve_Kind, r: rl.Rectangle, name: string) {
		if highlight({"legend", int(kind)}, r) { tooltip(fmt.tprintf("%s %s", "Hide" if shown(kind) else "Show", name)) }
		if clicked({"legend", int(kind)}, r) { app.hidden ~= {kind} }
	}
	if app.measurement != nil {
		visible := shown(.Measurement)
		name := filepath.stem(app.measurement_path)
		w := min(text_width(name), 176)
		toggled(.Measurement, {x - 4, r.y, w + 35, r.height}, name)
		icon({x + 10, mid}, .Eye if visible else .Eye_Off, theme.result if visible else theme.faint)
		text_fitted({x + 25, r.y, w + 1, r.height}, name, theme.result if visible else theme.faint)
		x += w + 32
		if icon_button({"measurement-clear", 0}, {x, mid - 11, 22, 22}, .Close, "Remove measurement", size = 14) { unload_measurement() }
		x += 31
		rule(x, r.y, r.y + r.height)
		x += 16
		original := "Original L, R" if app.right != nil else "Original"
		if entry_fits(x, readout_left - 16, original) { toggled(.Original, {x - 6, r.y, text_width(original) + 37, r.height}, "the original curve") }
		entry(&x, r, readout_left - 16, original, theme.original if visible && shown(.Original) else theme.faint)
	}
	if app.bounds[0] != nil {
		toggled(.Bounds, {x - 6, r.y, text_width("Bounds") + 37, r.height}, "the preference bounds")
		swatch := rl.Rectangle{x, mid - 5, 18, 10}
		rounded(swatch, fade(theme.muted, 0.3 if shown(.Bounds) else 0.1), 2)
		outline(swatch, fade(theme.muted, 0.7 if shown(.Bounds) else 0.3), 2)
		x += 25
		text({x, r.y, 60, r.height}, "Bounds", theme.text if shown(.Bounds) else theme.faint)
		x += text_width("Bounds") + 10
		explain({x, r.y, 66, r.height}, "Move the bounds up or down")
		number_field({"bounds-offset", 0}, {x, r.y, 66, r.height}, &app.bounds_offset, -dsp.GAIN_MAX, dsp.GAIN_MAX, .Decibels)
		x += 70
		if icon_button({"bounds-clear", 0}, {x, mid - 11, 22, 22}, .Close, "Remove bounds", size = 14) { unload_bounds() }
		x += 34
	}
	if len(app.overlays) > 0 {
		label := fmt.tprintf("Compared: %d", len(app.overlays))
		items := make([dynamic]string, context.temp_allocator)
		append(&items, "Add a headphone…", "Hide all" if shown(.Compared) else "Show all")
		for o in app.overlays { append(&items, fmt.tprintf("Remove %s", filepath.stem(o.path))) }
		w := text_width(label) + 36
		if choice, _ := dropdown({"overlays", 0}, {x - 8, r.y, w, r.height}, label, items[:], divider = 2); choice == 0 {
			open_overlay()
		} else if choice == 1 {
			app.hidden ~= {.Compared}
		} else if choice > 1 && choice - 2 < len(app.overlays) {
			remove_overlay(choice - 2)
		}
		x += w + 8
	}
	if dsp.impulse_loaded(&app.impulse) { entry(&x, r, readout_left - 16, "Precise filter" if app.precise else "Convolution", theme.tone) }
	if app.compare.enabled && !app.compare.only_change { entry(&x, r, readout_left - 16, "Reference", theme.muted) }
	if channel := result_channel(); channel != .Both && app.eq.count > 0 {
		start := x
		entry(&x, r, readout_left - 16, "Result for Mid" if channel == .Mid else "Result for Side", theme.result)
		if hovered({start, r.y, x - start, r.height}) {
			tooltip("Sound that is the same in both channels, such as vocals" if channel == .Mid else "Sound that differs between the channels, such as width and reverb")
		}
	}
	if x == r.x && app.eq.count == 0 {
		text_fitted({x, r.y, readout_left - x - 16, r.height}, "Double-click the graph to add a band, or drop a preset, measurement or .wav here", theme.faint, .Small)
	}
}

// The level under the pointer, or else at the selected band, before and after EQ.
@(private="file")
draw_readout :: proc(r: rl.Rectangle, plot: rl.Rectangle) -> (left: f32) {
	right := header_right(plot)
	left = right
	mouse := rl.GetMousePosition()
	freq: f64
	switch {
	case !ui.blocked && !ui.menu_open && rl.CheckCollisionPointRec(mouse, plot): freq = graph_freq(plot, mouse.x)
	case app.selected >= 0: freq = app.eq.bands[app.selected].freq
	case: return
	}
	before, after := level_at(1 if app.channel == .Right else 0, freq)
	x := right - 62
	text({x, r.y, 62, r.height}, format_number(after, .Decibels) if after > -99 else "−∞ dB", theme.result, .Body, .Right)
	x -= 18
	if app.measurement != nil && shown(.Measurement) {
		icon({x + 6, r.y + r.height / 2}, .Arrow_Right, theme.muted, 14)
		x -= 44
		shown := format_number(before, .Decibels)
		text({x, r.y, 40, r.height}, shown[:len(shown) - len(" dB")], theme.original, .Body, .Right)
		x -= 4
	}
	rule(x + 4, r.y + 6, r.y + r.height - 6)
	x -= 76
	text({x, r.y, 68, r.height}, format_number(freq, .Hertz), theme.text, .Body, .Right)
	return x
}

// ---- Band list ----

band_list :: proc(r: rl.Rectangle) {
	back := rl.Rectangle{r.x + GAP / 2, r.y, r.width - 1.5 * GAP, r.height - GAP / 2}
	module(back, theme.side)
	module_head(back, 54)
	r := r
	r.x += 3
	r.height -= GAP
	text({r.x + 18, r.y + 12, 60, 30}, "Bands", theme.text, .Title)
	text({r.x + 26 + text_width("Bands", .Title), r.y + 13, 40, 30}, fmt.tprint(app.eq.count), theme.muted)
	add := rl.Rectangle{r.x + r.width - 90, r.y + 12, 72, 30}
	key(add, lit(theme.field, warmth({"add", 0}, hovered(add) || ui.active == Id{"add", 0})), 7, ui.active == Id{"add", 0})
	icon({add.x + 15, add.y + 15}, .Plus, theme.accent, 14)
	text({add.x + 30, add.y, 40, 30}, "Add")
	explain(add, "Add a band. A double-click on the graph adds one there")
	if clicked({"add", 0}, add) { add_band(1000, 0) }

	sort := rl.Rectangle{add.x - 36, add.y, 30, 30}
	sortable := app.eq.count > 1
	if sortable {
		if highlight({"sort", 0}, sort) { tooltip("Sort by frequency") }
		if clicked({"sort", 0}, sort) { sort_bands() }
	}
	arrows := theme.muted if sortable else fade(theme.faint, 0.45)
	for side in ([2]f32{-1, 1}) {
		centre := rl.Vector2{sort.x + 15 + side * 3.5, sort.y + 15}
		rl.DrawLineEx(centre - {0, 6}, centre + {0, 6}, 1.5, arrows)
		for wing in ([2]f32{-3, 3}) { rl.DrawLineEx(centre + {0, side * 6}, centre + {wing, side * 3}, 1.5, arrows) }
	}

	lock := rl.Rectangle{sort.x - 34, add.y, 30, 30}
	lit_key({"lock", 0}, lock, app.locked)
	if highlight({"lock", 0}, lock) { tooltip("Unlock the bands" if app.locked else "Lock the bands against changes by mouse") }
	if clicked({"lock", 0}, lock) { app.locked = !app.locked }
	tint := theme.accent if app.locked else theme.muted
	hinge := rl.Vector2{lock.x + (15 if app.locked else 19), lock.y + 13}
	rl.DrawRing(hinge, 3, 4.5, 180, 360, 16, tint)
	rounded({lock.x + 9, lock.y + 14, 12, 8}, tint, 1.5)

	list := rl.Rectangle{r.x + 1, r.y + 77, r.width - 12, r.height - 77}
	if app.eq.count == 0 {
		top := list.y + max((list.height - 130) / 2 - 20, 0)
		centre := rl.Vector2{list.x + list.width / 2, top + 24}
		raised_disc(centre, 24, theme.field)
		icon(centre, .Curves, theme.accent)
		text({list.x, top + 64, list.width, 22}, "No bands yet", theme.text, .Body, .Center)
		text({list.x, top + 88, list.width, 20}, "Double-click the graph, or press Add.", theme.muted, .Small, .Center)
		return
	}
	for column in ([4]struct { x: f32, label: string }{{53, "CH"}, {130, "Hz"}, {194, "dB"}, {248, "Q"}}) {
		text({r.x + column.x - 20, r.y + 55, 40, 20}, column.label, theme.muted, .Small, .Center)
	}
	explain({r.x + 228, r.y + 55, 40, 20}, Q_TIP)

	FADE :: 28 // rows disappear over this distance where the list goes on
	overflow := max(0, f32(app.eq.count) * BAND_ROW - list.height)
	if hovered(list) { app.list_scroll -= rl.GetMouseWheelMove() * BAND_ROW }
	if app.selected != app.list_selected {
		app.list_selected = app.selected
		top := f32(app.selected) * BAND_ROW
		if app.selected >= 0 { app.list_scroll = clamp(app.list_scroll, top + BAND_ROW - list.height + FADE, top - FADE) }
	}
	app.list_scroll = clamp(app.list_scroll, 0, overflow)

	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	remove := -1
	blocked := ui.blocked
	ui.blocked ||= !hovered(list) // rows scrolled under the header take no input
	for i in 0 ..< app.eq.count {
		row := rl.Rectangle{r.x + 7, list.y + f32(i) * BAND_ROW - app.list_scroll, r.width - 25, BAND_ROW}
		if row.y + row.height < list.y || row.y > list.y + list.height { continue }
		if band_row(row, i) { remove = i }
	}
	ui.blocked = blocked
	above, below := min(app.list_scroll / FADE, 1), min((overflow - app.list_scroll) / FADE, 1)
	if above > 0 { fade_out({r.x + 6, list.y, r.width - 23, FADE}, back, theme.side, above, up = true) }
	if below > 0 { fade_out({r.x + 6, list.y + list.height - FADE, r.width - 23, FADE}, back, theme.side, below) }
	rl.EndScissorMode()
	if overflow > 0 { scroll_bar({"list-scroll", 0}, r.x + r.width - 16, list.y + 2, list.height - 6, overflow, &app.list_scroll) }
	if remove >= 0 { remove_band(remove) }
}

@(private="file")
band_row :: proc(r: rl.Rectangle, i: int) -> (remove: bool) {
	b := &app.eq.bands[i]
	color := band_color(b^)
	hot := hovered(r)
	if hot { app.pointed_now = i }
	selected := i == app.selected || app.multi[i]
	warm := warmth({"band-row", i}, hot || i == app.pointed)
	face := inset(r, 0, 1) // keeps the edges of selected neighbours apart
	if selected {
		raised(face, tinted(color), 6)
		outline(face, fade(color, 0.28), 6)
		rounded({r.x + 1, r.y + 6, 2.5, r.height - 12}, color, 1)
	} else {
		if i % 2 == 0 { rounded(face, fade(theme.bg, 0.45), 6) }
		if warm > 0 { rounded(face, fade(theme.muted, 0.09 * warm), 6) }
	}
	if hot && rl.IsMouseButtonPressed(.LEFT) {
		if rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT) { app.multi[i] = !app.multi[i] } else { select_band(i) }
	}

	left := r.x - 7
	y, h := r.y + 4, r.height - 8
	mid := r.y + r.height / 2
	text({left + 18, y, 28, h}, fmt.tprintf("%02d", i + 1), color, .Body, .Center)

	channel := rl.Rectangle{left + 43, mid - 11, 21, 22}
	if highlight({"band-channel", i}, channel) { tooltip("Channel: linked, left, right, mid or side") }
	if clicked({"band-channel", i}, channel) { b.channel = dsp.Channel((int(b.channel) + 1) % len(dsp.Channel)) }
	if b.channel == .Both { icon({left + 53, mid}, .Link, theme.muted, 14) } else {
		text(channel, CHANNEL_NAMES[b.channel], theme.accent, .Body, .Center)
	}

	type := rl.Rectangle{left + 66, y, 29, h}
	if highlight({"band-type", i}, type) { tooltip(fmt.tprintf("%s. Click for the next type%s", TYPE_NAMES[b.type], ". The dot marks a dynamic band" if b.is_dynamic else "")) }
	if clicked({"band-type", i}, type) { band_set_type(b, dsp.Filter_Type((int(b.type) + 1) % len(dsp.Filter_Type))) }
	rl.DrawRectangleRec({type.x + 2, mid, type.width - 4, 1}, theme.border)
	draw_filter_shape(inset(type, 2, 0), b.type, 5 if b.gain >= 0 || !dsp.has_gain(b.type) else -5, b.q, color, 1.5)
	if b.is_dynamic { rl.DrawCircleV({type.x + type.width - 4, type.y + 7}, 2, color) }

	number := theme.text if b.enabled else theme.faint
	if number_field({"band-freq", i}, {left + 96, y, 68, h}, &b.freq, dsp.FREQ_MIN, dsp.FREQ_MAX, .Hertz, number, boxed = false) { select_band(i) }
	if !dsp.has_gain(b.type) { text({left + 165, y, 58, h}, fmt.tprintf("%d/oct", (b.steeper + 1) * 12) if dsp.can_steepen(b.type) else "–", theme.muted, .Small, .Center) } else if number_field({"band-gain", i}, {left + 165, y, 58, h}, &b.gain, -dsp.GAIN_MAX, dsp.GAIN_MAX, .Decibels, number, boxed = false) { select_band(i) }
	if number_field({"band-q", i}, {left + 226, y, 44, h}, &b.q, dsp.Q_MIN, dsp.Q_MAX, .Plain, theme.muted if b.enabled else theme.faint, boxed = false) { select_band(i) }

	if icon_button({"band-on", i}, {left + 270, mid - 11, 20, 22}, .Power, "Turn off" if b.enabled else "Turn on", color if selected else (theme.muted if b.enabled else fade(theme.faint, 0.6)), size = 13) {
		b.enabled = !b.enabled
	}
	if bin := warmth({"band-bin", i}, hot || selected); bin > 0 {
		emerge(bin)
		remove = icon_button({"band-remove", i}, {left + 291, mid - 11, 20, 22}, .Trash, "Delete", size = 13)
	}
	return
}

// `height` is the signed rise in pixels.
draw_filter_shape :: proc(r: rl.Rectangle, type: dsp.Filter_Type, height: f32, q: f64, color: rl.Color, thickness: f32) {
	points: [25]rl.Vector2
	width := 2.5 + 1.6 * clamp(f32(q), 0.5, 6)
	for &p, i in points {
		t := 2 * f32(i) / (len(points) - 1) - 1 // -1 ..= 1
		level: f32
		switch type {
		case .Peak:       level = math.exp(-t * t * width)
		case .Low_Shelf:  level = -math.tanh(t * 5)
		case .High_Shelf: level = math.tanh(t * 5)
		case .High_Pass:  level = 0.8 - 2.6 * math.exp(-(t + 1) * 3)
		case .Low_Pass:   level = 0.8 - 2.6 * math.exp((t - 1) * 3)
		case .Notch:      level = 0.8 - 2.6 * math.exp(-t * t * 20)
		}
		p = {r.x + r.width * (t + 1) / 2, r.y + r.height / 2 - level * height}
	}
	rl.DrawSplineLinear(raw_data(points[:]), len(points), thickness, color)
}

// ---- Bottom dock ----

DESIGN_WIDTH :: 1400 // the window width at which the dock has no slack

bottom_dock :: proc(r: rl.Rectangle) {
	// Slack goes to the gaps and the level sliders; a shortage comes out of the
	// reference menu first, then the sliders.
	slack := r.width - DESIGN_WIDTH
	gap := clamp(slack / 12, 0, 22)
	shrink := clamp(-slack, 0, 36)
	slider := 137 + slack - 8 * gap + shrink

	top, row1, row2 := r.y + 12, r.y + 59, r.y + 88
	// Where one module ends and the next begins.
	ends := [6]f32{0 = r.x + GAP / 2, 5 = r.x + r.width - GAP / 2}
	ends[1] = r.x + 2 * gap + 193
	ends[2] = ends[1] + 2 * gap + 330
	ends[3] = ends[2] + 2 * gap + 299 - shrink
	ends[4] = r.x + r.width - gap - 189
	for end, i in ends[1:] {
		area := rl.Rectangle{ends[i] + GAP / 2, r.y + GAP / 2, end - ends[i] - GAP, r.height - GAP}
		module(area, theme.dock)
		if i < 4 { module_head(area) } // the last one has no title
	}

	chain(r.x + gap + 4, top, row1, row2)
	shape(ends[1] + gap, r.y)
	compare(ends[2] + gap, r.y, 158 - shrink)
	levels(ends[3] + gap, r.y, slider)
	monitor_buttons(ends[4], r.y)
}

@(private="file")
heading :: proc(x, y, w: f32, title: string, color := rl.Color{}, align := Align.Left) {
	text({x, y + 10, w, 20}, title, color if (color != {}) else theme.muted, .Label, align)
}

@(private="file")
chain :: proc(x, top, row1, row2: f32) {
	heading(x + 15, top - 12, 100, "CHAIN")
	on := 0
	for insert in app.inserts { if insert.on { on += 1 } }
	link := rl.Rectangle{x + 98, top - 2, 78, 20}
	explain(link, "VST 3 plugins before the EQ")
	highlight({"plugins", 0}, link)
	text(link, "Plugins" if on == 0 else counted(on, "plugin"), theme.accent if on > 0 else theme.muted, .Small, .Center)
	if clicked({"plugins", 0}, link) { open_plugins() }
	row :: proc(index: int, x, mid: f32, id: Id, glyph: Icon, label: string, on: bool) -> (area: rl.Rectangle, power: bool) {
		area = {x + 11, mid - 13, 142, 26}
		highlight(id, area)
		icon({x + 24, mid}, glyph, theme.accent if on else theme.muted)
		text_fitted({x + 42, mid - 13, 94, 26}, label)
		if index == 0 { icon({x + 141, mid}, .Chevron_Down, theme.muted, 14) } // only this row opens a menu
		power = icon_button({"chain-power", index}, {x + 154, mid - 11, 22, 22}, .Power, "Turn off" if on else "Turn on", theme.accent if on else theme.muted, size = 14)
		return
	}

	// Upsampling: the menu offers the rates that the output device accepts.
	factors := make([dynamic]int, context.temp_allocator)
	labels := make([dynamic]string, context.temp_allocator)
	append(&factors, 1); append(&labels, "Off")
	for factor := 2; factor <= 16; factor *= 2 {
		if factor_supported(factor) { append(&factors, factor); append(&labels, factor_label(factor)) }
	}
	config := app.output_config
	upsampling := config.factor > 1
	area, power := row(0, x, row1, {"upsampling", 0}, .Waveform, fmt.tprintf("×%d upsampling", config.factor) if upsampling else "Upsampling", upsampling)
	explain(area, "Upsampling: play at a higher sample rate, in exclusive mode")
	current := -1
	for factor, i in factors { if factor == max(config.factor, 1) { current = i } }
	choice, _, _ := menu({"upsampling", 0}, area, labels[:], selected = current)
	if power {
		switch {
		case upsampling:        choice = 0
		case len(factors) == 1: note("This output device accepts no higher sample rate.")
		case:                   choice = 1
		}
	}
	if choice >= 0 && choice < len(factors) {
		config.factor = factors[choice]
		if config.factor > 1 { config.exclusive = true }
		configure_output(config)
	}

	loaded := dsp.impulse_loaded(&app.impulse)
	area, power = row(1, x, row2, {"convolution", 0}, .File_In, "Precise filter" if app.precise else "Convolution", loaded)
	if hovered(area) { tooltip("Made by Auto-EQ; click to load a file instead" if app.precise else app.impulse_path if loaded else "Load an impulse response (.wav)") }
	if clicked({"convolution", 0}, area) || (power && !loaded) { open_impulse() } else if power { unload_impulse() }
}

@(private="file")
shape :: proc(x, y: f32) {
	mid := y + 62
	explain({x + 4, y + 9, 100, 97}, "Contrast: raises or lowers bass and treble together")
	heading(x + 4, y, 100, "CONTRAST", align = .Center)
	centre := rl.Vector2{x + 54, mid}
	drag({"contrast-drag", 0}, {centre.x - 34, mid - 20, 68, 40}, &app.eq.contrast, -dsp.CONTRAST_MAX, dsp.CONTRAST_MAX, 0.1)
	warm := warmth({"contrast-drag", 0}, hovered({centre.x - 34, mid - 20, 68, 40}) || ui.active == Id{"contrast-drag", 0})
	for side in ([2]f32{-1, 1}) {
		points: [21]rl.Vector2
		for &p, i in points {
			t := f32(i) / 10 - 1
			p = {centre.x + t * 27, centre.y + side * 15 * math.smoothstep(f32(0.15), 1, abs(t))}
		}
		rl.DrawSplineLinear(raw_data(points[:]), len(points), 1.4, fade(theme.muted, 0.6 + 0.4 * warm))
	}
	bend: [21]rl.Vector2
	for &p, i in bend {
		t := f32(i) / 10 - 1
		p = {centre.x + t * 27, centre.y - f32(app.eq.contrast / dsp.CONTRAST_MAX) * 15 * math.smoothstep(f32(0.15), 1, abs(t))}
	}
	if warm > 0 { rl.DrawSplineLinear(raw_data(bend[:]), len(bend), 6, fade(theme.accent, 0.25 * warm)) }
	rl.DrawSplineLinear(raw_data(bend[:]), len(bend), 1.8, theme.accent)
	for end in ([2]rl.Vector2{bend[0], bend[len(bend) - 1]}) { grip(end, 5, theme.accent, warm, ui.active == Id{"contrast-drag", 0}) }
	number_field({"contrast", 0}, {x + 10, y + 82, 88, 24}, &app.eq.contrast, -dsp.CONTRAST_MAX, dsp.CONTRAST_MAX, .Decibels, boxed = false)

	explain({x + 104, y + 9, 92, 97}, "Tilt: up for more treble and less bass, down for the reverse")
	heading(x + 100, y, 100, "TILT", align = .Center)
	centre.x = x + 150
	drag({"tilt-drag", 0}, {centre.x - 34, mid - 20, 68, 40}, &app.eq.tilt, -dsp.TILT_MAX, dsp.TILT_MAX, 0.02)
	warm = warmth({"tilt-drag", 0}, hovered({centre.x - 34, mid - 20, 68, 40}) || ui.active == Id{"tilt-drag", 0})
	marks := fade(theme.muted, 0.6 + 0.4 * warm)
	rl.DrawRing(centre, 25.5, 27, -36, 36, 16, marks)
	rl.DrawRing(centre, 25.5, 27, 144, 216, 16, marks)
	for i in -3 ..= 3 { if i != 0 { rl.DrawRectangleRec({centre.x - 3, centre.y + f32(i) * 5, 6, 1}, marks) } }
	angle := f32(app.eq.tilt / dsp.TILT_MAX) * 0.55
	arm := rl.Vector2{math.cos(angle), -math.sin(angle)} * 26
	if warm > 0 { rl.DrawLineEx(centre - arm, centre + arm, 6, fade(theme.accent, 0.25 * warm)) }
	rl.DrawLineEx(centre - arm, centre + arm, 1.8, theme.accent)
	grip(centre, 6.5, theme.accent, warm, ui.active == Id{"tilt-drag", 0})
	number_field({"tilt", 0}, {x + 100, y + 82, 100, 24}, &app.eq.tilt, -dsp.TILT_MAX, dsp.TILT_MAX, .Octave_Slope, boxed = false)

	heading(x + 208, y, 109, "RANGE", align = .Center)
	box := rl.Rectangle{x + 208, y + 54, 109, 39}
	@(static, rodata) tips := [dsp.Tilt_Range]string{.Full = "Tilt the full range", .Broad = "Tilt a broad range", .Mid = "Tilt the midrange"}
	cells := even_cells(box, len(dsp.Tilt_Range))
	pressed, over := switch_cells({"tilt-range", 0}, box, cells, int(app.eq.tilt_range), theme.accent)
	if pressed >= 0 { app.eq.tilt_range = dsp.Tilt_Range(pressed) }
	if over >= 0 { tooltip(tips[dsp.Tilt_Range(over)]) }
	for range, i in dsp.Tilt_Range {
		cell, on := cells[i], app.eq.tilt_range == range
		// Outside its span the tilt levels off.
		reaches := [dsp.Tilt_Range]f32{.Full = 1, .Broad = 0.65, .Mid = 0.35}
		reach := reaches[range]
		m := rl.Vector2{cell.x + cell.width / 2, cell.y + cell.height / 2}
		a, b := rl.Vector2{-12 * reach, 7}, rl.Vector2{12 * reach, -7}
		line := [4]rl.Vector2{m + {-12.5, 7}, m + a, m + b, m + {12.5, -7}}
		rl.DrawSplineLinear(raw_data(line[:]), len(line), 1.8, theme.accent if on else theme.muted)
	}
}

@(private="file")
compare :: proc(x, y, menu_width: f32) {
	c := &app.compare
	heading(x + 16, y, 80, "COMPARE")
	if c.enabled && icon_button({"compare-close", 0}, {x + 84, y + 10, 20, 20}, .Close, "Stop comparing (B)", size = 13) { toggle_comparison() }

	r := rl.Rectangle{x + 18, y + 47, 87, 54}
	hot := hovered(r)
	if hot { tooltip("Switch between your EQ (A) and the reference (B)") }
	if clicked({"compare", 0}, r) {
		c.listen_b = !c.listen_b if c.enabled else true
		c.enabled = true
	}
	// A plain key until a comparison lights it.
	lamp_on, down := lit_up({"compare", 0}, c.enabled), ui.active == Id{"compare", 0}
	ink := theme.accent_ink if lamp_on > 0.4 else theme.text // a blend would vanish against the half-lit key
	if lamp_on < 1 { key(r, theme.field, 8, down) }
	if lamp_on > 0 {
		emerge(lamp_on)
		glow(r, 8, theme.accent_fill)
		lamp_key(r, 8, down)
	}
	tint_fill({"compare", 0}, r, 8)
	for side in ([2]f32{-1, 1}) {
		points: [25]rl.Vector2
		for &p, i in points {
			t := f32(i) / 12 - 1
			p = {r.x + 43.5 + t * 32, r.y + 15 + side * 6.5 * math.sin(t * math.PI) * (1 - t * t * 0.4)}
		}
		// The curve being heard stands out while comparing.
		heard := !c.enabled || (side > 0) == c.listen_b
		rl.DrawSplineLinear(raw_data(points[:]), len(points), 1.6, fade(ink, 1 if heard else 0.35))
	}
	parts := [3]string{"A", "/", "B"}
	left := r.x + (r.width - text_width("A/B", .Logo)) / 2
	for part, i in parts {
		heard := !c.enabled || i == 1 || (i == 2) == c.listen_b
		text({left, r.y + 24, 20, 28}, part, fade(ink, 1 if heard else 0.35), .Logo)
		left += text_width(part, .Logo)
	}

	menu_x := x + 118
	@(static, rodata) items := []string{"No EQ", "Current settings", "Change only", "Blind test…"}
	explain({menu_x, y + 45, menu_width + 6, 26}, "What B plays: no EQ, a copy of your current settings, or only what your EQ adds and takes away. The blind test shows whether you can tell B from A")
	choice, _ := dropdown({"reference", 0}, {menu_x, y + 45, menu_width + 6, 26}, c.reference_name if c.reference_name != "" else items[0], items, divider = 3)
	switch choice {
	case 0: set_reference({auto_preamp = true}, "")
	case 1: set_reference(app.eq, "Snapshot")
	case 2:
		set_reference({auto_preamp = true}, items[2])
		c.only_change = true
	case 3: open_blind()
	}
	rl.DrawRectangleRec({menu_x + 6, y + 73, menu_width, 1}, theme.border)
	match := rl.Rectangle{menu_x + 6, y + 76, 70, 24}
	small_switch({"match", 0}, match, &c.match, "Match", "Make A and B equally loud, turning both down if one would clip. Not used for Change only")
	if c.match { explain({menu_x + menu_width - 46, y + 76, 52 + NUMBER_PAD, 24}, "Extra level for B, on top of the match") }
	number_field({"offset", 0}, {menu_x + menu_width - 46, y + 76, 52 + NUMBER_PAD, 24}, &c.offset, -12, 12, .Decibels, enabled = c.match, boxed = false, align = .Right)
}

@(private="file")
levels :: proc(x, y, slider: f32) {
	heading(x + 16, y, 80, "LEVELS")
	value_x := x + 87 + slider + 4

	auto := rl.Rectangle{value_x + 4, y + 10, 72, 20}
	if small_switch({"auto", 0}, auto, &app.eq.auto_preamp, "Auto", "Set the trim so that boosts cannot clip") { app.eq.preamp = app.preamp_db } // manual starts from the current level

	ahr := rl.Rectangle{x + 87, y + 10, slider + 4, 20}
	label, tip := "AHR", "Automatic headroom: turns the output down only when it would clip, and holds that level"
	if reduction := audio.engine_headroom_db(app.engine); reduction < -0.05 {
		amount := format_number(reduction, .Decibels)
		full := fmt.tprintf("AHR %s", amount)
		// In a narrow window it would run into Auto.
		if SMALL_SWITCH + text_width(full) <= ahr.width { label = full } else { tip = fmt.tprintf("%s. Now %s", tip, amount) }
	}
	small_switch({"ahr", 0}, ahr, &app.monitor.headroom, label, tip)

	// Clear of the handle at the end of its slider.
	VALUE :: 70 + NUMBER_PAD
	field_x := value_x + 6

	manual := !app.eq.auto_preamp
	row := value_x + 76 + NUMBER_PAD - (x + 16)
	explain({x + 16, y + 47, row, 24}, "Trim: the level of the EQ. Lower it to make room for boosts" if manual else "Trim: Auto sets it. Turn Auto off to set it yourself")
	text({x + 16, y + 47, 60, 24}, "Trim")
	trim := app.preamp_db
	changed := ruler({"trim-ruler", 0}, {x + 87, y + 49, slider, 20}, &trim, -24, 12, theme.bands[4], manual)
	changed |= number_field({"preamp", 0}, {field_x, y + 47, VALUE, 24}, &trim, -60, 12, .Decibels, enabled = manual, boxed = false, align = .Right)
	if changed { app.eq.preamp = trim }

	explain({x + 16, y + 76, row, 24}, "Volume: how loud EQ plays")
	text({x + 16, y + 76, 60, 24}, "Volume")
	wedge({"volume-wedge", 0}, {x + 87, y + 79, slider, 18}, &app.volume_db, -60, 0, theme.accent)
	number_field({"volume", 0}, {field_x, y + 76, VALUE, 24}, &app.volume_db, -80, 0, .Decibels, boxed = false, align = .Right)

	// Balance
	centre := rl.Vector2{value_x + 118, y + 65}
	balance := &app.monitor.balance_db
	explain({centre.x - 32, y + 9, 64, 99}, "Balance: up turns the left side down, down turns the right side down")
	number_field({"balance", 0}, {centre.x - 32, y + 9, 64, 22}, balance, -12, 12, .Decibels, boxed = false)
	knob({"balance-knob", 0}, centre, 19, balance, -12, 12, 0, .Linear, theme.accent)
	heading(centre.x - 30, y + 78, 60, "BAL", align = .Center)
}

@(private="file")
monitor_buttons :: proc(x, y: f32) {
	circle :: proc(id: Id, centre: rl.Vector2, on: bool, tip: string) -> (pressed: bool, ink: rl.Color) {
		pressed = round_button(id, centre, 17, on, theme.tone, tip)
		return pressed, rl.ColorLerp(theme.muted, theme.tone, lit_up(id, on))
	}
	centre := rl.Vector2{x + 35, y + 38} // level with the buttons beside them
	pressed, ink := circle({"tone-open", 0}, centre, app.tone_open, "Find peaks and dips with a tone (T)")
	icon(centre, .Search, ink)
	if pressed { toggle_tone_panel() }
	centre.y = y + 80
	pressed, ink = circle({"crossfeed", 0}, centre, app.monitor.crossfeed, "Crossfeed: lets each ear hear a little of the other side")
	text({centre.x - 18, centre.y - 18, 36, 36}, "XF", ink, .Label, .Center)
	if pressed { app.dialog = .Crossfeed }

	big :: proc(id: Id, r: rl.Rectangle, label: string, on: bool, tint: rl.Color, tip: string) -> bool {
		if hovered(r) { tooltip(tip) }
		pressed := button(id, r, "", on, tint)
		width := text_width(label) + 20
		left := r.x + (r.width - width) / 2
		t := lit_up(id, on)
		color := rl.ColorLerp(theme.text, tint, t)
		if id.name == "mute" { lamp({left + 5, r.y + r.height / 2}, rl.ColorLerp(theme.faint, tint, t), on) }
		else { icon({left + 5, r.y + r.height / 2}, .Power, color, 13) }
		text({left + 20, r.y, width, r.height}, label, color)
		return pressed
	}
	if big({"mute", 0}, {x + 68, y + 21, 105, 34}, "Mute", app.monitor.mute, theme.danger, "Mute (M)") { app.monitor.mute = !app.monitor.mute }
	if big({"bypass", 0}, {x + 68, y + 63, 105, 34}, "Bypass", app.bypass, theme.warn, "Bypass the EQ (Space)") { toggle_bypass() }
}

@(private="file")
factor_label :: proc(factor: int) -> string {
	return fmt.tprintf("×%d · %v kHz", factor, f64(source_rate() * factor) / 1000)
}

// One label per Filter_Length, in order.
filter_labels :: proc() -> []string {
	labels := make([]string, len(audio.Filter_Length), context.temp_allocator)
	for length in audio.Filter_Length {
		taps := audio.FILTER_TAPS[length]
		seconds := f64(taps) / 2 / max(f64(source_rate()), 1)
		delay := fmt.tprintf("%.1f s", seconds) if seconds >= 1 else fmt.tprintf("%.0f ms", seconds * 1000)
		total := taps * app.output_config.factor
		size := fmt.tprintf("%.2fM", f64(total) / 1e6) if total >= 1_000_000 else fmt.tprintf("%dk", total / 1000)
		if source_rate() == 0 { labels[int(length)] = fmt.tprintf("%v · %s taps", length, size); continue }
		labels[int(length)] = fmt.tprintf("%v · %s taps · %s delay", length, size, delay)
	}
	return labels
}

// ---- Listening ----

LISTEN_HEIGHT :: 38 + GAP

// Which output plays, what is heard, how loud the music is, and quick changes of the volume.
listen_row :: proc(area: rl.Rectangle) {
	r := inset(area, GAP, GAP / 2)
	module(r, theme.dock)
	ui.narrow = true
	defer ui.narrow = false
	H :: 28
	y := r.y + (r.height - H) / 2

	x := r.x + 11
	OUTPUT :: 124
	output_menu({x, y, OUTPUT, H})
	x += OUTPUT + 14
	WIDTH :: 268
	explain({x, y, WIDTH, H}, "What you hear: everything, both sides mixed, only what differs between them, or one side alone")
	listen := int(app.monitor.listen)
	// Anything but stereo is easy to forget, so it is lit as a warning.
	if segmented({"listen", 0}, {x, y, WIDTH, H}, &listen, {"Stereo", "Mono", "Sides", "L", "R"}, theme.accent if listen == 0 else theme.warn) { app.monitor.listen = audio.Listen(listen) }
	x += WIDTH

	// Volume, from the right.
	right := r.x + r.width - 8
	DIM, KEY, SPACE :: 58, 66, 6
	right -= DIM
	dim := rl.Rectangle{right, y, DIM, H}
	explain(dim, fmt.tprintf("Turn the volume down by %.0f dB for a moment (D)", -app.monitor.dim_db))
	if button({"dim", 0}, dim, "Dim", app.monitor.dim, theme.warn) { app.monitor.dim = !app.monitor.dim }
	right -= 5
	#reverse for &stored, i in app.volume_keys {
		right -= KEY + SPACE
		cell := rl.Rectangle{right, y, KEY, H}
		if hovered(cell) {
			tooltip(fmt.tprintf("Set the volume to %s (%d). Right-click to store the present volume here", format_number(stored, .Decibels), i + 1))
			if rl.IsMouseButtonPressed(.RIGHT) {
				stored = app.volume_db
				note("Key %d now sets the volume to %s.", i + 1, format_number(stored, .Decibels))
			}
		}
		if button({"volume-key", i}, cell, format_number(stored, .Decibels), abs(app.volume_db - stored) < 0.05) { app.volume_db = stored }
	}

	// Loudness, centred in the space between.
	VALUE, RESET :: 42, 28
	now := audio.engine_loudness(app.engine)
	short_tip := "Loudness of the last 3 seconds after EQ, before the volume, in LUFS"
	turned_down := audio.engine_night_db(app.engine)
	if turned_down < -0.5 { short_tip = fmt.tprintf("%s. Night mode turns it down by %.0f dB now", short_tip, -turned_down) }
	Reading :: struct { label, tip: string, value: f64 }
	readings := [4]Reading{
		{"SHORT TERM", short_tip, now.short},
		{"INTEGRATED", "Loudness since the reset, without the quiet parts, in LUFS. Compare two EQs by it", now.integrated},
		{"RANGE", "How far the quiet and the loud parts lie apart since the reset, in LU", now.range},
		{"TRUE PEAK", "Highest peak since the reset, also between samples, in dBTP. Above 0 it can clip at full volume", now.peak},
	}
	width := f32(RESET)
	for reading in readings { width += text_width(reading.label, .Label) + VALUE }
	next := clamp((right - x - width) / (len(readings) + 2), 8, 22)
	x += max((right - x - width - len(readings) * next) / 2, 0)
	for reading in readings {
		label := text_width(reading.label, .Label)
		explain({x, y, label + VALUE, H}, reading.tip)
		text({x, y, label, H}, reading.label, theme.muted, .Label)
		value, color := "–", theme.muted
		if reading.value > audio.NO_LOUDNESS {
			value, color = fmt.tprintf("%.1f", abs(reading.value)), theme.result
			if reading.value <= -0.05 { value = fmt.tprintf("−%s", value) }
			if reading.label == "SHORT TERM" && turned_down < -0.5 { color = theme.warn }
			if reading.label == "TRUE PEAK" && reading.value > 0 { color = theme.danger }
		}
		text({x + label, y, VALUE, H}, value, color, .Body, .Right) // so that a changing number moves nothing
		x += label + VALUE + next
	}
	if icon_button({"loudness-reset", 0}, {x, y, RESET, H}, .Reset, "Measure from now on", enabled = app.engine.running, size = 14) { audio.engine_loudness_reset(app.engine) }
}

// The three outputs by name, because letters alone say nothing.
@(private="file")
output_menu :: proc(r: rl.Rectangle) {
	id := Id{"output-menu", 0}
	explain(r, "Three setups to switch between, such as headphones and speakers. Each remembers its device, volume and EQ (F2, F3, F4)")
	items := make([dynamic]string, context.temp_allocator)
	append(&items, ..output_labels())
	append(&items, "Stop switching by itself" if app.follow_devices else "Switch when a device is plugged in")
	choice, _, hot := menu(id, r, items[:], selected = app.slot, divider = OUTPUTS)
	sunken(r, 7, warmth(id, hot))
	icon({r.x + 15, r.y + r.height / 2}, .Speaker, theme.muted)
	text({r.x + 29, r.y, r.width - 50, r.height}, fmt.tprintf("Output %s", OUTPUT_NAMES[app.slot]))
	icon({r.x + r.width - 13, r.y + r.height / 2}, .Chevron_Down, theme.muted, 14)
	if choice == OUTPUTS {
		app.follow_devices = !app.follow_devices
		if app.follow_devices { note("EQ switches to an output when its device is plugged in, and back when it is unplugged.") } else { note("EQ stays on the output you choose.") }
	} else if choice >= 0 { switch_output(choice) }
}

// ---- Tone generator ----

TONE_HEIGHT :: 92 + GAP

tone_row :: proc(r: rl.Rectangle) {
	r := r
	r = inset(r, GAP, GAP / 2)
	module(r, theme.dock)
	module_head(r)
	ui.narrow = true
	defer ui.narrow = false
	t := &app.tone
	H :: 30
	mid := r.y + (HEAD + r.height) / 2 // of the part below the titles
	top, row := r.y + 4, mid - H / 2

	caption :: proc(x, y, w: f32, s: string, align := Align.Center) { text({x, y, w, 24}, s, theme.muted, .Label, align) }
	caption(r.x + 11, top, 60, "TONE", .Left)
	play := rl.Vector2{r.x + 36, mid}
	if round_button({"tone", 0}, play, 17, t.on, theme.tone, "Stop the tone" if t.on else "Play the tone", glows = true) { t.on = !t.on }
	icon(play + {0 if t.on else 1, 0}, .Pause if t.on else .Play, theme.tone)

	x := r.x + 66
	next :: proc(x: ^f32, w: f32, r: rl.Rectangle) { x^ += w + 10; rule(x^, r.y + HEAD + 10, r.y + r.height - 10); x^ += 10 }

	// Frequency takes the slack.
	FIXED :: 66 + 120 + 170 + 176 + 130 + 282 + 5 * 20 + 14
	sweep := max(r.width - FIXED, 120)
	explain({x, top, sweep, row + H - top}, "Move the tone to find where a peak or dip begins and ends")
	number_field({"tone-freq", 0}, {x + sweep / 2 - 42, top, 84, 24}, &t.freq, dsp.FREQ_MIN, dsp.FREQ_MAX, .Hertz, boxed = false)
	tone_slider({x + 6, row, sweep - 12, H})
	next(&x, sweep, r)

	pink := t.signal != .Sine
	kind := 1 if pink else 0
	explain({x, top, 120, row + H - top}, "Sine: one pure tone. Pink: noise")
	caption(x, top, 120, "SIGNAL")
	if segmented({"signal", 0}, {x, row, 120, H}, &kind, {"Sine", "Pink"}, theme.tone) { t.signal = .Sine if kind == 0 else .Octave_Noise }
	next(&x, 120, r)

	// Pink_Noise, Octave_Noise and Third_Octave_Noise follow Sine in this order.
	bandwidth := int(t.signal) - 1
	explain({x, top, 170, row + H - top}, "How wide a range the noise covers" if pink else "Only for pink noise")
	caption(x, top, 170, "BANDWIDTH")
	if segmented({"bandwidth", 0}, {x, row, 170, H}, &bandwidth, {"Full", "1 oct", "1/3 oct"}, theme.tone, pink) { t.signal = audio.Signal(bandwidth + 1) }
	next(&x, 170, r)

	channels := [5]dsp.Channel{.Left, .Both, .Right, .Mid, .Side}
	channel := 0
	for c, i in channels { if c == t.channel { channel = i } }
	explain({x, row, 176, H}, "Where the tone plays: left, both, right, mid or side")
	caption(x, top, 80, "CHANNEL", .Left)
	link := rl.Rectangle{x + 88, top + 2, 88, 20}
	explain(link, "Find by ear where left and right differ, and correct it")
	highlight({"balance", 0}, link)
	text(link, "Match L/R…", theme.muted, .Small, .Center)
	if clicked({"balance", 0}, link) { open_balance() }
	if segmented({"tone-channel", 0}, {x, row, 176, H}, &channel, {"L", "Both", "R", "M", "S"}, theme.tone) { t.channel = channels[channel] }
	next(&x, 176, r)

	explain({x, top, 130, row + H - top}, "How loud the tone is")
	caption(x, top, 50, "LEVEL", .Left)
	number_field({"tone-level", 0}, {x + 50, top, 80 + NUMBER_PAD, 24}, &t.level_db, -80, -6, .Decibels, boxed = false, align = .Right)
	wedge({"tone-wedge", 0}, {x + 4, row + 6, 122, 18}, &t.level_db, -80, -6, theme.tone)
	next(&x, 130, r)

	// Mark both edges of a peak or dip by ear, then correct what was heard.
	big :: proc(id: Id, x, y: f32, label, tip: string, on := false) -> (pressed: bool, art: rl.Rectangle) {
		r := rl.Rectangle{x, y, 58, 50}
		if hovered(r) { tooltip(tip) }
		pressed = button(id, r, "", on, theme.tone)
		text({r.x, r.y + 26, r.width, 20}, label, theme.text, .Body, .Center)
		return pressed, {r.x + 18, r.y + 6, 22, 20}
	}
	y := mid - 25
	if app.marks == 0 { caption(x, top, 121, "EDGES") }
	for name, i in ([2]string{"Start", "End"}) {
		marked := app.marks[i] > 0
		if marked { text({x, top, 58, 24}, format_number(app.marks[i], .Hertz), theme.tone, .Unit, .Center) }
		pressed, art := big({"mark", i}, x, y, name, "Mark this edge at the tone's frequency", marked)
		icon({art.x + 11, art.y + 10}, .Flag, theme.tone)
		if pressed { app.marks[i] = 0 if marked else t.freq }
		x += 63
	}
	if icon_button({"marks-reset", 0}, {x, y + 13, 24, 24}, .Reset, "Clear the marks", theme.tone, app.marks != 0, 14) { app.marks = 0 }
	x += 29
	caption(x, top, 121, "I HEAR A")
	for name, i in ([2]string{"Peak", "Dip"}) {
		pressed, art := big({"heard", i}, x, y, name, "Add a cut here" if i == 0 else "Add a boost here")
		draw_filter_shape(art, .Peak, 7 if i == 0 else -7, 1.2, theme.tone, 1.8)
		if pressed { fix_marked(-4 if i == 0 else 4) }
		x += 63
	}
}

// Adds a band at the tone, or fitted to the marked range when both marks are set.
@(private="file")
fix_marked :: proc(gain: f64) {
	centre, q := app.tone.freq, 2.0
	lo, hi := min(app.marks[0], app.marks[1]), max(app.marks[0], app.marks[1])
	if lo > 0 && hi > lo * 1.01 {
		centre = math.sqrt(lo * hi)
		q = centre / (hi - lo)
	}
	add_band(centre, gain, q, app.tone.channel)
	app.marks = 0
}

@(private="file")
tone_slider :: proc(r: rl.Rectangle) {
	id := Id{"tone-slider", 0}
	if hovered(r) {
		ui.cursor = .POINTING_HAND
		if rl.IsMouseButtonPressed(.LEFT) { ui.active = id }
	}
	if ui.active == id {
		app.tone.freq = clamp(graph_freq(r, rl.GetMousePosition().x), dsp.FREQ_MIN, dsp.FREQ_MAX)
	}
	x, y := graph_x(r, app.tone.freq), r.y + r.height / 2
	sunken({r.x - 3, y - 4, r.width + 6, 8}, 4)
	rounded({r.x, y - 1.5, max(x - r.x, 3), 3}, theme.tone, 1.5)
	warm := warmth(id, hovered(r) || ui.active == id)
	if warm > 0 { rl.DrawCircleV({x, y}, 12, fade(theme.tone, 0.25 * warm)) }
	grip({x, y}, 9, theme.tone, warm, ui.active == id)
}

// ---- Status bar ----

status_bar :: proc(r: rl.Rectangle) {
	mid := r.y + r.height / 2
	e := app.engine

	METERS :: 300
	right := r.x + r.width - 20
	clipped := app.clip_until > rl.GetTime()
	// The frame fits the lamps, whose number and size depend on the scaling, with one margin all around.
	margin, thick, between := snap(5), snap(5), snap(2)
	count, pitch, lamp_width := led_layout(212)
	frame := rl.Rectangle{width = f32(count - 1) * pitch + lamp_width + 2 * margin, height = 2 * (thick + margin) + between}
	frame.x, frame.y = snap(right - METERS + 240 - frame.width), snap(mid - frame.height / 2)
	ui.narrow = true
	sunken(frame, 5)
	ui.narrow = false
	leds := rl.Rectangle{frame.x + margin, frame.y + margin, 212, thick}
	draw_led_meter(leds, app.meter_in, app.peak_in.level, false)
	leds.y += thick + between
	draw_led_meter(leds, app.meter_out, app.peak_out.level, clipped)
	peak := 20 * math.log10(f64(max(app.peak_out.level, 1e-6))) // the held one: the live level changes too fast to read
	if clipped {
		badge := rl.Rectangle{right - 42, mid - 9, 42, 18}
		rounded(badge, theme.danger, 5)
		text(badge, "CLIP", theme.accent_ink, .Small, .Center)
	} else {
		text({right - 58, r.y, 58, r.height}, format_number(peak, .Decibels) if peak > -60 else "– dB", theme.text, .Small, .Right)
	}
	if hovered({right - METERS, r.y, METERS, r.height}) { tooltip("Peak level: input above, output below. The mark and the number stay at the latest peak for a moment.") }

	needs_routing := e.running && !source_is_default()
	message, color := engine_status()
	light := theme.warn if app.block.active || app.block.waiting || needs_routing else (theme.good if e.running else theme.faint)

	area := rl.Rectangle{r.x + 38, r.y, right - METERS - r.x - 58, r.height}
	off := !audio_wanted()
	if needs_routing || off { // beside every message, also "Opened …", or a preset seems to do nothing
		WIDTH :: 136
		send := rl.Rectangle{area.x + area.width - WIDTH, r.y + 4, WIDTH, r.height - 8}
		if off {
			if button({"start", 0}, send, "Start EQ") { start_audio() }
		} else {
			if hovered(send) { tooltip("Set the Windows output for you, and set it back when EQ stops") }
			if button({"route", 0}, send, "Send apps to EQ") { route_now() }
		}
		area.width -= WIDTH + 12
	}
	healthy := e.running && !needs_routing && !app.block.active && app.message == ""
	if app.message != "" { message, color = app.message, theme.warn if app.message_is_warning else theme.text }
	if app.message != ui.message_drawn {
		set_string(&ui.message_drawn, app.message)
		ui.shown.message = 0
	}
	glide(&ui.shown.message, true)
	details := rl.Rectangle{r.x + 16, r.y + 4, min(text_width(message, .Small) + 28, area.width + 22), r.height - 8}
	if highlight({"engine", 0}, details) { tooltip(message if text_width(message, .Small) > area.width else "Engine details") }
	lamp({r.x + 27, mid}, light, light != theme.faint)
	text_fitted(area, message, fade(color, ui.shown.message), .Small)
	if clicked({"engine", 0}, details) { app.dialog = .Engine }
	if healthy {
		Field :: struct { label, value: string, color: rl.Color }
		GAP :: 16
		fields := make([dynamic]Field, context.temp_allocator)
		append(&fields, Field{"IN", fmt.tprintf("%v kHz%s", e.source_rate / 1000, " clock-synced" if audio.engine_clock_synced(e) else ""), theme.muted})
		append(&fields, Field{"OUT", fmt.tprintf("%v kHz %s", e.sample_rate / 1000, output_mode()), theme.muted})
		append(&fields, Field{"DELAY", fmt.tprintf("%.0f ms", e.latency * 1000), theme.muted})
		if audio.recording(e) { append(&fields, Field{"REC", format_length(audio.recording_seconds(e)), theme.danger}) }
		if left := sleep_left(); left != "" { append(&fields, Field{"SLEEP", left, theme.text}) }
		if app.source_volume < 0.995 { append(&fields, Field{"INPUT VOLUME", fmt.tprintf("%.0f %%", app.source_volume * 100), theme.warn}) }
		if dropouts := audio.engine_dropouts(e); dropouts > 0 { append(&fields, Field{"DROPOUTS", fmt.tprint(dropouts), theme.warn}) }
		width: f32
		for f in fields { width += text_width(f.label, .Unit) + 5 + text_width(f.value, .Small) + GAP }
		x := min(r.x + r.width * 0.3, area.x + area.width - width) // clear of the meters
		for f in fields {
			text({x, r.y, 40, r.height}, f.label, fade(theme.muted, ui.shown.message), .Unit)
			x += text_width(f.label, .Unit) + 5
			text({x, r.y, 200, r.height}, f.value, fade(f.color, ui.shown.message), .Small)
			x += text_width(f.value, .Small) + GAP
		}
	}
}

output_mode :: proc() -> string {
	e := app.engine
	return fmt.tprintf("%d-bit exclusive", audio.encoding_bits(e.exclusive.encoding)) if e.config.exclusive else "shared"
}

open_sound_settings :: proc() { win.ShellExecuteW(nil, "open", "ms-settings:sound", nil, nil, win.SW_SHOWNORMAL) }

engine_status :: proc() -> (string, rl.Color) {
	switch {
	case app.block.active, app.block.waiting:
		return block_status(), theme.warn
	case !app.engine.running:
		return "EQ is off, so presets and bands do not change what you hear.", theme.warn
	case !source_is_default():
		return "Running, but apps are not playing through EQ yet.", theme.warn
	}
	return "Running", theme.text
}

// Whole screen pixels, so that every bar and gap is as wide as the next. They rarely fill `width`.
@(private="file")
led_layout :: proc(width: f32) -> (count: int, pitch, bar: f32) {
	pitch, bar = snap(3), snap(2)
	return int(width / pitch), pitch, bar
}

draw_led_meter :: proc(r: rl.Rectangle, peak, held: f32, clipped: bool) {
	FLOOR :: -60.0
	db := 20 * math.log10(max(peak, 1e-6))
	area := on_pixels(r)
	count, pitch, bar := led_layout(area.width)
	// The last bar that this level lights, or -1.
	mark := min(int(math.floor((20 * math.log10(max(held, 1e-6)) / -FLOOR + 1) * f32(count) + 0.5)), count) - 1
	for i in 0 ..< count {
		at := FLOOR * (1 - (f32(i) + 0.5) / f32(count))
		color := theme.danger if at > -4 else (theme.warn if at > -12 else theme.good)
		lit := db >= at || (clipped && at > -4) || i == mark
		rl.DrawRectangleRec({area.x + f32(i) * pitch, area.y, bar, area.height}, color if lit else fade(color, 0.2))
	}
}

// The highest recent level: it stays for a moment and then falls like the meter itself.
Peak_Hold :: struct { level: f32, until: f64 }

@(private="file")
hold_peak :: proc(p: ^Peak_Hold, level, decay: f32) {
	HOLD :: 1.5 // seconds
	now := rl.GetTime()
	if level >= p.level { p^ = {level, now + HOLD} } else if now >= p.until { p.level = max(level, p.level * decay) }
}

update_meters :: proc() {
	m: audio.Meters
	if app.engine.running { m = audio.engine_meters(app.engine) }
	decay := math.pow(10, -24 * rl.GetFrameTime() / 20) // 24 dB per second
	app.meter_in  = max(m.input, app.meter_in * decay)
	app.meter_out = max(m.output, app.meter_out * decay)
	hold_peak(&app.peak_in, app.meter_in, decay)
	hold_peak(&app.peak_out, app.meter_out, decay)
	if m.clipped { app.clip_until = rl.GetTime() + 1.5 }
}

// ---- Auto-EQ ----

apply_auto_eq :: proc() {
	// Separately measured channels are always fitted separately, unless the editor
	// is set to one of them.
	Fit :: struct { curve: dsp.Curve, channel: dsp.Channel }
	fits := []Fit{{app.measurement, app.channel}}
	if app.right != nil {
		fits = {{app.measurement, .Left}, {app.right, .Right}}
		if app.channel == .Left { fits = fits[:1] } else if app.channel == .Right { fits = fits[1:] }
	}

	fitted := app.eq
	if app.fit_replace {
		fitted.count = 0
		fitted.bands = {}
	} else {
		for fit in fits { dsp.fitted_remove(&fitted, fit.channel) }
	}

	if app.fit_precise {
		corrections: [2]dsp.Curve
		defer for c in corrections { delete(c) }
		for fit in fits {
			correction, ok := dsp.precise_correction(fit.curve, app.target, app.fit_limit)
			if !ok { continue }
			switch fit.channel {
			case .Left:  corrections[0] = correction
			case .Right: corrections[1] = correction
			case .Both, .Mid, .Side: // convolution works on left and right only
				corrections[0] = correction
				corrections[1] = slice.clone(correction)
			}
		}
		if corrections[0] == nil && corrections[1] == nil { note("No improvement found with these limits."); return }
		app.eq = fitted
		rate := source_rate()
		use_precise(dsp.precise_impulse(corrections, f64(rate if rate > 0 else 48_000)))
		note("Precise filter applied. Save as WAV… in the preset menu writes it for other players.")
	} else {
		added := 0
		for fit in fits { added += dsp.auto_eq(&fitted, fit.curve, app.target, fit.channel, app.fit_limit, int(app.fit_bands)) }
		if added == 0 { note("No improvement found with these limits."); return }
		app.eq = fitted
		if app.precise { unload_impulse() } // or the correction would apply twice
		note("Added %d filters.", added)
	}
	select_band(-1)
}
