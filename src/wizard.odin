package main

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import rl "vendor:raylib"

// The window for installing EQ, or for removing it. The work is done in install.odin.

@(private="file") WIDTH   :: 680
@(private="file") HEIGHT  :: 400
@(private="file") BAR     :: 48
@(private="file") SIDEBAR :: 176
@(private="file") FOOTER  :: 68

@(private="file")
Page :: enum { Welcome, Location, Options, Confirm, Absent, Working, Failed, Finished }

@(private="file")
wizard: struct {
	page:     Page,
	removing: bool,
	updating: bool, // without asking anything
	step:     int, // the one in progress
	since:    f64, // when that step was first tried
	retry_at: f64,
	shown:    f32, // progress as drawn, which follows the real one smoothly
	error:    string, // owned
	launch:   bool, // start EQ when the wizard closes
	quit:     bool,
}

@(private="file")
steps :: proc() -> []Step { return REMOVE_STEPS if wizard.removing else INSTALL_STEPS }

@(private="file")
window_title :: proc(removing: bool) -> cstring { return WINDOW_TITLE + " Uninstall" if removing else WINDOW_TITLE + " Setup" }

// `updating` goes straight to work, out of sight if `minimized`, and starts EQ again in the same way.
wizard_run :: proc(removing, updating, minimized: bool) {
	win.CreateEventW(nil, true, false, win.L("Local\\OdinEQ.Setup")) // closed by Windows with the process
	if win.GetLastError() == win.ERROR_ALREADY_EXISTS { return }
	enable_dpi_awareness()
	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.WINDOW_HIGHDPI, .MSAA_4X_HINT, .VSYNC_HINT} + ({.WINDOW_HIDDEN} if updating && minimized else {}))
	rl.InitWindow(WIDTH, HEIGHT, window_title(removing))
	defer rl.CloseWindow()
	window_init_frame()
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(60)
	win.CoInitializeEx(nil, .APARTMENTTHREADED) // for shortcuts and the folder window
	light, known := registry_number(`Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`, "AppsUseLightTheme")
	set_theme(known && light != 0)

	install_init()
	wizard.removing = removing
	wizard.launch = !removing
	if removing { wizard.page = .Confirm if install.previous.folder != "" else .Absent }
	wizard.updating = updating && install.previous.folder != ""
	if wizard.updating { begin_work() } else { rl.ClearWindowState({.WINDOW_HIDDEN}) }

	for !wizard.quit {
		// Stopping halfway would leave a partial installation, so closing waits for the end.
		if rl.WindowShouldClose() && wizard.page != .Working { wizard.launch = false; break }
		if wizard.page == .Working { work() }
		draw_wizard()
		free_all(context.temp_allocator)
	}
	// After a failed update the old copy is still there, and has to run again.
	if wizard.updating || wizard.page == .Finished && wizard.launch { launch_installed(updating && minimized) }
	install_finish()
}

@(private="file")
begin_work :: proc() {
	wizard.page = .Working
	wizard.step, wizard.shown = 0, 0
	wizard.since, wizard.retry_at = rl.GetTime(), 0
}

// Carries out the next step once the bar has caught up with the last one.
@(private="file")
work :: proc() {
	FILL_SECONDS   :: 0.9
	RETRY_INTERVAL :: 0.25
	all, now := steps(), rl.GetTime()
	reached := f32(wizard.step) / f32(len(all))
	wizard.shown = min(wizard.shown + rl.GetFrameTime() / FILL_SECONDS, reached)
	if wizard.shown < reached { return }
	if wizard.step == len(all) { wizard.page, wizard.quit = .Finished, wizard.updating; return }
	if now < wizard.retry_at { return }
	step := all[wizard.step]
	if error := step.run(); error != "" {
		wizard.retry_at = now + RETRY_INTERVAL
		if now - wizard.since > step.patience {
			set_string(&wizard.error, error)
			wizard.page = .Failed
			rl.ClearWindowState({.WINDOW_HIDDEN})
		}
		return
	}
	wizard.step += 1
	wizard.since, wizard.retry_at = now, 0
}

// ---- Drawing ----

@(private="file")
draw_wizard :: proc() {
	rl.BeginDrawing()
	defer rl.EndDrawing()
	rl.ClearBackground(theme.bg)
	ui_begin()
	defer ui_end()
	w, h := ui.width, ui.height
	draw_sidebar({0, BAR, SIDEBAR, h - BAR})
	draw_bar({0, 0, w, BAR})
	footer := rl.Rectangle{SIDEBAR, h - FOOTER, w - SIDEBAR, FOOTER}
	rl.DrawRectangleRec({footer.x, footer.y, footer.width, 1}, theme.line)
	area := rl.Rectangle{SIDEBAR + 32, BAR + 28, w - SIDEBAR - 64, h - BAR - FOOTER - 28}
	switch wizard.page {
	case .Welcome:  welcome_page(area, footer)
	case .Location: location_page(area, footer)
	case .Options:  options_page(area, footer)
	case .Confirm:  confirm_page(area, footer)
	case .Absent:   absent_page(area, footer)
	case .Working:  working_page(area, footer)
	case .Failed:   failed_page(area, footer)
	case .Finished: finished_page(area, footer)
	}
}

