package audio

import "core:fmt"
import "core:math"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

import "../dsp"

// Exclusive-mode WASAPI output. It bypasses the Windows mixer and runs the DAC at
// the requested rate. miniaudio only offers the device's configured rate here, so
// the few COM interfaces involved are called directly.

foreign import avrt "system:Avrt.lib"

@(default_calling_convention="system", private)
foreign avrt {
	AvSetMmThreadCharacteristicsW :: proc(task: cstring16, index: ^u32) -> win.HANDLE ---
	AvRevertMmThreadCharacteristics :: proc(handle: win.HANDLE) -> win.BOOL ---
}

RATES := [?]int{44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 705_600, 768_000}

@(private)
Encoding :: enum { None, Int32, Int24_In_32, Int24, Int16 }

encoding_bits :: proc(encoding: Encoding) -> uint {
	switch encoding {
	case .None:
	case .Int32:               return 32
	case .Int24_In_32, .Int24: return 24
	case .Int16:               return 16
	}
	return 0
}

// What a device supports, queried without opening it.
Capabilities :: struct {
	mix_rate:  int, // the rate Windows mixes at; 0 when the query failed
	exclusive: [len(RATES)]Encoding, // the most precise format per rate
}

supports_exclusive :: proc(c: ^Capabilities, rate: int) -> bool {
	for r, i in RATES {
		if r == rate { return c.exclusive[i] != .None }
	}
	return false
}

// What to do when the output cannot play the source's rate, or "" when it can. The result
// lives in the temporary allocator.
@(private)
rate_error :: proc(c: ^Capabilities, source_rate, factor: int) -> string {
	if supports_exclusive(c, source_rate * factor) { return "" }
	for rate in ([]int{48_000, 44_100, 96_000, 88_200, 192_000, 176_400}) {
		if !supports_exclusive(c, rate * factor) { continue }
		return fmt.tprintf("This output has no exclusive %v kHz mode. Set the captured device to %v kHz in Windows.", f64(source_rate * factor) / 1000, f64(rate) / 1000)
	}
	return "This output has no suitable exclusive mode. Turn exclusive mode or upsampling off."
}

@(private)
Exclusive :: struct {
	id:       [64]u16,
	rate:     int,
	encoding: Encoding,
	out:      ^Out_Ring,
	thread:   ^thread.Thread,
	opened:   sync.Sema,
	error:    win.HRESULT, // valid after `opened`
	stop:     bool, // atomic
	failed:   bool, // atomic, set when the device disappears while running
}

@(private="file") CLSID_Enumerator  := win.GUID{0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}}
@(private="file") IID_Enumerator    := win.GUID{0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}}
@(private="file") IID_Audio_Client  := win.GUID{0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}}
@(private="file") IID_Render_Client := win.GUID{0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}}
@(private="file") SUBTYPE_PCM       := win.GUID{1, 0, 0x10, {0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71}}

@(private="file") CLSCTX_ALL :: 0x17
@(private="file") MODE_EXCLUSIVE :: 1
@(private="file") STREAM_EVENT_CALLBACK :: 0x0004_0000
@(private="file") E_BUFFER_NOT_ALIGNED :: 0x8889_0019
@(private) E_DEVICE_IN_USE :: 0x8889_000A
@(private="file") E_EXCLUSIVE_NOT_ALLOWED :: 0x8889_000E

// WAVEFORMATEXTENSIBLE
@(private)
Wave_Format :: struct #packed {
	tag, channels:                u16,
	rate, bytes_per_second:       u32,
	frame_bytes, container, size: u16,
	valid_bits:                   u16,
	channel_mask:                 u32,
	subtype:                      win.GUID,
}

@(private)
Object :: struct { vtable: [^]rawptr }

@(private)
release :: proc(o: ^^Object) {
	if o^ == nil { return }
	(proc "system" (^Object) -> u32)(o^.vtable[2])(o^)
	o^ = nil
}

@(private="file")
wave_format :: proc(rate: int, encoding: Encoding) -> Wave_Format {
	container, valid: u16
	switch encoding {
	case .None:
	case .Int32:       container, valid = 32, 32
	case .Int24_In_32: container, valid = 32, 24
	case .Int24:       container, valid = 24, 24
	case .Int16:       container, valid = 16, 16
	}
	frame := 2 * container / 8
	return {0xFFFE, 2, u32(rate), u32(rate) * u32(frame), frame, container, 22, valid, 3, SUBTYPE_PCM}
}

