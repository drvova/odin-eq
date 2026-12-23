package audio

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

// Finds out whether another app holds a device in exclusive mode, and which one.

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention="system", private="file")
foreign kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: u32, name: [^]u16, size: ^u32) -> win.BOOL ---
}

@(private="file") IID_Session_Manager := win.GUID{0x77AA99A0, 0x1BD6, 0x484F, {0x8B, 0xC7, 0x2C, 0x65, 0x4C, 0x9A, 0x9B, 0x6F}}
@(private="file") IID_Session_Control := win.GUID{0xBFB7FF88, 0x7239, 0x4FC9, {0x8F, 0xA2, 0x07, 0xC9, 0x50, 0xBE, 0x9C, 0x6D}}

@(private="file") Session_State :: enum i32 { Inactive, Active, Expired }

// Whether the device refuses shared streams because an app opened it exclusively.
// Asking opens a stream without starting it, so don't call this for a cable that no
// app has open: Windows could then settle on a format before the player does.
device_held :: proc(device: ^Device) -> bool {
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	client, hr := client_open(cstring16(raw_data(device.id.wasapi[:])))
	if hr < 0 { return u32(hr) == E_DEVICE_IN_USE }
	defer release(&client)
	mix: ^Wave_Format
	hr = (proc "system" (^Object, ^^Wave_Format) -> win.HRESULT)(client.vtable[8])(client, &mix)
	if hr < 0 { return u32(hr) == E_DEVICE_IN_USE }
	defer win.CoTaskMemFree(mix)
	MODE_SHARED :: 0
	hr = (proc "system" (^Object, i32, u32, i64, i64, ^Wave_Format, rawptr) -> win.HRESULT)(client.vtable[3])(client, MODE_SHARED, 0, PERIOD_MS * 10_000, 0, mix, nil)
	return u32(hr) == E_DEVICE_IN_USE
}

// Name of the app holding the device, in the temporary allocator. Windows lists the
// apps with a stream on a device but not which stream is exclusive, so this returns
// "" when several qualify rather than blaming the wrong one.
device_holder :: proc(device: ^Device) -> string {
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	manager, sessions: ^Object
	defer { release(&sessions); release(&manager) }
	if device_activate(cstring16(raw_data(device.id.wasapi[:])), &IID_Session_Manager, &manager) < 0 { return "" }
	if (proc "system" (^Object, ^^Object) -> win.HRESULT)(manager.vtable[5])(manager, &sessions) < 0 { return "" }
	count: i32
	if (proc "system" (^Object, ^i32) -> win.HRESULT)(sessions.vtable[3])(sessions, &count) < 0 { return "" }

	found: [Session_State]string
	several: [Session_State]bool
	for i in 0 ..< count {
		session, control: ^Object
		defer { release(&control); release(&session) }
		if (proc "system" (^Object, i32, ^^Object) -> win.HRESULT)(sessions.vtable[4])(sessions, i, &session) < 0 { continue }
		if (proc "system" (^Object, ^win.GUID, ^^Object) -> win.HRESULT)(session.vtable[0])(session, &IID_Session_Control, &control) < 0 { continue }
		state: Session_State
		process: u32
		if (proc "system" (^Object, ^Session_State) -> win.HRESULT)(control.vtable[3])(control, &state) < 0 || state == .Expired { continue }
		if (proc "system" (^Object, ^u32) -> win.HRESULT)(control.vtable[14])(control, &process) < 0 { continue }
		system_sounds := (proc "system" (^Object) -> win.HRESULT)(control.vtable[15])(control) == 0
		if system_sounds || process == 0 || process == win.GetCurrentProcessId() { continue }
		name := process_name(process)
		switch {
		case name == "" || (found[state] != "" && found[state] != name): several[state] = true
		case: found[state] = name
		}
	}
	for state in ([]Session_State{.Active, .Inactive}) {
		if several[state] { return "" }
		if found[state] != "" { return found[state] }
	}
	return ""
}

// The product description of the program, as Task Manager shows it, or its file name.
@(private="file")
process_name :: proc(id: u32) -> string {
	process := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, id)
	if process == nil { return "" }
	defer win.CloseHandle(process)
	path: [win.MAX_PATH_WIDE]u16
	length := u32(len(path))
	if !QueryFullProcessImageNameW(process, 0, raw_data(path[:]), &length) { return "" }
	wide := cstring16(raw_data(path[:]))

	if size := win.GetFileVersionInfoSizeW(wide, nil); size > 0 {
		info := make([]byte, size, context.temp_allocator)
		languages: ^[2]u16
		bytes: u32
		if win.GetFileVersionInfoW(wide, 0, size, raw_data(info)) &&
		   win.VerQueryValueW(raw_data(info), `\VarFileInfo\Translation`, (^rawptr)(&languages), &bytes) && bytes >= 4 {
			key := description_key(languages^)
			value: [^]u16
			if win.VerQueryValueW(raw_data(info), win.utf8_to_wstring(key), (^rawptr)(&value), &bytes) && bytes > 1 {
				name, _ := win.wstring_to_utf8(cstring16(value), -1, context.temp_allocator)
				if name = strings.trim_space(name); name != "" { return name }
			}
		}
	}
	full, _ := win.wstring_to_utf8(wide, -1, context.temp_allocator)
	return filepath.stem(full)
}

@(private="file")
description_key :: proc(language: [2]u16) -> string {
	return fmt.tprintf(`\StringFileInfo\%04x%04x\FileDescription`, language[0], language[1])
}