@(private="file")
draw_bar :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRec(r, theme.bar)
	rl.DrawRectangleRec({r.x, r.y + r.height - 1, r.width, 1}, theme.line)
	mid := r.y + r.height / 2
	draw_logo({r.x + 20, mid - 10, 32, 20})
	text({r.x + 64, r.y, 300, r.height}, string(window_title(wizard.removing)))
	if icon_button({"wizard-close", 0}, {r.x + r.width - 44, mid - 16, 32, 32}, .Close, enabled = wizard.page != .Working) { window_quit() }
	window_drag_area(r)
}

// The pages in order, with a tick beside those that are behind.
@(private="file")
draw_sidebar :: proc(r: rl.Rectangle) {
	rl.DrawRectangleRec(r, theme.side)
	rl.DrawRectangleRec({r.x + r.width - 1, r.y, 1, r.height}, theme.line)
	names, current := []string{"Welcome", "Location", "Options", "Install", "Finish"}, 0
	if wizard.removing { names = {"Confirm", "Remove", "Finish"} }
	switch wizard.page {
	case .Welcome, .Confirm, .Absent: current = 0
	case .Location:         current = 1
	case .Options:          current = 2
	case .Working, .Failed: current = len(names) - 2
	case .Finished:         current = len(names) - 1
	}
	ROW :: 38
	for name, i in names {
		centre := rl.Vector2{r.x + 30, r.y + 46 + f32(i) * ROW}
		done := i < current || wizard.page == .Finished
		if i + 1 < len(names) { rl.DrawRectangleRec({snap(centre.x), centre.y + 9, 1, ROW - 18}, theme.border) }
		switch {
		case done:
			rl.DrawCircleV(centre, 8, theme.accent)
			icon(centre, .Check, theme.accent_ink, 11)
		case i == current && wizard.page == .Failed:
			rl.DrawCircleV(centre, 5, theme.danger)
		case i == current:
			rl.DrawRing(centre, 6.5, 8, 0, 360, 48, theme.accent)
			rl.DrawCircleV(centre, 3.5, theme.accent)
		case:
			rl.DrawRing(centre, 7, 8, 0, 360, 48, theme.border)
		}
		text({centre.x + 20, centre.y - 12, 110, 24}, name, theme.text if i == current else theme.muted)
	}
}

// The heading and the lines below it. Returns where the page's own controls begin.
@(private="file")
heading :: proc(r: rl.Rectangle, title: string, lines: ..string) -> (y: f32) {
	text({r.x, r.y, r.width, 32}, title, theme.text, .Logo)
	y = r.y + 46
	for line in lines { text({r.x, y, r.width, 20}, line, theme.muted, .Small); y += 20 }
	return y + 18
}

// The main button, at the right. Enter presses it too.
@(private="file")
forward :: proc(footer: rl.Rectangle, label: string, enabled := true) -> bool {
	pressed := primary_button({label, 0}, {footer.x + footer.width - 32 - 120, footer.y + 16, 120, 36}, label, enabled)
	return pressed || (enabled && (rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER)))
}

@(private="file")
beside_forward :: proc(footer: rl.Rectangle, label: string) -> bool {
	return button({label, 0}, {footer.x + footer.width - 32 - 120 - 8 - 96, footer.y + 16, 96, 36}, label)
}

// Leaves without doing anything further. Escape does too.
@(private="file")
cancel :: proc(footer: rl.Rectangle, label := "Cancel") {
	if button({"wizard-cancel", 0}, {footer.x + 32, footer.y + 16, 96, 36}, label) || rl.IsKeyPressed(.ESCAPE) {
		wizard.launch, wizard.quit = false, true
	}
}

@(private="file")
welcome_page :: proc(r, footer: rl.Rectangle) {
	version, previous := program_version(), install.previous
	title := fmt.tprintf("Install Odin EQ %s", version)
	first := "Odin EQ is an equalizer for everything you hear on this PC."
	if previous.folder != "" {
		title = fmt.tprintf("Update Odin EQ to %s", version) if previous.version != version else fmt.tprintf("Reinstall Odin EQ %s", version)
		first = fmt.tprintf("Version %s is installed. Your settings and presets are kept.", previous.version)
	}
	y := heading(r, title, first)
	for line in ([]string{
		"Installs for your account only, without administrator rights",
		"If Odin EQ is open, it is closed first",
		"Remove it at any time under Installed apps in Windows",
	}) {
		icon({r.x + 8, y + 11}, .Check, theme.accent, 14)
		text({r.x + 28, y, r.width - 28, 22}, line, theme.text, .Small)
		y += 30
	}
	cancel(footer)
	if forward(footer, "Next") { wizard.page = .Location }
}

