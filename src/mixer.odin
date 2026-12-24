package main

import "core:fmt"
import "core:math"
import rl "vendor:raylib"

import "audio"

// The volume of every app and of EQ itself: as a dialog, and as a small panel beside the clock
// while the window is closed, see flyout.odin.

@(private="file") ROW     :: 46
@(private="file") HEADING :: 32

update_mixer :: proc() {
	if ui.dialog != .Mixer && !flyout_shown() { audio.mixer_close(&app.mixer); return }
	audio.mixer_update(&app.mixer, app.engine.devices[:], app.source, hold = rl.IsMouseButtonDown(.LEFT) || ui_typing())
	decay := math.pow(10, -24 * rl.GetFrameTime() / 20) // as in update_meters
	for &a in app.mixer.apps { a.level = max(0 if a.muted else a.peak * a.volume, a.level * decay) }
}

draw_mixer_dialog :: proc(w, h: f32) {
	list_height := min(mixer_list_height(), 7.5 * ROW)
	r := dialog_frame("Volume mixer", w, h, 640, 41 + 12 + ROW + list_height + 72)
	x, y, width := r.x + 20, r.y + 53, r.width - 40
	mixer_everything({x, y, width, ROW})
	mixer_list({x, y + ROW, width, list_height})
	y = r.y + r.height - 52
	explain({x, y, 140, 36}, "Opens the sound settings of Windows")
	if button({"mixer-windows", 0}, {x, y, 140, 36}, "Windows sound…") { open_sound_settings() }
	text({x + 154, y, 280, 36}, "Windows remembers these app volumes.", theme.muted, .Small)
	if primary_button({"mixer-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done") { app.dialog = .None }
}

FLYOUT_WIDTH :: 440
@(private="file") FLYOUT_FOOTER :: 208 // everything below the list

// `most` is the room on the screen.
flyout_height :: proc(most: f32) -> f32 { return min(41 + 8 + ROW + mixer_list_height() + FLYOUT_FOOTER, most) }

draw_flyout :: proc(w, h: f32) {
	rl.ClearBackground(theme.card)
	rl.DrawRectangleRec({0, 0, w, 40}, fade(rl.BLACK, theme.shadow * 0.5))
	rl.DrawRectangleRec({0, 40, w, 1}, theme.border)
	told := app.message != ""
	text_fitted({16, 0, w - 72, 41}, app.message if told else "Volume mixer", theme.text, .Small if told else .Title)
	on := audio_wanted()
	if icon_button({"flyout-power", 0}, {w - 44, 6, 28, 28}, .Power, "Stop EQ" if on else "Start EQ", theme.accent if on else theme.muted) { toggle_power() }

	mixer_everything({16, 49, w - 32, ROW})
	mixer_list({16, 49 + ROW, w - 32, h - 49 - ROW - FLYOUT_FOOTER})

	x, width := f32(16), w - 32
	y := h - FLYOUT_FOOTER
	section({x, y, width, HEADING}, "Sound")
	y += HEADING
	LABEL, FIELD :: 62, 32
	text({x, y, LABEL, FIELD}, "Play to", theme.muted, .Small)
	devices := make([dynamic]string, context.temp_allocator)
	for d in app.engine.devices { if d.name != app.source { append(&devices, d.name) } }
	if choice, opened := dropdown({"flyout-output", 0}, {x + LABEL, y, width - LABEL, FIELD}, app.output if app.output != "" else "Choose a device", devices[:], boxed = true); choice >= 0 && choice < len(devices) {
		play_to(devices[choice])
	} else if opened { app.refresh_devices = true }
	y += FIELD + 6
	text({x, y, LABEL, FIELD}, "Preset", theme.muted, .Small)
	preset := app.presets[app.preset].name
	if len(app.library) == 0 {
		text({x + LABEL, y, width - LABEL, FIELD}, "No saved presets yet", theme.muted, .Small)
	} else if choice, _ := dropdown({"flyout-preset", 0}, {x + LABEL, y, width - LABEL, FIELD}, preset if preset != "" else "No preset", app.library[:], boxed = true); choice >= 0 && choice < len(app.library) {
		library_open(app.library[choice])
	}
	y += FIELD + 8

	m := &app.monitor
	SPACE :: 6
	part := (width - 3 * SPACE) / 4
	cell := rl.Rectangle{x, y, part, 32}
	explain(cell, "Play without EQ")
	if button({"flyout-bypass", 0}, cell, "Bypass", app.bypass, theme.warn) { toggle_bypass() }
	cell.x += part + SPACE
	explain(cell, fmt.tprintf("Turn the volume down by %.0f dB for a moment", -m.dim_db))
	if button({"flyout-dim", 0}, cell, "Dim", m.dim, theme.warn) { m.dim = !m.dim }
	cell.x += part + SPACE
	explain(cell, "Turn down only what is loud, for films at night")
	if button({"flyout-night", 0}, cell, "Night", m.night) { toggle_night() }
	cell.x += part + SPACE
	explain(cell, "Fuller sound at low volume, from the present volume down")
	if button({"flyout-fuller", 0}, cell, "Fuller", m.fuller) {
		m.fuller = !m.fuller
		if m.fuller { m.normal_db = app.volume_db }
	}

	y = h - 48
	if button({"flyout-windows", 0}, {x, y, 140, 36}, "Windows sound…") { open_sound_settings() }
	if button({"flyout-settings", 0}, {x + 148, y, 100, 36}, "Settings…") { app.flyout_wants = .Open_Settings }
	if primary_button({"flyout-open", 0}, {w - 126, y, 110, 36}, "Open EQ") { app.flyout_wants = .Open_EQ }
}

// ---- Rows ----

@(private="file")
Columns :: struct { name, slider, value, mute: rl.Rectangle }

@(private="file")
columns :: proc(row: rl.Rectangle) -> (c: Columns) {
	MUTE, VALUE :: 62, 68
	c.name = {row.x + 38, row.y, clamp(row.width * 0.25, 108, 150), ROW}
	c.mute = {row.x + row.width - MUTE, row.y + 8, MUTE, 30}
	c.value = {c.mute.x - 10 - VALUE, row.y + 11, VALUE, 24}
	left := c.name.x + c.name.width + 18
	c.slider = {left, row.y + 13, c.value.x - 12 - left, 18}
	return
}

@(private="file") scrolled_until: f64

// The mouse wheel turns the fader under the pointer, unless it was scrolling the list just now
// and the fader only came to lie there.
@(private="file")
wheel_over :: proc(r: rl.Rectangle, value: ^f64, lo, hi, step: f64) -> bool {
	wheel := f64(rl.GetMouseWheelMove())
	if wheel == 0 || rl.GetTime() < scrolled_until || !hovered(inset(r, -6, -10)) { return false }
	value^ = clamp(value^ + wheel * step, lo, hi)
	return true
}

// How loud everything is afterwards, on the same scale as in the main window.
@(private="file")
mixer_everything :: proc(r: rl.Rectangle) {
	c := columns(r)
	explain({r.x, r.y, c.slider.x - r.x, ROW}, "The volume of EQ itself. Apps that do not play through EQ ignore it")
	icon({r.x + 14, r.y + ROW / 2}, .Speaker, theme.accent)
	mixer_name(c.name, "Everything", app.meter_out)
	wedge({"mixer-volume", 0}, c.slider, &app.volume_db, -60, 0, theme.accent)
	wheel_over(c.slider, &app.volume_db, -80, 0, 1)
	number_field({"mixer-volume-value", 0}, c.value, &app.volume_db, -80, 0, .Decibels, boxed = false, align = .Right)
	if button({"mixer-mute", 0}, c.mute, "Mute", app.monitor.mute, theme.danger) { app.monitor.mute = !app.monitor.mute }
}

@(private="file")
mixer_list_height :: proc() -> (height: f32) {
	if len(app.mixer.apps) == 0 { return 2 * ROW }
	for _, i in app.mixer.apps { height += ROW + (HEADING if new_device(i) else 0) }
	return
}

@(private="file")
new_device :: proc(index: int) -> bool { return index == 0 || app.mixer.apps[index - 1].device != app.mixer.apps[index].device }

@(private="file")
mixer_list :: proc(r: rl.Rectangle) {
	if len(app.mixer.apps) == 0 {
		text({r.x, r.y + 20, r.width, 22}, "No app is playing", theme.text, .Body, .Center)
		text_fitted({r.x, r.y + 44, r.width, 20}, "Apps appear here as soon as they play something.", theme.muted, .Small, .Center)
		return
	}
	list := rl.Rectangle{r.x - 8, r.y, r.width + 16, r.height}
	overflow := mixer_list_height() - r.height
	if overflow < 1 { overflow = 0 } // the window has whole pixels
	app.mixer_scroll = clamp(app.mixer_scroll, 0, overflow)
	if overflow > 0 { rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height)) }
	over := hovered(list)
	blocked := ui.blocked
	ui.blocked ||= !over && !rl.IsMouseButtonDown(.LEFT) // rows scrolled out of the list take no input
	turned := false
	y := r.y - app.mixer_scroll
	for &a, i in app.mixer.apps {
		if new_device(i) {
			title := "Through EQ" if a.device == app.source else fmt.tprintf("Without EQ, to %s", a.device)
			heading := rl.Rectangle{r.x, y, r.width, HEADING}
			if text_width(title, .Small) > r.width { text_fitted(heading, title, theme.muted, .Small) } else { section(heading, title) }
			y += HEADING
		}
		row := rl.Rectangle{r.x, y, r.width, ROW}
		y += ROW
		if row.y + ROW <= list.y || row.y >= list.y + list.height { continue }
		turned |= mixer_row(row, &a, i)
	}
	ui.blocked = blocked
	if overflow == 0 { return }
	rl.EndScissorMode()
	scroll_bar({"mixer-scroll", 0}, r.x + r.width + 10, list.y + 2, list.height - 4, overflow, &app.mixer_scroll)
	if wheel := rl.GetMouseWheelMove(); over && !turned && wheel != 0 {
		app.mixer_scroll = clamp(app.mixer_scroll - wheel * ROW, 0, overflow)
		scrolled_until = rl.GetTime() + 0.6
	}
}

