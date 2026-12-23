package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

// Hot keys that work while another app is in front. The user chooses all of them, because
// Windows takes a registered key away from every other app.

foreign import user32 "system:User32.lib"

@(default_calling_convention="system", private="file")
foreign user32 {
	GetKeyNameTextW :: proc(l: win.LONG, name: [^]u16, size: i32) -> i32 ---
}

// Also the names in the settings file and the OSC addresses.
Action :: enum {
	Volume, Volume_Up, Volume_Down, Volume_1, Volume_2, Volume_3, Mute, Dim, Night,
	Output_A, Output_B, Output_C, Next_Preset, Previous_Preset, Mono, Bypass, Compare, Power, Mixer, Show,
}

@(private="file", rodata)
ACTION_NAMES := [Action]string{
	.Volume = "Volume",
	.Volume_Up = "Volume up", .Volume_Down = "Volume down",
	.Volume_1 = "Stored volume 1", .Volume_2 = "Stored volume 2", .Volume_3 = "Stored volume 3",
	.Mute = "Mute", .Dim = "Dim", .Night = "Night mode", .Output_A = "Output A", .Output_B = "Output B", .Output_C = "Output C",
	.Next_Preset = "Next preset", .Previous_Preset = "Previous preset",
	.Mono = "Mono", .Bypass = "Bypass", .Compare = "Compare A/B", .Power = "Start or stop EQ", .Mixer = "Volume mixer", .Show = "Show EQ",
}

Hot_Key :: struct {
	key:       u32, // a Windows virtual key code, 0 for none
	modifiers: u32, // as for RegisterHotKey
}

@(private="file") ALT       :: 1
@(private="file") CONTROL   :: 2
@(private="file") SHIFT     :: 4
@(private="file") WINDOWS   :: 8
@(private="file") NO_REPEAT :: 0x4000

@(private="file") VK_F24 :: win.VK_F13 + 11

@(private="file")
hot: struct {
	pressed:    [Action]int, // since the main loop last looked
	refused:    [Action]bool, // Windows or another app has the key
	registered: [Action]bool,
	capturing:  bool, // waiting for the new key of `target`
	target:     Action,
	held:       u32, // the key just captured or used to cancel, until it is released
	quiet:      bool, // this frame's keys belong to a capture
}

hot_keys_init :: proc() {
	win.SetWindowSubclass(win.HWND(rl.GetWindowHandle()), hot_key_window_proc, 2, 0)
	register_all()
	for refused, action in hot.refused {
		if refused { warn("The hot key %s is used by another app, so EQ cannot use it.", hot_key_name(app.hot_keys[action])); break }
	}
}

hot_keys_destroy :: proc() { unregister_all() }

// The window's messages arrive while raylib polls, so this only counts them.
@(private="file")
hot_key_window_proc :: proc "system" (window: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: win.UINT_PTR, _: win.DWORD_PTR) -> win.LRESULT {
	if message == win.WM_HOTKEY && w < len(Action) {
		hot.pressed[Action(w)] += 1
		return 0
	}
	context = runtime.default_context()
	return win.DefSubclassProc(window, message, w, l)
}

// Whether the keys pressed now are for choosing a hot key and nothing else.
hot_keys_busy :: proc() -> bool { return hot.quiet }

hot_keys_update :: proc() {
	hot.quiet = hot.capturing || hot.held != 0
	if hot.capturing { capture() }
	if hot.held != 0 && !down(hot.held) {
		hot.held = 0
		register_all() // not before, or the key would act at once
	}
	if rl.IsMouseButtonDown(.LEFT) { return } // after the drag, which belongs to the present state
	acted := false
	for &count, action in hot.pressed {
		for ; count > 0; count -= 1 { perform(action); acted = true }
	}
	// At once: while minimized, drawing sleeps until the next message.
	if acted { compile() }
}

// Does what a hot key, a MIDI button or an OSC message asks for. With `on`, switches go to that
// state instead of changing it, and the rest act only when it is true.
perform :: proc(action: Action, on: Maybe(bool) = nil) {
	STEP_DB :: 1
	switched :: proc(now: bool, on: Maybe(bool)) -> bool { return on.? or_else !now }
	#partial switch action {
	case .Mute:    app.monitor.mute = switched(app.monitor.mute, on)
	case .Dim:     app.monitor.dim = switched(app.monitor.dim, on)
	case .Night:   if switched(app.monitor.night, on) != app.monitor.night { toggle_night() }
	case .Mono:    app.monitor.listen = .Mono if switched(app.monitor.listen == .Mono, on) else .Stereo
	case .Bypass:  if switched(app.bypass, on) != app.bypass { toggle_bypass() }
	case .Power:   if switched(audio_wanted(), on) != audio_wanted() { toggle_power() }
	case .Compare:
		app.compare.listen_b = switched(app.compare.enabled && app.compare.listen_b, on)
		app.compare.enabled = true
	}
	if !(on.? or_else true) { return }
	#partial switch action {
	case .Volume_Up:   app.volume_db = min(app.volume_db + STEP_DB, 0)
	case .Volume_Down: app.volume_db = max(app.volume_db - STEP_DB, -80)
	case .Volume_1:    app.volume_db = app.volume_keys[0]
	case .Volume_2:    app.volume_db = app.volume_keys[1]
	case .Volume_3:    app.volume_db = app.volume_keys[2]
	case .Output_A:    switch_output(0)
	case .Output_B:    switch_output(1)
	case .Output_C:    switch_output(2)
	case .Next_Preset:     library_step(1)
	case .Previous_Preset: library_step(-1)
	case .Mixer:       mixer_toggle(by_key = true)
	case .Show:        open_main_window()
	}
}

