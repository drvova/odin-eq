package main

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "remote"

// MIDI controllers and OSC apps, which do the same as the hot keys. Windows announces both
// to the window, which also wakes the main loop while EQ is minimized.

foreign import winmm "system:Winmm.lib"
foreign import winsock "system:Ws2_32.lib"

@(private="file") Midi_Input :: distinct rawptr

@(private="file")
Midi_Caps :: struct {
	maker, product: u16,
	version:        u32,
	name:           [32]u16,
	support:        u32,
}

@(default_calling_convention="system", private="file")
foreign winmm {
	midiInGetNumDevs :: proc() -> u32 ---
	midiInGetDevCapsW :: proc(device: uintptr, caps: ^Midi_Caps, size: u32) -> u32 ---
	midiInOpen :: proc(input: ^Midi_Input, device: u32, callback, instance: uintptr, flags: u32) -> u32 ---
	midiInStart :: proc(input: Midi_Input) -> u32 ---
	midiInReset :: proc(input: Midi_Input) -> u32 ---
	midiInClose :: proc(input: Midi_Input) -> u32 ---
}

@(default_calling_convention="system")
foreign winsock {
	WSAAsyncSelect :: proc(socket: win.SOCKET, window: win.HWND, message: u32, events: i32) -> i32 ---
}

@(private="file") MM_MIM_DATA :: 0x3C3
NETWORK_MESSAGE :: win.WM_APP + 2

Osc_Access :: enum { Off, This_PC, Network }
OSC_PORT :: 9000 // until the user sets another

Osc_Config :: struct { access: Osc_Access, port: f64 } // f64 for the number field

@(private="file")
control: struct {
	inputs:     [dynamic]Midi_Input,
	names:      string, // owned; of the devices when they were opened, to notice changes
	busy:       string, // owned; a device that another app holds
	next_check: f64,
	arrived:    [dynamic]u32, // packed messages since the main loop last looked
	values:     [Action]int, // the last from each control
	knob:       remote.Pickup,
	waiting:    bool, // the knob moved without having reached the volume yet
	learning:   bool, // the next control becomes that of `target`
	target:     Action,

	socket:     net.UDP_Socket,
	listening:  Osc_Config, // what `socket` is open for, or was refused for
	refused:    bool,
}

remote_init :: proc() { win.SetWindowSubclass(win.HWND(rl.GetWindowHandle()), remote_window_proc, 3, 0) }

remote_destroy :: proc() {
	midi_close()
	osc_close()
}

@(private="file")
remote_window_proc :: proc "system" (window: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: win.UINT_PTR, _: win.DWORD_PTR) -> win.LRESULT {
	context = runtime.default_context()
	switch message {
	case MM_MIM_DATA:
		LIMIT :: 4096 // a fault in a controller must not fill the memory
		if len(control.arrived) < LIMIT { append(&control.arrived, u32(l)) }
		return 0
	case NETWORK_MESSAGE:
		return 0 // the main loop reads the sockets
	}
	return win.DefSubclassProc(window, message, w, l)
}

remote_update :: proc() {
	if app.dialog != .Hot_Keys { control.learning = false }
	if rl.IsMouseButtonDown(.LEFT) { return } // after the drag, as with hot keys
	midi_devices()
	osc_open()
	acted := false
	for packed in control.arrived { acted |= midi_receive(packed) }
	clear(&control.arrived)
	acted |= osc_receive()
	if acted { compile() } // see hot_keys_update
}

// ---- MIDI ----

@(private="file")
midi_wanted :: proc() -> bool {
	if control.learning { return true }
	for c in app.midi { if c.kind != .None { return true } }
	return false
}

