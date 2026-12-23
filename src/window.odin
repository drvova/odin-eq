package main

import "base:runtime"
import win "core:sys/windows"
import rl "vendor:raylib"

// The top bar replaces the system title bar. The window keeps its native styles,
// so snapping, shadows and the maximise animation still come from Windows.

WINDOW_TITLE :: "Odin EQ"

@(private="file") original_proc: win.WNDPROC
@(private="file") last_bar_press: f64

@(private="file")
handle :: proc() -> win.HWND { return win.HWND(rl.GetWindowHandle()) }

// Opt the process into per-monitor DPI awareness so that WindowScaleDPI
// reports the real display scale instead of the system default. Combined
// with WINDOW_HIGHDPI, the backbuffer is sized in physical pixels
// and `GetRenderWidth` / `GetRenderHeight` is the honest layout frame.
enable_dpi_awareness :: proc() {
	if !win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) { win.SetProcessDPIAware() }
}

window_init_frame :: proc() {
	hwnd := handle()
	original_proc = transmute(win.WNDPROC)win.SetWindowLongPtrW(hwnd, win.GWLP_WNDPROC, transmute(win.LONG_PTR)win.WNDPROC(frame_proc))
	for metric, kind in ([2]i32{win.SM_CXSMICON, win.SM_CXICON}) { // the title bar's, then the taskbar's
		win.SendMessageW(hwnd, win.WM_SETICON, win.WPARAM(kind), win.LPARAM(uintptr(window_icon(hwnd, metric))))
	}
	margins := win.MARGINS{0, 0, 1, 0} // a non-empty frame keeps the window shadow
	win.DwmExtendFrameIntoClientArea(hwnd, &margins)
	// The size asked for at the start can be larger than a small or strongly scaled screen.
	area, r := work_area(hwnd), win.RECT{}
	win.GetWindowRect(hwnd, &r)
	width, height := min(r.right - r.left, area.right - area.left), min(r.bottom - r.top, area.bottom - area.top)
	if width < r.right - r.left || height < r.bottom - r.top {
		win.SetWindowPos(hwnd, nil, (area.left + area.right - width) / 2, (area.top + area.bottom - height) / 2, width, height, win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	}
	win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, win.SWP_FRAMECHANGED | win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
}

// The program's icon from eq.rc, at the size `metric` has on the window's screen.
window_icon :: proc(hwnd: win.HWND, metric: i32) -> win.HICON {
	size := win.GetSystemMetricsForDpi(metric, win.GetDpiForWindow(hwnd))
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	return win.HICON(win.LoadImageW(instance, cstring16(win.MAKEINTRESOURCEW(1)), win.IMAGE_ICON, size, size, win.LR_DEFAULTCOLOR))
}

// The window's screen without the taskbar.
@(private="file")
work_area :: proc "contextless" (hwnd: win.HWND) -> win.RECT {
	info := win.MONITORINFO{cbSize = size_of(win.MONITORINFO)}
	win.GetMonitorInfoW(win.MonitorFromWindow(hwnd, .MONITOR_DEFAULTTONEAREST), &info)
	return info.rcWork
}

// False for the setup wizard, whose size is fixed.
@(private="file")
resizable :: proc "contextless" (hwnd: win.HWND) -> bool {
	return u32(win.GetWindowLongPtrW(hwnd, win.GWL_STYLE)) & u32(win.WS_THICKFRAME) != 0
}

@(private="file")
border_px :: proc "contextless" (hwnd: win.HWND) -> i32 {
	dpi := win.GetDpiForWindow(hwnd)
	return win.GetSystemMetricsForDpi(win.SM_CYSIZEFRAME, dpi) + win.GetSystemMetricsForDpi(win.SM_CXPADDEDBORDER, dpi)
}

@(private="file")
frame_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	switch msg {
	case win.WM_NCCALCSIZE:
		if wparam == 0 { break }
		if win.IsZoomed(hwnd) {
			// A maximised window overhangs the screen by its border.
			area := &(^win.NCCALCSIZE_PARAMS)(uintptr(lparam)).rgrc[0]
			b := border_px(hwnd)
			area.left += b; area.top += b; area.right -= b; area.bottom -= b
		}
		return 0
	case win.WM_GETMINMAXINFO:
		if !resizable(hwnd) { break }
		result := win.CallWindowProcW(original_proc, hwnd, msg, wparam, lparam)
		area, scale := work_area(hwnd), f32(win.GetDpiForWindow(hwnd)) / 96
		(^win.MINMAXINFO)(uintptr(lparam)).ptMinTrackSize = {
			min(i32(MIN_WIDTH * scale), area.right - area.left),
			min(i32(MIN_HEIGHT * scale), area.bottom - area.top),
		}
		return result
	case win.WM_SYSCOMMAND:
		// Alt+F4 and the taskbar close as the button does. A bare WM_CLOSE quits: the setup sends it before an update.
		if wparam & 0xFFF0 != win.SC_CLOSE { break }
		if flyout_shown() { flyout_close(); return 0 }
		if !resizable(hwnd) { break }
		window_close()
		return 0
	case win.WM_NCHITTEST:
		if win.IsZoomed(hwnd) || !resizable(hwnd) { return win.HTCLIENT }
		x, y := i32(i16(lparam & 0xFFFF)), i32(i16((lparam >> 16) & 0xFFFF))
		r: win.RECT
		win.GetWindowRect(hwnd, &r)
		b := border_px(hwnd)
		left, right, top, bottom := x < r.left + b, x >= r.right - b, y < r.top + b, y >= r.bottom - b
		switch {
		case top && left:     return win.HTTOPLEFT
		case top && right:    return win.HTTOPRIGHT
		case bottom && left:  return win.HTBOTTOMLEFT
		case bottom && right: return win.HTBOTTOMRIGHT
		case left:            return win.HTLEFT
		case right:           return win.HTRIGHT
		case top:             return win.HTTOP
		case bottom:          return win.HTBOTTOM
		}
		return win.HTCLIENT
	}
	return win.CallWindowProcW(original_proc, hwnd, msg, wparam, lparam)
}

