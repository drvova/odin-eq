package audio

import "core:slice"
import "core:strings"
import "core:time"
import win "core:sys/windows"

// The volume of each app that plays, by device, the same that the Windows volume mixer
// shows and remembers. It applies before a loopback capture, so it changes what EQ receives.

@(private="file") IID_App_Volume := win.GUID{0x87CE5498, 0x68D6, 0x44E5, {0x92, 0x15, 0x6D, 0xA4, 0x7E, 0xF8, 0x83, 0xD8}}
@(private="file") IID_App_Meter  := win.GUID{0xC02216F6, 0x8C67, 0x4B5B, {0x9D, 0x00, 0xD0, 0x08, 0xE7, 0x3E, 0x00, 0x64}}

SYSTEM_SOUNDS :: "System sounds"

@(private="file")
Stream :: struct {
	process:       u32,
	volume, meter: ^Object, // owned; `meter` can be nil
}

// One or more streams of the same program, controlled together.
Mixer_App :: struct {
	name:    string, // owned
	device:  string, // owned; the name of the one it plays to
	path:    string, // owned; its program file, "" when unknown
	streams: [dynamic]Stream,
	volume:  f32, // 0 to 1, of the loudest stream
	muted:   bool, // all of them
	peak:    f32, // linear, now, before `volume`
	level:   f32, // free for the caller, kept while the app stays listed
}

// Zero is an empty mixer. UI thread only.
Mixer :: struct {
	apps:      [dynamic]Mixer_App,
	listed_at: time.Tick,
}

// Reads levels and volumes, and every second which apps there are. With `hold`, the list
// stays as it is, so that nothing moves under the pointer. The apps of the device `first` come first.
mixer_update :: proc(m: ^Mixer, devices: []Device, first: string, hold: bool) {
	INTERVAL :: time.Second
	if m.listed_at == {} || (!hold && time.tick_since(m.listed_at) > INTERVAL) {
		list_apps(m, devices, first)
		m.listed_at = time.tick_now()
	}
	for &app in m.apps {
		app.volume, app.peak, app.muted = 0, 0, true
		for s in app.streams {
			level, peak: f32
			muted: win.BOOL
			if (proc "system" (^Object, ^f32) -> win.HRESULT)(s.volume.vtable[4])(s.volume, &level) >= 0 { app.volume = max(app.volume, level) }
			if (proc "system" (^Object, ^win.BOOL) -> win.HRESULT)(s.volume.vtable[6])(s.volume, &muted) >= 0 && !muted { app.muted = false }
			if s.meter != nil && (proc "system" (^Object, ^f32) -> win.HRESULT)(s.meter.vtable[3])(s.meter, &peak) >= 0 { app.peak = max(app.peak, peak) }
		}
	}
}

mixer_close :: proc(m: ^Mixer) {
	free_apps(&m.apps)
	m^ = {}
}

mixer_set_volume :: proc(app: ^Mixer_App, volume: f32) {
	app.volume = clamp(volume, 0, 1)
	for s in app.streams { (proc "system" (^Object, f32, ^win.GUID) -> win.HRESULT)(s.volume.vtable[3])(s.volume, app.volume, nil) }
}

mixer_set_muted :: proc(app: ^Mixer_App, muted: bool) {
	app.muted = muted
	for s in app.streams { (proc "system" (^Object, win.BOOL, ^win.GUID) -> win.HRESULT)(s.volume.vtable[5])(s.volume, win.BOOL(muted), nil) }
}

// Mutes all other apps. If they are already, all can be heard again.
mixer_only :: proc(m: ^Mixer, index: int) {
	alone := !m.apps[index].muted
	for app, i in m.apps { if i != index && !app.muted { alone = false } }
	for &app, i in m.apps { mixer_set_muted(&app, !alone && i != index) }
}

@(private="file")
free_apps :: proc(apps: ^[dynamic]Mixer_App) {
	for &app in apps {
		for &s in app.streams { release(&s.meter); release(&s.volume) }
		delete(app.streams)
		delete(app.name)
		delete(app.path)
		delete(app.device)
	}
	delete(apps^)
}

@(private="file")
list_apps :: proc(m: ^Mixer, devices: []Device, first: string) {
	before := m.apps
	defer free_apps(&before)
	m.apps = {}
	for &device in devices { list_device(m, before[:], &device, own = device.name == first) }
	first := first
	context.user_ptr = &first
	slice.sort_by(m.apps[:], proc(a, b: Mixer_App) -> bool {
		first := (^string)(context.user_ptr)^
		if a.device != b.device {
			if (a.device == first) != (b.device == first) { return a.device == first }
			return a.device < b.device
		}
		if (a.name == SYSTEM_SOUNDS) != (b.name == SYSTEM_SOUNDS) { return b.name == SYSTEM_SOUNDS }
		return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
	})
}

// Every device has system sounds, so they are listed only for the `own` one.
@(private="file")
list_device :: proc(m: ^Mixer, before: []Mixer_App, device: ^Device, own: bool) {
	sessions := app_sessions(device)
	defer app_sessions_free(sessions)
	for session in sessions {
		if session.state == .Expired || session.process == win.GetCurrentProcessId() || (session.system && !own) { continue }
		stream := Stream{process = session.process}
		query := (proc "system" (^Object, ^win.GUID, ^^Object) -> win.HRESULT)(session.control.vtable[0])
		if query(session.control, &IID_App_Volume, &stream.volume) < 0 { continue }
		if query(session.control, &IID_App_Meter, &stream.meter) < 0 { stream.meter = nil }

		name, path := SYSTEM_SOUNDS, ""
		if !session.system {
			name = ""
			// Reading the name opens the program's file, so only once per process.
			find: for app in before { for s in app.streams { if s.process == session.process { name, path = app.name, app.path; break find } } }
			if name == "" { name, _, path = program_of(session.process) }
			if name == "" { name = "Unknown app" }
		}
		index := -1
		for app, i in m.apps { if app.name == name && app.device == device.name { index = i; break } }
		if index < 0 {
			index = len(m.apps)
			append(&m.apps, Mixer_App{name = strings.clone(name), path = strings.clone(path), device = strings.clone(device.name)})
			for app in before { if app.name == name && app.device == device.name { m.apps[index].level = app.level; break } }
		}
		append(&m.apps[index].streams, stream)
	}
}