@(private)
client_open :: proc(id: cstring16) -> (client: ^Object, hr: win.HRESULT) {
	hr = device_activate(id, &IID_Audio_Client, &client)
	return
}

// Opens one of the interfaces a device offers.
@(private)
device_activate :: proc(id: cstring16, iid: ^win.GUID, object: ^^Object) -> (hr: win.HRESULT) {
	enumerator, device: ^Object
	defer { release(&device); release(&enumerator) }
	hr = win.CoCreateInstance(&CLSID_Enumerator, nil, CLSCTX_ALL, &IID_Enumerator, (^rawptr)(&enumerator))
	if hr < 0 { return }
	hr = (proc "system" (^Object, cstring16, ^^Object) -> win.HRESULT)(enumerator.vtable[5])(enumerator, id, &device)
	if hr < 0 { return }
	hr = (proc "system" (^Object, ^win.GUID, u32, rawptr, ^^Object) -> win.HRESULT)(device.vtable[3])(device, iid, CLSCTX_ALL, nil, object)
	return
}

capabilities_query :: proc(device: ^Device) -> (c: Capabilities) {
	// Matches the apartment type file dialogs need on the UI thread.
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	client, hr := client_open(cstring16(raw_data(device.id.wasapi[:])))
	if hr < 0 { return }
	defer release(&client)

	mix: ^Wave_Format
	if (proc "system" (^Object, ^^Wave_Format) -> win.HRESULT)(client.vtable[8])(client, &mix) >= 0 {
		c.mix_rate = int(mix.rate)
		win.CoTaskMemFree(mix)
	}
	for rate, i in RATES {
		for encoding in Encoding {
			if encoding == .None { continue }
			format := wave_format(rate, encoding)
			if (proc "system" (^Object, i32, ^Wave_Format, rawptr) -> win.HRESULT)(client.vtable[7])(client, MODE_EXCLUSIVE, &format, nil) == 0 {
				c.exclusive[i] = encoding
				break
			}
		}
	}
	return
}

@(private)
exclusive_start :: proc(x: ^Exclusive, device: ^Device, caps: ^Capabilities, rate: int, out: ^Out_Ring) -> (error: string) {
	x^ = {rate = rate, out = out}
	for r, i in RATES {
		if r == rate { x.encoding = caps.exclusive[i] }
	}
	if x.encoding == .None { return "The output device does not support this sample rate in exclusive mode." }
	for c, i in device.id.wasapi { x.id[i] = u16(c) }

	x.thread = thread.create_and_start_with_data(x, exclusive_thread)
	if x.thread == nil { return "The output thread could not be started." }
	sync.sema_wait(&x.opened)
	if x.error >= 0 { return "" }
	thread.destroy(x.thread)
	x.thread = nil
	switch u32(x.error) {
	case E_DEVICE_IN_USE:         return "Another app is using the output device exclusively."
	case E_EXCLUSIVE_NOT_ALLOWED: return "Exclusive mode is turned off for this device in Windows sound settings."
	}
	return "The output device refused exclusive mode."
}

@(private)
exclusive_stop :: proc(x: ^Exclusive) {
	if x.thread == nil { return }
	sync.atomic_store(&x.stop, true)
	thread.destroy(x.thread) // joins
	x.thread = nil
}

@(private="file")
exclusive_thread :: proc(data: rawptr) {
	x := (^Exclusive)(data)
	com := win.CoInitializeEx(nil, .MULTITHREADED)
	defer if com >= 0 { win.CoUninitialize() }

	client, render: ^Object
	defer { release(&render); release(&client) }
	event := win.CreateEventW(nil, false, false, nil)
	defer win.CloseHandle(event)
	frames: u32

	x.error = stream_open(x, &client, &render, event, &frames)
	opened := x.error >= 0
	sync.sema_post(&x.opened)
	if !opened { return }

	task: u32
	boost := AvSetMmThreadCharacteristicsW("Pro Audio", &task)
	defer if boost != nil { AvRevertMmThreadCharacteristics(boost) }

	dither := Dither{0x9E37_79B9_7F4A_7C15}
	for !sync.atomic_load(&x.stop) {
		if win.WaitForSingleObject(event, 2000) != win.WAIT_OBJECT_0 || !stream_fill(x, render, frames, &dither) {
			sync.atomic_store(&x.failed, true)
			break
		}
	}
	(proc "system" (^Object) -> win.HRESULT)(client.vtable[11])(client) // Stop
}