// Whether the mouse wheel turned its fader.
@(private="file")
mixer_row :: proc(row: rl.Rectangle, a: ^audio.Mixer_App, index: int) -> (turned: bool) {
	c := columns(row)
	draw_app_icon(a.path, {row.x, row.y + 9, 28, 28}, .Speaker if a.name == audio.SYSTEM_SOUNDS else .Waveform, fade(rl.WHITE, 0.4 if a.muted else 1))
	mixer_name(c.name, a.name, a.level)
	percent := f64(a.volume) * 100
	changed := wedge({"app-volume", index}, c.slider, &percent, 0, 100, theme.faint if a.muted else theme.bands[4])
	if hovered(c.slider) {
		tooltip("Drag or use the mouse wheel. Right-click for 100 %")
		if rl.IsMouseButtonPressed(.RIGHT) { percent, changed = 100, true }
	}
	turned = wheel_over(c.slider, &percent, 0, 100, 2)
	changed |= turned
	changed |= number_field({"app-volume-value", index}, c.value, &percent, 0, 100, .Percent, theme.muted if a.muted else theme.text, boxed = false, align = .Right)
	if changed { audio.mixer_set_volume(a, f32(percent / 100)) }
	if hovered(c.mute) {
		tooltip("Right-click to hear only this app, and again to hear all")
		if rl.IsMouseButtonPressed(.RIGHT) { audio.mixer_only(&app.mixer, index) }
	}
	if button({"app-mute", index}, c.mute, "Mute", a.muted, theme.danger) { audio.mixer_set_muted(a, !a.muted) }
	return
}

// A name above its level.
@(private="file")
mixer_name :: proc(r: rl.Rectangle, name: string, level: f32) {
	area := rl.Rectangle{r.x, r.y + 6, r.width, 20}
	text_fitted(area, name)
	if text_width(name) > area.width { explain(area, name) }
	draw_led_meter({r.x, r.y + 31, r.width, 5}, level, level, false)
}