// Opens every input, and again when one is plugged in or out. Only while a control is in
// use, because many drivers serve a single app.
@(private="file")
midi_devices :: proc() {
	INTERVAL :: 2 // seconds
	if !midi_wanted() { midi_close(); return }
	if rl.GetTime() < control.next_check { return }
	control.next_check = rl.GetTime() + INTERVAL
	names := strings.builder_make(context.temp_allocator)
	count := midiInGetNumDevs()
	for i in 0 ..< count { fmt.sbprintf(&names, "%s\n", midi_name(i)) }
	if strings.to_string(names) == control.names && (count == 0 || len(control.inputs) > 0) { return }

	midi_close()
	set_string(&control.names, strings.to_string(names))
	for i in 0 ..< count {
		CALLBACK_WINDOW, ALLOCATED :: 0x10000, 4
		input: Midi_Input
		switch midiInOpen(&input, i, uintptr(rl.GetWindowHandle()), 0, CALLBACK_WINDOW) {
		case 0:
			midiInStart(input)
			append(&control.inputs, input)
		case ALLOCATED: set_string(&control.busy, midi_name(i))
		}
	}
	control.next_check = rl.GetTime() + INTERVAL
}

@(private="file")
midi_name :: proc(device: u32) -> string {
	caps: Midi_Caps
	if midiInGetDevCapsW(uintptr(device), &caps, size_of(caps)) != 0 { return "" }
	name, _ := win.utf16_to_utf8(caps.name[:], context.temp_allocator)
	return strings.trim_right_null(name)
}

@(private="file")
midi_close :: proc() {
	for input in control.inputs { midiInReset(input); midiInClose(input) }
	clear(&control.inputs)
	set_string(&control.names, "")
	set_string(&control.busy, "")
	control.next_check = 0
}

@(private="file")
midi_receive :: proc(packed: u32) -> (acted: bool) {
	source, value, ok := remote.midi_decode(packed)
	if !ok { return }
	if control.learning {
		// The volume needs a knob or fader. A button counts when it is pressed.
		if control.target == .Volume ? source.kind != .Controller : !remote.midi_pressed(source.kind, 0, value) { return }
		for &other in app.midi { if other == source { other = {} } }
		app.midi[control.target] = source
		control.values[control.target] = value
		control.knob = {}
		control.learning = false
		return
	}
	for bound, action in app.midi {
		if bound != source { continue }
		if action == .Volume {
			moved: bool
			app.volume_db, moved = remote.pickup_move(&control.knob, value, app.volume_db)
			if !moved && !control.waiting { note("Turn the knob to the present volume, %s, to take over.", format_number(app.volume_db, .Decibels)) }
			control.waiting = !moved
			acted |= moved
		} else if remote.midi_pressed(source.kind, control.values[action], value) {
			perform(action)
			acted = true
		}
		control.values[action] = value
	}
	return
}

// ---- OSC ----

@(private="file")
osc_open :: proc() {
	if app.osc == control.listening { return }
	osc_close()
	control.listening = app.osc
	if app.osc.access == .Off { return }
	address: net.Address = net.IP4_Loopback if app.osc.access == .This_PC else net.IP4_Any
	socket, err := net.make_unbound_udp_socket(.IP4)
	if err == nil {
		control.socket = socket
		FD_READ :: 1
		if net.bind(socket, {address, int(app.osc.port)}) == nil && WSAAsyncSelect(win.SOCKET(socket), win.HWND(rl.GetWindowHandle()), NETWORK_MESSAGE, FD_READ) == 0 { return }
		net.close(socket)
		control.socket = 0
	}
	control.refused = true
	warn("OSC port %.0f could not be opened. Another app may use it.", app.osc.port)
}

@(private="file")
osc_close :: proc() {
	if control.socket != 0 { net.close(control.socket) }
	control.socket, control.listening, control.refused = 0, {}, false
}

