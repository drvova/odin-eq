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

@(private="file")
Tray_Command :: enum { None, Show, Power, Bypass, Quit }

@(private="file")
Tray :: struct {
	icon:            win.NOTIFYICONDATAW,
	taskbar_created: u32, // broadcast when Explorer restarts and has lost all icons
	command:         int, // a Tray_Command, or OUTPUT_BASE + device index
}

@(private="file") tray: Tray

tray_init :: proc() {
	window := win.HWND(rl.GetWindowHandle())
	tray.taskbar_created = win.RegisterWindowMessageW("TaskbarCreated")
	tray.icon = {
		cbSize           = size_of(win.NOTIFYICONDATAW),
		hWnd             = window,
		uID              = 1,
		uFlags           = win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP,
		uCallbackMessage = TRAY_MESSAGE,
		hIcon            = tray_icon(),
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

// Carries out the last menu choice. Returns true when the user chose to quit.
tray_update :: proc() -> (quit: bool) {
	command := tray.command
	tray.command = 0
	if command >= OUTPUT_BASE {
		index := command - OUTPUT_BASE
		if index < len(app.engine.devices) { choose_device(&app.output, app.engine.devices[index].name) }
		return false
	}
	switch Tray_Command(command) {
	case .None:
	case .Show:
		window := win.HWND(rl.GetWindowHandle())
		if win.IsIconic(window) { win.ShowWindow(window, win.SW_RESTORE) }
		win.SetForegroundWindow(window)
	case .Power:  if audio_wanted() { stop_audio() } else { start_audio() }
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
			session_save()
		}
	case TRAY_MESSAGE:
		context = runtime.default_context()
		switch u32(l) {
		case win.WM_LBUTTONUP: tray.command = int(Tray_Command.Show)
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
	item :: proc(menu: win.HMENU, command: int, label: string, checked := false) {
		literal, _ := strings.replace_all(label, "&", "&&", context.temp_allocator) // a single one marks a shortcut key
		win.AppendMenuW(menu, win.MF_STRING | (win.MF_CHECKED if checked else 0), win.UINT_PTR(command), win.utf8_to_wstring(literal))
	}
	outputs := win.CreatePopupMenu()
	for d, i in app.engine.devices { item(outputs, OUTPUT_BASE + i, d.name, d.name == app.output) }
	menu := win.CreatePopupMenu()
	defer win.DestroyMenu(menu) // and its submenu
	item(menu, int(Tray_Command.Show), "Show EQ")
	win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
	win.AppendMenuW(menu, win.MF_POPUP, win.UINT_PTR(uintptr(outputs)), "Play to")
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

// Three faders, drawn here so the program needs no resource file.
@(private="file")
tray_icon :: proc() -> win.HICON {
	SIZE :: 32
	mask: [SIZE * SIZE / 8]u8
	pixels: [SIZE * SIZE][4]u8 // BGRA
	for knob, i in ([3]int{20, 9, 15}) {
		centre := 6 + i * 10
		for y in 2 ..< SIZE - 2 {
			for x in centre - 4 ..= centre + 3 {
				on_knob := abs(y - knob) <= 3
				on_track := x == centre - 1 || x == centre
				if on_knob { pixels[y * SIZE + x] = {190, 214, 104, 255} } else if on_track { pixels[y * SIZE + x] = {168, 154, 146, 255} }
			}
		}
	}
	return win.CreateIcon(nil, SIZE, SIZE, 1, 32, (^win.BYTE)(&mask[0]), (^win.BYTE)(&pixels[0][0]))
}

// ---- Input held by another app ----

// Another app can take the captured device exclusively. While it plays, a cable still
// delivers its audio; once it pauses, every other app is locked out until it lets go.
Input_Block :: struct {
	active:     bool,
	waiting:    bool, // audio could not start; retry once the device is free
	holder:     string, // owned; "" when unknown
	next_check: f64,
}

// Whether audio runs or will by itself as soon as the input is free.
audio_wanted :: proc() -> bool { return app.engine.running || app.block.waiting }

block_clear :: proc() {
	set_string(&app.block.holder, "")
	app.block = {}
}

// Checks now whether another app holds the input, and remembers who.
block_detect :: proc() -> bool {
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
	if block_detect() { return }
	if app.block.waiting { start_audio() } else { block_clear() }
}

block_holder :: proc() -> string {
	return app.block.holder if app.block.holder != "" else "another app"
}

block_status :: proc() -> string { return fmt.tprintf("Input blocked by %s", block_holder()) }