// Call after the bar's widgets, so that a press on one of them is already claimed.
window_drag_area :: proc(r: rl.Rectangle) {
	if !hovered(r) || !rl.IsMouseButtonPressed(.LEFT) { return }
	now := rl.GetTime()
	if now - last_bar_press < 0.35 && resizable(handle()) {
		last_bar_press = 0
		window_toggle_maximized()
		return
	}
	last_bar_press = now
	hwnd := handle()
	win.ReleaseCapture()
	win.SendMessageW(hwnd, win.WM_NCLBUTTONDOWN, win.HTCAPTION, 0) // returns when the move ends
	win.PostMessageW(hwnd, win.WM_LBUTTONUP, 0, 0)                 // the move swallowed the real one
}

window_maximized :: proc() -> bool { return bool(win.IsZoomed(handle())) }

window_toggle_maximized :: proc() {
	win.ShowWindow(handle(), win.SW_RESTORE if window_maximized() else win.SW_MAXIMIZE)
}

window_minimize :: proc() { win.ShowWindow(handle(), win.SW_MINIMIZE) }

window_show :: proc(window: win.HWND) {
	if win.IsIconic(window) { win.ShowWindow(window, win.SW_RESTORE) }
	win.SetForegroundWindow(window)
}

// Ends the program. Goes through the system, so that anything listening for a close still sees it.
window_quit :: proc() { win.PostMessageW(handle(), win.WM_CLOSE, 0, 0) }

// What the close button does: EQ goes on in the background, unless the user wants it to quit.
window_close :: proc() {
	if app.close_quits { window_quit(); return }
	window_hide()
	if !app.background_told { tray_tell("EQ is still running", "Click this icon for the volume mixer and to open EQ. Right-click it to quit."); app.background_told = true }
}

// Minimized first, because raylib then sleeps between messages instead of drawing.
// `window_show` undoes both.
window_hide :: proc() {
	win.ShowWindow(handle(), win.SW_SHOWMINNOACTIVE)
	win.ShowWindow(handle(), win.SW_HIDE)
}

// Two copies would process the sound twice and overwrite each other's settings. Returns
// true if one is running already, after bringing its window to the front.
show_running_instance :: proc() -> bool {
	marker := win.CreateEventW(nil, true, false, RUNNING_MARKER)
	if marker == nil || win.GetLastError() != win.ERROR_ALREADY_EXISTS { return false }
	if window := running_window(); window != nil { window_show(window) }
	return true
}

// Exists for as long as a copy runs; Windows closes the handle with the process.
@(private="file") RUNNING_MARKER :: "Local\\OdinEQ.Running"

app_running :: proc() -> bool {
	marker := OpenEventW(win.SYNCHRONIZE, false, RUNNING_MARKER)
	if marker == nil { return false }
	win.CloseHandle(marker)
	return true
}

// The window of the copy that runs. The class, which raylib's windows have, keeps an
// Explorer window showing a folder of the same name from being taken for it.
running_window :: proc() -> win.HWND { return win.FindWindowW("GLFW30", WINDOW_TITLE) }

foreign import kernel32 "system:Kernel32.lib"

@(private="file", default_calling_convention="system")
foreign kernel32 {
	OpenEventW :: proc(access: win.DWORD, inherit: win.BOOL, name: win.LPCWSTR) -> win.HANDLE ---
}
