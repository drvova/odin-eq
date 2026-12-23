package audio

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

// Which apps play to a device, and whether one of them holds it in exclusive mode.

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention="system", private="file")
foreign kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: u32, name: [^]u16, size: ^u32) -> win.BOOL ---
}

@(private="file") IID_Session_Manager := win.GUID{0x77AA99A0, 0x1BD6, 0x484F, {0x8B, 0xC7, 0x2C, 0x65, 0x4C, 0x9A, 0x9B, 0x6F}}
@(private="file") IID_Session_Control := win.GUID{0xBFB7FF88, 0x7239, 0x4FC9, {0x8F, 0xA2, 0x07, 0xC9, 0x50, 0xBE, 0x9C, 0x6D}}

@(private) Session_State :: enum i32 { Inactive, Active, Expired }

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
	sessions := app_sessions(device)
	defer app_sessions_free(sessions)
	found: [Session_State]string
	several: [Session_State]bool
	for session in sessions {
		if session.state == .Expired || session.system || session.process == 0 || session.process == win.GetCurrentProcessId() { continue }
		name, state := process_name(session.process), session.state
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

// A stream, or several sharing one volume, that an app has on a device.
@(private)
App_Session :: struct {
	control: ^Object,
	state:   Session_State,
	process: u32,
	system:  bool, // the sounds of Windows itself
}

// In the temporary allocator; release them with app_sessions_free. COM must be initialized.
@(private)
app_sessions :: proc(device: ^Device) -> []App_Session {
	list := make([dynamic]App_Session, context.temp_allocator)
	manager, sessions: ^Object
	defer { release(&sessions); release(&manager) }
	if device_activate(cstring16(raw_data(device.id.wasapi[:])), &IID_Session_Manager, &manager) < 0 { return nil }
	if (proc "system" (^Object, ^^Object) -> win.HRESULT)(manager.vtable[5])(manager, &sessions) < 0 { return nil }
	count: i32
	if (proc "system" (^Object, ^i32) -> win.HRESULT)(sessions.vtable[3])(sessions, &count) < 0 { return nil }
	for i in 0 ..< count {
		session: ^Object
		defer release(&session)
		if (proc "system" (^Object, i32, ^^Object) -> win.HRESULT)(sessions.vtable[4])(sessions, i, &session) < 0 { continue }
		found: App_Session
		if (proc "system" (^Object, ^win.GUID, ^^Object) -> win.HRESULT)(session.vtable[0])(session, &IID_Session_Control, &found.control) < 0 { continue }
		if (proc "system" (^Object, ^Session_State) -> win.HRESULT)(found.control.vtable[3])(found.control, &found.state) < 0 ||
		   (proc "system" (^Object, ^u32) -> win.HRESULT)(found.control.vtable[14])(found.control, &found.process) < 0 {
			release(&found.control)
			continue
		}
		found.system = (proc "system" (^Object) -> win.HRESULT)(found.control.vtable[15])(found.control) == 0
		append(&list, found)
	}
	return list[:]
}

@(private)
app_sessions_free :: proc(sessions: []App_Session) { for &s in sessions { release(&s.control) } }

// The product description of the program, as Task Manager shows it, or its file name.
@(private)
process_name :: proc(id: u32) -> string {
	name, _, _ := program_of(id)
	return name
}

// The same, the name of its file and the whole path. All are temporary, and empty when Windows does not tell.
program_of :: proc(id: u32) -> (name, file, path: string) {
	process := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, id)
	if process == nil { return }
	defer win.CloseHandle(process)
	buffer: [win.MAX_PATH_WIDE]u16
	length := u32(len(buffer))
	if !QueryFullProcessImageNameW(process, 0, raw_data(buffer[:]), &length) { return }
	wide := cstring16(raw_data(buffer[:]))
	path, _ = win.wstring_to_utf8(wide, -1, context.temp_allocator)
	file = filepath.base(path)

	if size := win.GetFileVersionInfoSizeW(wide, nil); size > 0 {
		info := make([]byte, size, context.temp_allocator)
		languages: ^[2]u16
		bytes: u32
		if win.GetFileVersionInfoW(wide, 0, size, raw_data(info)) &&
		   win.VerQueryValueW(raw_data(info), `\VarFileInfo\Translation`, (^rawptr)(&languages), &bytes) && bytes >= 4 {
			key := description_key(languages^)
			value: [^]u16
			if win.VerQueryValueW(raw_data(info), win.utf8_to_wstring(key), (^rawptr)(&value), &bytes) && bytes > 1 {
				description, _ := win.wstring_to_utf8(cstring16(value), -1, context.temp_allocator)
				if description = strings.trim_space(description); description != "" { return description, file, path }
			}
		}
	}
	return filepath.stem(file), file, path
}

@(private="file")
description_key :: proc(language: [2]u16) -> string {
	return fmt.tprintf(`\StringFileInfo\%04x%04x\FileDescription`, language[0], language[1])
}
