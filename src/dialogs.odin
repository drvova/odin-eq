package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import rl "vendor:raylib"

import "audio"
import "dsp"

draw_engine_dialog :: proc(w, h: f32) {
	r := dialog_frame("Engine", w, h, 560, 292)
	y := r.y + 56
	line :: proc(r: rl.Rectangle, y: ^f32, s: string, color: rl.Color) {
		text_fitted({r.x + 20, y^, r.width - 40, 22}, s, color, .Small)
		y^ += 24
	}
	if app.block.active {
		name := block_holder()
		line(r, &y, block_status(), theme.warn)
		line(r, &y, "It uses your input device in exclusive mode, which locks out every other app.", theme.text)
		y += 6
		line(r, &y, "To free it, do one of these:", theme.muted)
		line(r, &y, fmt.tprintf("·  Turn off exclusive mode in the settings of %s.", name), theme.text)
		if audio.engine_uses_cable(app.source) {
			line(r, &y, fmt.tprintf("·  Resume playback in %s, or close it.", name), theme.text)
		} else {
			line(r, &y, fmt.tprintf("·  Close %s, or set it to play to another device.", name), theme.text)
		}
		if strings.contains(strings.to_lower(name, context.temp_allocator), "tidal") {
			line(r, &y, "In TIDAL, also turn off volume normalization; it can change the level after a pause.", theme.text)
		}
		line(r, &y, "EQ continues by itself within a few seconds.", theme.muted)
	} else {
		message, color := engine_status()
		line(r, &y, message, color)
		line(r, &y, "EQ starts by itself once the device is back." if app.block.waiting else "Restart the engine if a device is stuck or silent.", theme.muted)
	}
	y = r.y + r.height - 52
	if button({"engine-restart", 0}, {r.x + 20, y, 150, 36}, "Restart engine") {
		app.dialog = .None
		stop_audio()
		refresh_devices()
		start_audio()
	}
	if primary_button({"engine-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Close") { app.dialog = .None }
}

draw_stereo_import_dialog :: proc(w, h: f32) {
	r := dialog_frame("Import left and right measurements", w, h, 520, 268)
	text({r.x + 20, r.y + 48, r.width - 40, 20}, "For headphones measured per channel. Level differences are kept.", theme.muted, .Small)
	y := r.y + 82
	for name, side in ([2]string{"Left", "Right"}) {
		text({r.x + 20, y, 60, 34}, name, theme.muted)
		path := app.import_paths[side]
		if button({"import-side", side}, {r.x + 80, y, 110, 34}, "Choose…") {
			choose_import_path(side)
		}
		text_fitted({r.x + 204, y, r.width - 224, 34}, filepath.base(path) if path != "" else "No file", theme.text if path != "" else theme.muted, .Small)
		y += 46
	}
	y = r.y + r.height - 52
	if button({"import-cancel", 0}, {r.x + 20, y, 120, 36}, "Cancel") { app.dialog = .None }
	ready := app.import_paths[0] != "" && app.import_paths[1] != ""
	if ready && primary_button({"import-apply", 0}, {r.x + r.width - 160, y, 140, 36}, "Import") {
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
	effect := fmt.tprintf("Removes all %d bands first.", app.eq.count) if app.fit_replace else
		fmt.tprintf("Keeps %d bands you added or edited. Replaces the other Auto-EQ results.", own)
	text({inner.x, y, inner.width, 20}, effect, theme.muted, .Small)
	y += 32

	text({inner.x, y, 200, 18}, "Max bands" if app.right == nil else "Max bands per channel", theme.muted, .Small)
	number_field({"fit-bands", 0}, {inner.x, y + 20, 210, 34}, &app.fit_bands, 1, 20, .Plain, enabled = !app.fit_precise)
	text({inner.x + 230, y, 200, 18}, "Max correction (±dB)", theme.muted, .Small)
	number_field({"fit-limit", 0}, {inner.x + 230, y + 20, 210, 34}, &app.fit_limit, 1, 18, .Decibels)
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
