package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"

// The notification-area icon and its menu. Windows delivers its messages while raylib
// polls events, so the handler only records the choice and the main loop acts on it.

@(private="file") TRAY_MESSAGE :: win.WM_APP + 1
@(private="file") OUTPUT_BASE  :: 100 // menu commands from here on choose an output
@(private="file") PRESET_BASE  :: 1000 // and from here on a preset

@(private="file")
Tray_Command :: enum { None, Show, Mixer, Power, Bypass, Quit }

@(private="file")
Tray :: struct {
	icon:            win.NOTIFYICONDATAW,
	taskbar_created: u32, // broadcast when Explorer restarts and has lost all icons
	command:         int, // a Tray_Command, OUTPUT_BASE + device index or PRESET_BASE + library index
}

@(private="file") tray: Tray

// Lets menus follow the dark setting of Windows. Windows has no documented call for it;
// where this one is missing, menus stay light.
@(private="file")
allow_dark_menus :: proc() {
	SET_PREFERRED_APP_MODE := uintptr(135) // exported by number only
	ALLOW_DARK :: 1
	library := win.LoadLibraryExW("uxtheme.dll", nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32})
	if library == nil { return }
	set_mode := cast(proc "system" (mode: i32) -> i32)win.GetProcAddress(library, transmute(cstring)SET_PREFERRED_APP_MODE)
	if set_mode != nil { set_mode(ALLOW_DARK) }
}

tray_init :: proc() {
	allow_dark_menus()
	window := win.HWND(rl.GetWindowHandle())
	tray.taskbar_created = win.RegisterWindowMessageW("TaskbarCreated")
	tray.icon = {
		cbSize           = size_of(win.NOTIFYICONDATAW),
		hWnd             = window,
		uID              = 1,
		uFlags           = win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP,
		uCallbackMessage = TRAY_MESSAGE,
		hIcon            = window_icon(window, win.SM_CXSMICON),
	}
	copy(tray.icon.szTip[:], win.utf8_to_utf16("Odin EQ", context.temp_allocator))
	win.SetWindowSubclass(window, tray_window_proc, 1, 0)
	win.Shell_NotifyIconW(win.NIM_ADD, &tray.icon)
	// raylib sleeps until the next window message while minimized. The timer keeps
	// the main loop turning, so a lost or blocked device still recovers.
	win.SetTimer(window, 1, 1000, nil)
}

tray_destroy :: proc() {
	win.Shell_NotifyIconW(win.NIM_DELETE, &tray.icon)
	win.DestroyIcon(tray.icon.hIcon)
}

// A notification from the icon.
tray_tell :: proc(title, message: string) {
	told := tray.icon
	told.uFlags = win.NIF_INFO
	copy(told.szInfoTitle[:len(told.szInfoTitle) - 1], win.utf8_to_utf16(title, context.temp_allocator))
	copy(told.szInfo[:len(told.szInfo) - 1], win.utf8_to_utf16(message, context.temp_allocator))
	win.Shell_NotifyIconW(win.NIM_MODIFY, &told)
}

// Carries out the last menu choice. Returns true when the user chose to quit.
tray_update :: proc() -> (quit: bool) {
	command := tray.command
	tray.command = 0
	if command >= PRESET_BASE {
		index := command - PRESET_BASE
		if index < len(app.library) { library_open(app.library[index]) }
		return false
	}
	if command >= OUTPUT_BASE {
		index := command - OUTPUT_BASE
		if index < len(app.engine.devices) { choose_device(&app.output, app.engine.devices[index].name) }
		return false
	}
	switch Tray_Command(command) {
	case .None:
	case .Show:   open_main_window()
	case .Mixer:  mixer_toggle()
	case .Power:  toggle_power()
	case .Bypass: toggle_bypass()
	case .Quit:   return true
	}
	return false
}

@(private="file")
tray_window_proc :: proc "system" (window: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: win.UINT_PTR, _: win.DWORD_PTR) -> win.LRESULT {
	switch message {
	case win.WM_ENDSESSION:
		// Windows is shutting down and ends the process without returning to main.
		if w != 0 {
			context = runtime.default_context()
			finish_recording()
			follow_end()
			route_restore()
			session_save()
		}
	case TRAY_MESSAGE:
		context = runtime.default_context()
		switch u32(l) {
		case win.WM_LBUTTONUP: tray.command = int(Tray_Command.Mixer)
		case win.WM_RBUTTONUP: tray_menu(window)
		}
		return 0
	case tray.taskbar_created:
		win.Shell_NotifyIconW(win.NIM_ADD, &tray.icon)
	}
	return win.DefSubclassProc(window, message, w, l)
}