// ---- Registration ----

@(private="file")
register_all :: proc() {
	unregister_all()
	window := win.HWND(rl.GetWindowHandle())
	for hot_key, action in app.hot_keys {
		hot.refused[action] = false
		if hot_key.key == 0 { continue }
		repeat: u32 = 0 if action == .Volume_Up || action == .Volume_Down else NO_REPEAT
		hot.registered[action] = bool(win.RegisterHotKey(window, i32(action), hot_key.modifiers | repeat, hot_key.key))
		hot.refused[action] = !hot.registered[action]
	}
}

@(private="file")
unregister_all :: proc() {
	for &registered, action in hot.registered {
		if registered { win.UnregisterHotKey(win.HWND(rl.GetWindowHandle()), i32(action)) }
		registered = false
	}
}

// ---- Choosing a key ----

@(private="file")
down :: proc(key: u32) -> bool { return win.GetAsyncKeyState(i32(key)) < 0 }

@(private="file")
capture_begin :: proc(action: Action) {
	unregister_all() // or a key in use would act instead of being seen here
	hot.capturing, hot.target = true, action
}

// Reads the keyboard from Windows, because raylib knows neither F13 to F24 nor media keys.
@(private="file")
capture :: proc() {
	if app.dialog != .Hot_Keys || !rl.IsWindowFocused() {
		hot.capturing = false
		register_all()
		return
	}
	modifiers: u32
	if down(win.VK_MENU) { modifiers |= ALT }
	if down(win.VK_CONTROL) { modifiers |= CONTROL }
	if down(win.VK_SHIFT) { modifiers |= SHIFT }
	if down(win.VK_LWIN) || down(win.VK_RWIN) { modifiers |= WINDOWS }
	for key in u32(win.VK_BACK) ..< 0xFF {
		switch key {
		case win.VK_SHIFT, win.VK_CONTROL, win.VK_MENU, win.VK_CAPITAL, win.VK_LWIN, win.VK_RWIN, win.VK_LSHIFT ..= win.VK_RMENU: continue
		}
		if !down(key) { continue }
		switch {
		case modifiers == 0 && key == win.VK_ESCAPE:
		case modifiers == 0 && (key == win.VK_DELETE || key == win.VK_BACK):
			app.hot_keys[hot.target] = {}
		case !usable({key, modifiers}):
			// Alone it would stop working in every other app.
			note("Add Ctrl, Alt or the Windows key to %s.", hot_key_name({key, modifiers}))
			return
		case:
			for &other in app.hot_keys { if other == {key, modifiers} { other = {} } }
			app.hot_keys[hot.target] = {key, modifiers}
		}
		hot.capturing, hot.held = false, key
		return
	}
}

// Keys that no app types with can stand alone; Stream Decks and macro pads send F13 to F24.
usable :: proc(hot_key: Hot_Key) -> bool {
	if hot_key.key == 0 || hot_key.key >= 0xFF { return false }
	if hot_key.modifiers & (ALT | CONTROL | WINDOWS) != 0 { return true }
	switch hot_key.key {
	case win.VK_F13 ..= VK_F24, win.VK_VOLUME_MUTE ..= win.VK_MEDIA_PLAY_PAUSE: return true
	}
	return false
}

