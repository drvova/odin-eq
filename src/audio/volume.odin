package audio

import win "core:sys/windows"

@(private="file") IID_Endpoint_Volume := win.GUID{0x5CDF2C82, 0x841E, 0x4546, {0x97, 0x22, 0x0C, 0xF7, 0x40, 0x78, 0x22, 0x9A}}

// The volume Windows applies to a device, 0 to 1, which loopback capture is subject to.
// 1 when it cannot be read, or when the hardware applies it, after the point of capture.
device_volume :: proc(device: ^Device) -> f32 {
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	endpoint: ^Object
	defer release(&endpoint)
	if device_activate(cstring16(raw_data(device.id.wasapi[:])), &IID_Endpoint_Volume, &endpoint) < 0 { return 1 }
	hardware: u32
	VOLUME, MUTE :: 1, 2
	if (proc "system" (^Object, ^u32) -> win.HRESULT)(endpoint.vtable[19])(endpoint, &hardware) < 0 { return 1 }
	muted: win.BOOL
	if hardware & MUTE == 0 && (proc "system" (^Object, ^win.BOOL) -> win.HRESULT)(endpoint.vtable[15])(endpoint, &muted) >= 0 && muted { return 0 }
	level: f32 = 1
	if hardware & VOLUME == 0 && (proc "system" (^Object, ^f32) -> win.HRESULT)(endpoint.vtable[9])(endpoint, &level) < 0 { return 1 }
	return level
}
