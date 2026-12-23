package main

import "core:math"
import win "core:sys/windows"
import rl "vendor:raylib"

// The volume mixer beside the clock, for use while EQ is closed or minimized. raylib has only one
// window, so this is the main one, small and without a taskbar button until it closes again.
// It is cloaked while it changes, or the content of the other form would show for a moment.

Flyout_Wish :: enum { Nothing, Open_EQ, Open_Settings }

@(private="file") CLOAKED_FRAMES :: 3
@(private="file") MARGIN :: 12
@(private="file") RESTORE_TO_MAXIMIZED :: 2 // WPF_RESTORETOMAXIMIZED

@(private="file")
flyout: struct {
	shown, focused: bool,
	before:         win.WINDOWPLACEMENT, // of the main window
	was_visible:    bool, // minimized, and not hidden
	style, ex_style: win.LONG_PTR,
	at:             win.POINT, // where it was asked for
	corner:         bool, // by a key, so it goes to the corner instead
	closed_at:      f64,
	cloaked:        int, // frames until it may be seen
}

flyout_shown :: proc() -> bool { return flyout.shown }

// Opens or closes the mixer, wherever it can be used: in the window if that is open.
mixer_toggle :: proc(by_key := false) {
	window := win.HWND(rl.GetWindowHandle())
	if flyout.shown { flyout_close(); return }
	if win.IsWindowVisible(window) && !win.IsIconic(window) {
		if app.dialog == .Mixer && rl.IsWindowFocused() { app.dialog = .None; return }
		if app.dialog == .None { app.dialog = .Mixer }
		window_show(window)
		return
	}
	// A click on the icon has just closed it by taking the focus, and means only that.
	if !by_key && rl.GetTime() - flyout.closed_at < 0.4 { return }
	flyout_open(window, by_key)
}

// Shows the main window, also from the mixer beside the clock.
open_main_window :: proc() {
	window := win.HWND(rl.GetWindowHandle())
	if flyout.shown { flyout_close() }
	if win.IsIconic(window) { cloak(window, true); flyout.cloaked = CLOAKED_FRAMES }
	window_show(window)
}

flyout_update :: proc() {
	window := win.HWND(rl.GetWindowHandle())
	wish := app.flyout_wants
	app.flyout_wants = .Nothing
	if wish != .Nothing { open_main_window() }
	if wish == .Open_Settings { app.dialog = .Settings }
	if flyout.cloaked > 0 {
		flyout.cloaked -= 1
		if flyout.cloaked == 0 { cloak(window, false) }
	}
	if !flyout.shown || rl.IsMouseButtonDown(.LEFT) { return }
	if win.GetForegroundWindow() == window { flyout.focused = true } else if flyout.focused { flyout_close(); return }
	place(window) // apps come and go
}

@(private="file")
flyout_open :: proc(window: win.HWND, by_key: bool) {
	refresh_devices()
	library_refresh()
	flyout.before = {length = size_of(win.WINDOWPLACEMENT)}
	win.GetWindowPlacement(window, &flyout.before)
	flyout.was_visible = bool(win.IsWindowVisible(window))
	flyout.shown, flyout.focused, flyout.corner = true, false, by_key
	win.GetCursorPos(&flyout.at)
	app.mixer_scroll = 0
	update_mixer() // its height follows from the apps

	cloak(window, true)
	flyout.cloaked = CLOAKED_FRAMES
	animated(window, false)
	flyout.style, flyout.ex_style = win.GetWindowLongPtrW(window, win.GWL_STYLE), win.GetWindowLongPtrW(window, win.GWL_EXSTYLE)
	win.SetWindowLongPtrW(window, win.GWL_STYLE, flyout.style &~ win.LONG_PTR(win.WS_THICKFRAME | win.WS_MAXIMIZEBOX))
	win.SetWindowLongPtrW(window, win.GWL_EXSTYLE, flyout.ex_style &~ win.LONG_PTR(win.WS_EX_APPWINDOW) | win.LONG_PTR(win.WS_EX_TOOLWINDOW))
	small := flyout.before
	small.flags, small.showCmd = 0, u32(win.SW_SHOWNORMAL)
	small.rcNormalPosition = {flyout.at.x, flyout.at.y, flyout.at.x + FLYOUT_WIDTH, flyout.at.y + FLYOUT_WIDTH}
	win.SetWindowPlacement(window, &small)
	place(window) // first onto its screen, whose scale the size then follows
	place(window)
	win.SetForegroundWindow(window)
}

flyout_close :: proc() {
	window := win.HWND(rl.GetWindowHandle())
	flyout.shown = false
	flyout.closed_at = rl.GetTime()
	cloak(window, true)
	win.SetWindowPos(window, win.HWND_NOTOPMOST, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOACTIVATE)
	win.ShowWindow(window, win.SW_HIDE) // the taskbar notices a changed style only while it is hidden
	win.SetWindowLongPtrW(window, win.GWL_STYLE, flyout.style &~ win.LONG_PTR(win.WS_VISIBLE))
	win.SetWindowLongPtrW(window, win.GWL_EXSTYLE, flyout.ex_style)
	// Back to its old size first and only then minimized, as raylib misses it when both happen at once
	// and would go on drawing.
	maximized := flyout.before.flags & RESTORE_TO_MAXIMIZED != 0
	flyout.before.showCmd = u32(win.SW_SHOWMAXIMIZED if maximized else win.SW_SHOWNOACTIVATE)
	win.SetWindowPlacement(window, &flyout.before)
	win.ShowWindow(window, win.SW_SHOWMINNOACTIVE)
	if !flyout.was_visible { win.ShowWindow(window, win.SW_HIDE) }
	animated(window, true)
	cloak(window, false)
	flyout.cloaked = 0
}

// Beside the taskbar, near the pointer or in the corner.
@(private="file")
place :: proc(window: win.HWND) {
	info := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
	win.GetMonitorInfoW(win.MonitorFromPoint(flyout.at, .MONITOR_DEFAULTTONEAREST), &info)
	area, scale := info.rcWork, f32(win.GetDpiForWindow(window)) / 96
	margin := i32(MARGIN * scale)
	width, height := i32(FLYOUT_WIDTH * scale), i32(math.ceil(flyout_height(f32(area.bottom - area.top - 2 * margin) / scale) * scale))
	x := area.right if flyout.corner else flyout.at.x - width / 2
	x = clamp(x, area.left + margin, area.right - margin - width)
	y := area.bottom - margin - height
	if area.top > info.rcMonitor.top { y = area.top + margin } // the taskbar is at the top
	now: win.RECT
	win.GetWindowRect(window, &now)
	if now == {x, y, x + width, y + height} { return }
	win.SetWindowPos(window, win.HWND_TOPMOST, x, y, width, height, win.SWP_NOACTIVATE | win.SWP_FRAMECHANGED)
}

@(private="file")
cloak :: proc(window: win.HWND, on: bool) {
	value := win.BOOL(on)
	win.DwmSetWindowAttribute(window, u32(win.DWMWINDOWATTRIBUTE.DWMWA_CLOAK), &value, size_of(value))
}

@(private="file")
animated :: proc(window: win.HWND, on: bool) {
	value := win.BOOL(!on)
	win.DwmSetWindowAttribute(window, u32(win.DWMWINDOWATTRIBUTE.DWMWA_TRANSITIONS_FORCEDISABLED), &value, size_of(value))
}
