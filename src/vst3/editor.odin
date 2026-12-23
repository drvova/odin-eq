package vst3

import "base:runtime"
import win "core:sys/windows"

// The plugin's own window. Its messages arrive through the main loop like those of EQ.

@(private)
Editor :: struct {
	vtable:   ^Frame_VTable, // the frame, through which a plugin asks for another size
	plugin:   ^Plugin,
	view:     ^View,
	window:   win.HWND,
	resizing: bool, // by us; Windows reports it as if the user did it
}

@(private)
Frame_VTable :: struct {
	using _:     Unknown_VTable,
	resize_view: proc "system" (this: ^Editor, view: ^View, size: ^View_Rect) -> Result,
}

@(private="file")
frame_vtable := Frame_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = this if iid^ == UNKNOWN || iid^ == PLUG_FRAME else nil
		return OK if object^ != nil else NO_INTERFACE
	},
	add_ref = uncounted, release = uncounted,
	resize_view = proc "system" (this: ^Editor, view: ^View, size: ^View_Rect) -> Result {
		context = runtime.default_context()
		if size == nil || view == nil || view != this.view { return INVALID }
		if this.window != nil { fit(this, size^) }
		view->on_size(size)
		return OK
	},
}

@(private="file") HWND_TYPE :: "HWND"

editor_open :: proc(p: ^Plugin, owner: win.HWND) -> (error: string) {
	e := &p.editor
	if e.view != nil { win.SetForegroundWindow(e.window); return "" }
	if p.controller == nil { return "has no window" }
	e^ = {vtable = &frame_vtable, plugin = p, view = p.controller->create_view("editor")}
	if e.view == nil || e.view->is_type_supported(HWND_TYPE) != OK { drop(&e.view); return "has no window" }

	CLASS := cstring16("OdinEQPlugin")
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	class := win.WNDCLASSEXW{
		cbSize = size_of(win.WNDCLASSEXW), style = win.CS_DBLCLKS, lpfnWndProc = window_proc, hInstance = instance,
		hCursor = win.LoadCursorW(nil, cstring16(win._IDC_ARROW)), hbrBackground = win.HBRUSH(win.GetStockObject(win.BLACK_BRUSH)), lpszClassName = CLASS,
	}
	win.RegisterClassExW(&class) // fails when it is known already
	style := win.WS_CAPTION | win.WS_SYSMENU | win.WS_CLIPCHILDREN
	if e.view->can_resize() == OK { style |= win.WS_THICKFRAME }
	e.window = win.CreateWindowExW(0, CLASS, win.utf8_to_wstring(p.name), style, win.CW_USEDEFAULT, win.CW_USEDEFAULT, 400, 300, owner, nil, instance, nil)
	if e.window == nil { drop(&e.view); return "could not show its window" }
	win.SetWindowLongPtrW(e.window, win.GWLP_USERDATA, win.LONG_PTR(uintptr(e)))

	e.view->set_frame(e)
	rescale(e)
	size: View_Rect
	if e.view->get_size(&size) == OK { fit(e, size) }
	if e.view->attached(e.window, HWND_TYPE) != OK { editor_close(p); return "could not show its window" }
	if e.view->get_size(&size) == OK { fit(e, size) } // some know it only now
	win.ShowWindow(e.window, win.SW_SHOW)
	return ""
}

editor_is_open :: proc(p: ^Plugin) -> bool { return p.editor.view != nil }

editor_close :: proc(p: ^Plugin) {
	e := &p.editor
	if e.view == nil { return }
	view := e.view
	e.view = nil // nothing may reach it any more
	view->set_frame(nil)
	view->removed()
	view->release()
	if e.window != nil { win.DestroyWindow(e.window) }
	e.window = nil
	p.dirty = true // not every plugin tells what changed
}

@(private="file")
rescale :: proc(e: ^Editor) {
	scaled := query(e.view, VIEW_SCALE, View_Scale)
	if scaled == nil { return }
	scaled->set_content_scale_factor(f32(win.GetDpiForWindow(e.window)) / win.USER_DEFAULT_SCREEN_DPI)
	scaled->release()
}

// Gives the window an inside as large as the view.
@(private="file")
fit :: proc(e: ^Editor, size: View_Rect) {
	r := outside(e.window, size)
	e.resizing = true
	win.SetWindowPos(e.window, nil, 0, 0, r.right - r.left, r.bottom - r.top, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	e.resizing = false
}

@(private="file")
outside :: proc(window: win.HWND, size: View_Rect) -> win.RECT {
	r := win.RECT{0, 0, size.right - size.left, size.bottom - size.top}
	win.AdjustWindowRectExForDpi(&r, win.DWORD(win.GetWindowLongPtrW(window, win.GWL_STYLE)), false, 0, win.GetDpiForWindow(window))
	return r
}

@(private="file")
window_proc :: proc "system" (window: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	e := (^Editor)(uintptr(win.GetWindowLongPtrW(window, win.GWLP_USERDATA)))
	if e == nil || e.view == nil { return win.DefWindowProcW(window, message, w, l) }
	switch message {
	case win.WM_CLOSE:
		editor_close(e.plugin)
		return 0
	case win.WM_SIZE:
		if e.resizing || w == win.SIZE_MINIMIZED { return 0 }
		inside: win.RECT
		win.GetClientRect(window, &inside)
		size := View_Rect{0, 0, inside.right, inside.bottom}
		e.view->on_size(&size)
		return 0
	case win.WM_SIZING: // the user drags an edge, and the plugin may allow only some sizes
		r := (^win.RECT)(uintptr(l))
		frame := outside(window, {})
		extra := [2]i32{frame.right - frame.left, frame.bottom - frame.top}
		size := View_Rect{0, 0, r.right - r.left - extra.x, r.bottom - r.top - extra.y}
		if e.view->check_size_constraint(&size) != OK { return 0 }
		width, height := size.right - size.left + extra.x, size.bottom - size.top + extra.y
		LEFT, TOP, TOP_LEFT, TOP_RIGHT, BOTTOM_LEFT :: 1, 3, 4, 5, 7
		if w == LEFT || w == TOP_LEFT || w == BOTTOM_LEFT { r.left = r.right - width } else { r.right = r.left + width }
		if w == TOP || w == TOP_LEFT || w == TOP_RIGHT { r.top = r.bottom - height } else { r.bottom = r.top + height }
		return 1
	case win.WM_DPICHANGED:
		r := (^win.RECT)(uintptr(l))
		win.SetWindowPos(window, nil, r.left, r.top, 0, 0, win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
		rescale(e)
		size: View_Rect
		if e.view->get_size(&size) == OK { fit(e, size) }
		return 0
	}
	return win.DefWindowProcW(window, message, w, l)
}