@(private="file")
hot_key_name :: proc(hot_key: Hot_Key) -> string {
	b := strings.builder_make(context.temp_allocator)
	for part in ([]struct { bit: u32, name: string }{{CONTROL, "Ctrl + "}, {ALT, "Alt + "}, {SHIFT, "Shift + "}, {WINDOWS, "Win + "}}) {
		if hot_key.modifiers & part.bit != 0 { strings.write_string(&b, part.name) }
	}
	key := hot_key.key
	switch key {
	case win.VK_F1 ..= VK_F24:     fmt.sbprintf(&b, "F%d", key - win.VK_F1 + 1); return strings.to_string(b)
	case win.VK_VOLUME_MUTE:       strings.write_string(&b, "Mute key"); return strings.to_string(b)
	case win.VK_VOLUME_DOWN:       strings.write_string(&b, "Volume down key"); return strings.to_string(b)
	case win.VK_VOLUME_UP:         strings.write_string(&b, "Volume up key"); return strings.to_string(b)
	case win.VK_MEDIA_NEXT_TRACK:  strings.write_string(&b, "Next track"); return strings.to_string(b)
	case win.VK_MEDIA_PREV_TRACK:  strings.write_string(&b, "Previous track"); return strings.to_string(b)
	case win.VK_MEDIA_STOP:        strings.write_string(&b, "Stop key"); return strings.to_string(b)
	case win.VK_MEDIA_PLAY_PAUSE:  strings.write_string(&b, "Play key"); return strings.to_string(b)
	}
	TO_SCAN_CODE :: 4 // with 0xE0 above it for the keys of the extended block
	scan := win.MapVirtualKeyW(key, TO_SCAN_CODE)
	switch key { // where Windows answers with another key, mostly one of the number pad
	case win.VK_PRIOR ..= win.VK_DOWN, win.VK_INSERT, win.VK_DELETE, win.VK_NUMLOCK: scan |= 0xE000
	case win.VK_SNAPSHOT: scan = 0xE037
	case win.VK_PAUSE:    scan = 0x45
	case win.VK_BROWSER_BACK ..= win.VK_BROWSER_HOME, win.VK_LAUNCH_MAIL ..= win.VK_LAUNCH_APP2: scan = 0 // no name
	}
	flags := (scan & 0xFF) << 16 | (1 << 24 if scan & 0xFF00 != 0 else 0)
	wide: [64]u16
	if n := GetKeyNameTextW(i32(flags), raw_data(wide[:]), len(wide)); n > 0 {
		name, _ := win.utf16_to_utf8(wide[:n], context.temp_allocator)
		strings.write_string(&b, name)
	} else {
		fmt.sbprintf(&b, "Key %d", key)
	}
	return strings.to_string(b)
}

// Ends the wait for a hot key without changing it.
hot_key_cancel :: proc() {
	if !hot.capturing { return }
	hot.capturing = false
	register_all()
}

draw_hot_keys_dialog :: proc(w, h: f32) {
	ROW, COLUMN, FIELD, MIDI, BETWEEN :: 38, 424, 156, 126, 32
	per_column := (len(Action) + 1) / 2
	r := dialog_frame("Hot keys, MIDI and OSC", w, h, 2 * COLUMN + BETWEEN + 40, 41 + 62 + f32(per_column) * ROW + 52 + 68)
	text({r.x + 20, r.y + 48, r.width - 40, 20}, "These work while another app is in front. Other apps no longer receive the hot keys.", theme.muted, .Small)
	for column in 0 ..< 2 {
		x := r.x + 20 + f32(column) * (COLUMN + BETWEEN) + COLUMN
		text({x - MIDI - 6 - FIELD, r.y + 76, FIELD, 20}, "HOT KEY", theme.muted, .Label, .Center)
		text({x - MIDI, r.y + 76, MIDI, 20}, "MIDI", theme.muted, .Label, .Center)
	}
	top := r.y + 41 + 58
	for action, i in Action {
		x := r.x + 20 + f32(i / per_column) * (COLUMN + BETWEEN)
		y := top + f32(i % per_column) * ROW
		text({x, y, COLUMN - FIELD - MIDI - 6, ROW}, ACTION_NAMES[action])
		draw_midi_field({x + COLUMN - MIDI, y + 4, MIDI, ROW - 8}, action)
		if action != .Volume { hot_key_field({x + COLUMN - MIDI - 6 - FIELD, y + 4, FIELD, ROW - 8}, action) }
	}
	y := top + f32(per_column) * ROW + 6
	rl.DrawRectangleRec({r.x + 20, snap(y), r.width - 40, 1}, theme.border)
	draw_osc_row({r.x + 20, y + 6, r.width - 40, 38})
	if primary_button({"hot-keys-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Done") { app.dialog = .None }
}

@(private="file")
hot_key_field :: proc(r: rl.Rectangle, action: Action) {
	id := Id{"hot-key", int(action)}
	choosing := hot.capturing && hot.target == action
	label, color := "Not set", theme.muted
	switch {
	case choosing:                      label, color = "Press the keys…", theme.accent
	case app.hot_keys[action].key != 0: label, color = hot_key_name(app.hot_keys[action]), theme.warn if hot.refused[action] else theme.text
	}
	sunken(r, 7, warmth(id, hovered(r) || ui.active == id))
	text_fitted(inset(r, 8, 0), label, color, .Body, .Center)
	if choosing { outline(r, theme.accent, 7) }
	if hovered(r) {
		switch {
		case choosing:            tooltip("Esc keeps it as it was, Delete removes it")
		case hot.refused[action]: tooltip("Windows or another app uses this one already. Click to choose another")
		case:                     tooltip("Click, then press the keys. Right-click removes them")
		}
		if rl.IsMouseButtonPressed(.RIGHT) && !hot.capturing {
			app.hot_keys[action] = {}
			register_all()
		}
	}
	if clicked(id, r) && hot.held == 0 {
		midi_learn_cancel()
		capture_begin(action)
	}
}
