package audio

import win "core:sys/windows"

// Windows has no documented way to choose the default output from a program. This is the
// interface its own Sound settings use, unchanged since Windows 7.
@(private="file") CLSID_Policy_Config := win.GUID{0x870AF99C, 0x171D, 0x4F9E, {0xAF, 0x0D, 0xE6, 0x3D, 0xF4, 0x0C, 0x2B, 0xC9}}
@(private="file") IID_Policy_Config   := win.GUID{0xF8679F50, 0x850A, 0x41CF, {0x9C, 0x72, 0x43, 0x0F, 0x29, 0x02, 0x90, 0xC8}}

// Makes a device the one apps play to. The separate default for calls stays as it is.
device_make_default :: proc(device: ^Device) -> bool {
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	policy: ^Object
	defer release(&policy)
	CLSCTX_ALL :: 23
	if win.CoCreateInstance(&CLSID_Policy_Config, nil, CLSCTX_ALL, &IID_Policy_Config, (^rawptr)(&policy)) < 0 { return false }
	Role :: enum i32 { Console, Multimedia }
	for role in Role {
		if (proc "system" (^Object, cstring16, Role) -> win.HRESULT)(policy.vtable[13])(policy, cstring16(raw_data(device.id.wasapi[:])), role) < 0 { return false }
	}
	return true
}