@(private="file")
osc_receive :: proc() -> (acted: bool) {
	if control.socket == 0 { return }
	PACKETS :: 64 // per frame; the rest waits
	for _ in 0 ..< PACKETS {
		packet: [1536]byte
		size, _, err := net.recv_udp(control.socket, packet[:])
		if err == .Would_Block { return }
		if err != nil { continue }
		messages: [32]remote.Osc_Message
		for m in messages[:remote.osc_parse(packet[:size], messages[:])] { acted |= osc_act(m) }
	}
	return
}

// "/eq/" and the name of an action, such as /eq/mute or /eq/output_a.
@(private="file")
osc_act :: proc(m: remote.Osc_Message) -> bool {
	PREFIX :: "/eq/"
	if !strings.has_prefix(m.address, PREFIX) { return false }
	action := action_named(m.address[len(PREFIX):]) or_return
	switch {
	case action == .Volume:
		if !m.has_value { return false }
		app.volume_db = clamp(m.value, -80, 0)
	case !m.has_value: perform(action)
	case:              perform(action, m.value > 0.5)
	}
	return true
}

action_named :: proc(name: string) -> (action: Action, ok: bool) {
	for a in Action { if strings.equal_fold(name, fmt.tprint(a)) { return a, true } }
	return
}

// ---- Dialog ----

// Esc while waiting for a control ends only that.
midi_learn_cancel :: proc() -> (was: bool) {
	was = control.learning
	control.learning = false
	return
}

@(private="file")
midi_label :: proc(c: remote.Midi_Control) -> string {
	return fmt.tprintf("%s %d · ch %d", "Note" if c.kind == .Note else "CC", c.number, c.channel + 1)
}

draw_midi_field :: proc(r: rl.Rectangle, action: Action) {
	id := Id{"midi", int(action)}
	learning := control.learning && control.target == action
	set := app.midi[action].kind != .None
	hot := hovered(r) || ui.active == id
	sunken(r, 7, warmth(id, hot))
	label := "Move it…" if learning else (midi_label(app.midi[action]) if set else "Not set")
	text_fitted(inset(r, 6, 0), label, theme.accent if learning else (theme.text if set else theme.muted), .Body, .Center)
	if learning { outline(r, theme.accent, 7) }
	if hovered(r) {
		switch {
		case learning && control.busy != "":     tooltip(fmt.tprintf("%s is used by another app", control.busy))
		case learning && len(control.inputs) == 0: tooltip("No MIDI controller is connected. Esc cancels")
		case action == .Volume: tooltip("Click, then turn a knob or fader. It takes over once it reaches the present volume. Right-click removes it")
		case:                   tooltip("Click, then press a button or key on the controller. Right-click removes it")
		}
		if rl.IsMouseButtonPressed(.RIGHT) { app.midi[action] = {}; control.learning = false }
	}
	if clicked(id, r) {
		hot_key_cancel()
		control.learning, control.target, control.next_check = true, action, 0
	}
}

draw_osc_row :: proc(r: rl.Rectangle) {
	explain({r.x, r.y, 50, r.height}, "Open Sound Control, for apps such as TouchOSC. Send /eq/volume with a level in dB, /eq/mute, /eq/output_a and so on")
	text({r.x, r.y, 50, r.height}, "OSC")
	area := rl.Rectangle{r.x + 58, r.y + 4, 250, r.height - 8}
	explain(area, "Network lets every device on your network control EQ, without a password")
	access := int(app.osc.access)
	if segmented({"osc", 0}, area, &access, {"Off", "This PC", "Network"}, theme.warn if app.osc.access == .Network else theme.accent) { app.osc.access = Osc_Access(access) }
	text({r.x + 330, r.y, 50, r.height}, "Port", theme.muted)
	number_field({"osc-port", 0}, {r.x + 372, r.y + 4, 80, r.height - 8}, &app.osc.port, 1024, 65535, .Count, enabled = app.osc.access != .Off)
	if control.refused { text({r.x + 468, r.y, 300, r.height}, "This port is used by another app", theme.warn, .Small) }
	app.osc.port = f64(int(app.osc.port))
}