@(private="file")
tray_menu :: proc(window: win.HWND) {
	refresh_devices()
	library_refresh()
	item :: proc(menu: win.HMENU, command: int, label: string, checked := false) {
		literal, _ := strings.replace_all(label, "&", "&&", context.temp_allocator) // a single one marks a shortcut key
		win.AppendMenuW(menu, win.MF_STRING | (win.MF_CHECKED if checked else 0), win.UINT_PTR(command), win.utf8_to_wstring(literal))
	}
	outputs := win.CreatePopupMenu()
	for d, i in app.engine.devices { item(outputs, OUTPUT_BASE + i, d.name, d.name == app.output) }
	presets := win.CreatePopupMenu()
	for name, i in app.library { item(presets, PRESET_BASE + i, name, name == app.presets[app.preset].name) }
	menu := win.CreatePopupMenu()
	defer win.DestroyMenu(menu) // and its submenus
	item(menu, int(Tray_Command.Show), "Open EQ")
	item(menu, int(Tray_Command.Mixer), "Volume mixer")
	win.SetMenuDefaultItem(menu, u32(Tray_Command.Mixer), 0) // bold, as it is what a click on the icon does
	win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
	win.AppendMenuW(menu, win.MF_POPUP, win.UINT_PTR(uintptr(outputs)), "Play to")
	win.AppendMenuW(menu, win.MF_POPUP | (win.MF_GRAYED if len(app.library) == 0 else 0), win.UINT_PTR(uintptr(presets)), "Preset")
	item(menu, int(Tray_Command.Bypass), "Bypass", app.bypass)
	item(menu, int(Tray_Command.Power), "Stop" if audio_wanted() else "Start")
	win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
	item(menu, int(Tray_Command.Quit), "Quit")

	at: win.POINT
	win.GetCursorPos(&at)
	win.SetForegroundWindow(window) // or the menu would stay open after a click elsewhere
	choice := win.TrackPopupMenu(menu, win.TPM_RETURNCMD | win.TPM_NONOTIFY | win.TPM_RIGHTBUTTON, at.x, at.y, 0, window, nil)
	if choice != 0 { tray.command = int(choice) }
}

// ---- Devices that are held by another app or missing ----

// Another app can take the captured device exclusively. While it plays, a cable still
// delivers its audio; once it pauses, every other app is locked out until it lets go.
Input_Block :: struct {
	active:     bool,
	waiting:    bool, // audio could not start; retry until the device is free or back
	recover_until: f64, // after losing a device, any failure to start is retried until then
	holder:     string, // owned; "" when unknown
	next_check: f64,
}

// Whether audio runs or will by itself as soon as its devices are available.
audio_wanted :: proc() -> bool { return app.engine.running || app.block.waiting }

block_clear :: proc() {
	set_string(&app.block.holder, "")
	app.block = {}
}

// The chosen device that is not connected, or "".
missing_device :: proc() -> string {
	for name in ([]string{app.output, app.source}) {
		if _, ok := audio.engine_find_device(app.engine, name); !ok { return name }
	}
	return ""
}

// Checks now whether another app holds the input, and remembers who.
block_detect :: proc() -> bool {
	app.block.active = false
	device, ok := audio.engine_find_device(app.engine, app.source)
	if !ok || !audio.device_held(device) { return false }
	app.block.active = true
	set_string(&app.block.holder, audio.device_holder(device))
	return true
}

block_update :: proc() {
	INTERVAL :: 2 // seconds
	if app.engine.running && !audio.engine_input_idle(app.engine) {
		if app.block.active { block_clear() }
		return
	}
	if !audio_wanted() || rl.GetTime() < app.block.next_check { return }
	app.block.next_check = rl.GetTime() + INTERVAL
	if !app.block.waiting {
		if !block_detect() { block_clear() }
		return
	}
	audio.engine_refresh_devices(app.engine)
	if missing_device() != "" { app.block.active = false; return }
	if block_detect() { return }
	start_audio()
	if app.engine.running { query_capabilities() }
}

block_holder :: proc() -> string {
	return app.block.holder if app.block.holder != "" else "another app"
}

block_status :: proc() -> string {
	if app.block.active { return fmt.tprintf("Input blocked by %s", block_holder()) }
	if name := missing_device(); name != "" { return fmt.tprintf("Waiting for %s to be connected", name) }
	return "Reconnecting audio…"
}