@(private="file")
location_page :: proc(r, footer: rl.Rectangle) {
	y := heading(r, "Choose a location", "Odin EQ is installed in this folder.")
	field := rl.Rectangle{r.x, y, r.width - 108, 36}
	sunken(field, 7)
	path := inset(field, 12, 0)
	text_fitted(path, install.folder, theme.text, .Small)
	if hovered(field) && text_width(install.folder, .Small) > path.width { tooltip(install.folder) }
	if button({"browse", 0}, {r.x + r.width - 100, y, 100, 36}, "Browse…") {
		if folder, ok := folder_dialog("Install Odin EQ in", os.dir(install.folder)); ok { install_choose_folder(folder) }
	}
	text({r.x, y + 48, r.width, 20}, fmt.tprintf("Needs %.1f MB.", install_size_mb()), theme.muted, .Small)
	cancel(footer)
	if beside_forward(footer, "Back") { wizard.page = .Welcome }
	if forward(footer, "Next") { wizard.page = .Options }
}

@(private="file")
options_page :: proc(r, footer: rl.Rectangle) {
	y := heading(r, "Choose options", "You can run this setup again to change them.")
	o := &install.options
	toggle({"option-menu", 0}, {r.x, y, r.width, 30}, &o.start_menu, "Add to the Start menu")
	y += 40
	toggle({"option-desktop", 0}, {r.x, y, r.width, 30}, &o.desktop, "Add a desktop shortcut")
	y += 40
	toggle({"option-startup", 0}, {r.x, y, r.width, 30}, &o.startup, "Start with Windows")
	text({r.x, y + 28, r.width, 18}, "Starts in the background when you sign in.", theme.muted, .Small)
	cancel(footer)
	if beside_forward(footer, "Back") { wizard.page = .Location }
	if forward(footer, "Install") { begin_work() }
}

@(private="file")
confirm_page :: proc(r, footer: rl.Rectangle) {
	y := heading(r, "Remove Odin EQ?", "The program and its shortcuts are removed from this PC.", "If Odin EQ is open, it is closed first.")
	toggle({"drop-settings", 0}, {r.x, y, r.width, 30}, &install.drop_settings, "Also remove my settings and presets")
	text({r.x, y + 28, r.width, 18}, "Moves them to the Recycle Bin. A preset folder of your own stays.", theme.muted, .Small)
	cancel(footer)
	if forward(footer, "Remove") { begin_work() }
}

@(private="file")
absent_page :: proc(r, footer: rl.Rectangle) {
	heading(r, "Odin EQ is not installed", "There is nothing to remove for your account.")
	if forward(footer, "Close") { wizard.quit = true }
}

@(private="file")
working_page :: proc(r, footer: rl.Rectangle) {
	all := steps()
	y := heading(r, "Removing Odin EQ" if wizard.removing else ("Updating Odin EQ" if wizard.updating else "Installing Odin EQ"), fmt.tprintf("%s…", all[min(wizard.step, len(all) - 1)].label))
	track := rl.Rectangle{r.x, y, r.width, 8}
	sunken(inset(track, -2, -2), 6)
	if wizard.shown > 0 { rounded({track.x, track.y, max(track.width * wizard.shown, 8), 8}, theme.accent, 4) }
	primary_button({"working", 0}, {footer.x + footer.width - 32 - 120, footer.y + 16, 120, 36}, "Please wait", enabled = false)
}

@(private="file")
failed_page :: proc(r, footer: rl.Rectangle) {
	y := heading(r, "Odin EQ could not be removed" if wizard.removing else "Odin EQ could not be installed")
	y -= 18
	text_wrapped({r.x, y, r.width, 22}, wizard.error, theme.text)
	cancel(footer, "Close")
	if !wizard.removing && beside_forward(footer, "Back") { wizard.page = .Location; return }
	if forward(footer, "Try again") { begin_work() }
}

@(private="file")
finished_page :: proc(r, footer: rl.Rectangle) {
	if wizard.removing {
		heading(r, "Odin EQ is removed", "Your settings and presets are in the Recycle Bin." if install.drop_settings else "Your settings and presets are kept for next time.")
	} else {
		y := heading(r, "Odin EQ is installed", "On its first start it asks which devices to use." if install.previous.folder == "" else "Your settings and presets are as you left them.")
		toggle({"launch", 0}, {r.x, y, r.width, 30}, &wizard.launch, "Start Odin EQ now")
	}
	if forward(footer, "Finish") { wizard.quit = true }
}