@(private="file")
stream_open :: proc(x: ^Exclusive, client, render: ^^Object, event: win.HANDLE, frames: ^u32) -> (hr: win.HRESULT) {
	Initialize :: proc "system" (^Object, i32, u32, i64, i64, ^Wave_Format, rawptr) -> win.HRESULT
	format := wave_format(x.rate, x.encoding)
	period := i64(PERIOD_MS * 10_000) // 100 ns units
	id := cstring16(raw_data(x.id[:]))

	client^, hr = client_open(id)
	if hr < 0 { return }
	hr = Initialize(client^.vtable[3])(client^, MODE_EXCLUSIVE, STREAM_EVENT_CALLBACK, period, period, &format, nil)
	if u32(hr) == E_BUFFER_NOT_ALIGNED {
		// The documented recovery: ask for the aligned size and open a new client with it.
		hr = (proc "system" (^Object, ^u32) -> win.HRESULT)(client^.vtable[4])(client^, frames)
		if hr < 0 { return }
		period = i64(math.round(1e7 * f64(frames^) / f64(x.rate)))
		release(client)
		client^, hr = client_open(id)
		if hr < 0 { return }
		hr = Initialize(client^.vtable[3])(client^, MODE_EXCLUSIVE, STREAM_EVENT_CALLBACK, period, period, &format, nil)
	}
	if hr < 0 { return }
	hr = (proc "system" (^Object, ^u32) -> win.HRESULT)(client^.vtable[4])(client^, frames)
	if hr < 0 { return }
	hr = (proc "system" (^Object, win.HANDLE) -> win.HRESULT)(client^.vtable[13])(client^, event)
	if hr < 0 { return }
	hr = (proc "system" (^Object, ^win.GUID, ^^Object) -> win.HRESULT)(client^.vtable[14])(client^, &IID_Render_Client, render)
	if hr < 0 { return }

	// The first buffer must be queued before the stream starts.
	dither: Dither
	if !stream_fill(x, render^, frames^, &dither, silent = true) { return min(win.HRESULT) }
	return (proc "system" (^Object) -> win.HRESULT)(client^.vtable[10])(client^)
}

@(private="file")
stream_fill :: proc(x: ^Exclusive, render: ^Object, frames: u32, dither: ^Dither, silent := false) -> bool {
	SILENT_FLAG :: 2
	data: [^]byte
	if (proc "system" (^Object, u32, ^[^]byte) -> win.HRESULT)(render.vtable[3])(render, frames, &data) < 0 { return false }
	if !silent {
		format := wave_format(x.rate, x.encoding)
		buffer: [BLOCK]dsp.Frame
		for start := 0; start < int(frames); start += BLOCK {
			block := buffer[:min(BLOCK, int(frames) - start)]
			out_ring_read(x.out, block)
			encode(block, data[start * int(format.frame_bytes):], x.encoding, dither)
		}
	}
	return (proc "system" (^Object, u32, u32) -> win.HRESULT)(render.vtable[4])(render, frames, SILENT_FLAG if silent else 0) >= 0
}

@(private)
Dither :: struct { state: u64 }

// Triangular noise of +-1 step, which makes rounding error independent of the signal.
@(private)
dither_next :: proc(d: ^Dither) -> f64 {
	d.state ~= d.state << 13
	d.state ~= d.state >> 7
	d.state ~= d.state << 17
	return (f64(u32(d.state)) - f64(u32(d.state >> 32))) / (1 << 32)
}

@(private)
encode :: proc(block: []dsp.Frame, data: [^]byte, encoding: Encoding, dither: ^Dither) {
	bits := encoding_bits(encoding)
	if bits == 0 { return }
	scale := f64(int(1) << (bits - 1))
	for frame, i in block {
		for sample, side in frame {
			// A value the format can hold needs no rounding and so no dither. This keeps
			// silence silent and passes unprocessed audio through bit for bit.
			exact := sample * scale
			noise := dither_next(dither) if exact != math.round(exact) else 0
			v := i32(clamp(math.round(exact + noise), -scale, scale - 1))
			at := i * 2 + side
			#partial switch encoding {
			case .Int32:       ([^]i32)(data)[at] = v
			case .Int24_In_32: ([^]i32)(data)[at] = v << 8 // valid bits sit at the top
			case .Int16:       ([^]i16)(data)[at] = i16(v)
			case .Int24:
				data[at * 3 + 0] = byte(v)
				data[at * 3 + 1] = byte(v >> 8)
				data[at * 3 + 2] = byte(v >> 16)
			}
		}
	}
}
