// Understands what MIDI controllers and OSC apps send. No devices, sockets or UI code.
package remote

import "core:math"

Midi_Kind :: enum { None, Note, Controller }

// One knob, fader or button.
Midi_Control :: struct {
	kind:    Midi_Kind,
	channel: int, // 0 to 15
	number:  int, // 0 to 127
}

// Takes a short message as Windows packs it, status first. `value` is 0 to 127, and 0 for a
// released key. Clocks and everything else that is no control are not `ok`.
midi_decode :: proc(packed: u32) -> (control: Midi_Control, value: int, ok: bool) {
	status, first, second := packed & 0xFF, int(packed >> 8 & 0xFF), int(packed >> 16 & 0xFF)
	if first > 127 || second > 127 { return }
	control = {channel = int(status & 0x0F), number = first}
	switch status & 0xF0 {
	case 0x80: control.kind = .Note
	case 0x90: control.kind, value = .Note, second
	case 0xB0: control.kind, value = .Controller, second
	case:      return {}, 0, false
	}
	return control, value, true
}

// Whether a control that moved from `before` to `now` was pressed. Buttons that send
// controllers use 0 and 127; a key counts however softly it is played.
midi_pressed :: proc(kind: Midi_Kind, before, now: int) -> bool {
	threshold := 1 if kind == .Note else 64
	return before < threshold && now >= threshold
}

// A knob for the volume. It takes over only once it reaches the present volume, because it
// does not know when that was changed elsewhere, and a jump could be dangerously loud.
Pickup :: struct {
	known, active: bool,
	last:          int,
	volume_db:     f64, // as this knob set it
}

@(private="file") RANGE_DB  :: 60.0 // like the fader in the window
@(private="file") SILENT_DB :: -80.0

@(private)
knob_volume :: proc(value: int) -> f64 { return SILENT_DB if value <= 0 else -RANGE_DB * (1 - f64(value) / 127) }

pickup_move :: proc(p: ^Pickup, value: int, volume_db: f64) -> (new_db: f64, moved: bool) {
	NEAR :: 3 // steps
	if p.active && abs(volume_db - p.volume_db) > 0.01 { p.active = false }
	if !p.active {
		at := clamp((volume_db / RANGE_DB + 1) * 127, 0, 127)
		crossed := p.known && f64(min(p.last, value)) <= at && at <= f64(max(p.last, value))
		p.active = crossed || math.abs(f64(value) - at) <= NEAR
	}
	p.known, p.last = true, value
	if !p.active { return volume_db, false }
	p.volume_db = knob_volume(value)
	return p.volume_db, true
}
