package remote

import "core:math/rand"
import "core:testing"

@(test)
midi_controls_are_told_apart :: proc(t: ^testing.T) {
	control, value, ok := midi_decode(0x64_07_B2) // controller 7 on channel 3
	testing.expect(t, ok && control == {.Controller, 2, 7} && value == 100)
	control, value, ok = midi_decode(0x00_3C_90) // note on without velocity means off
	testing.expect(t, ok && control == {.Note, 0, 60} && value == 0)
	for other in ([]u32{0xF8, 0xFE, 0x40_00_E0, 0x05_C0}) {
		_, _, ok = midi_decode(other)
		testing.expectf(t, !ok, "%x", other)
	}
}

@(test)
buttons_act_once_per_press :: proc(t: ^testing.T) {
	testing.expect(t, midi_pressed(.Controller, 0, 127) && !midi_pressed(.Controller, 127, 0) && !midi_pressed(.Controller, 127, 127))
	testing.expect(t, midi_pressed(.Note, 0, 5) && !midi_pressed(.Controller, 0, 5))
}

@(test)
knob_never_makes_the_volume_jump :: proc(t: ^testing.T) {
	p: Pickup
	volume := -30.0 // the middle, 63.5
	moved: bool
	volume, moved = pickup_move(&p, 127, volume)
	testing.expect(t, !moved && volume == -30)
	volume, moved = pickup_move(&p, 90, volume)
	testing.expect(t, !moved && volume == -30)
	volume, moved = pickup_move(&p, 62, volume) // past it
	testing.expect(t, moved && abs(volume + 30) < 1)
	volume, moved = pickup_move(&p, 80, volume)
	testing.expect(t, moved && volume == knob_volume(80))
	volume = -50 // changed in the window
	volume, moved = pickup_move(&p, 81, volume)
	testing.expect(t, !moved && volume == -50)
	testing.expect(t, knob_volume(127) == 0 && knob_volume(0) == -80)
}

@(test)
osc_values_are_read :: proc(t: ^testing.T) {
	m: [4]Osc_Message
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/volume\x00\x00,f\x00\x00\xC1\x40\x00\x00"), m[:]), 1)
	testing.expect(t, m[0] == {"/eq/volume", -12, true})
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/mute\x00\x00\x00\x00,\x00\x00\x00"), m[:]), 1)
	testing.expect(t, m[0] == {"/eq/mute", 0, false})
	bundle := "#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x10/eq/dim\x00,i\x00\x00\x00\x00\x00\x01\x00\x00\x00\x0C/eq/a\x00\x00\x00,T\x00\x00"
	testing.expect_value(t, osc_parse(transmute([]byte)bundle, m[:]), 2)
	testing.expect(t, m[0] == {"/eq/dim", 1, true} && m[1] == {"/eq/a", 1, true})
	// Not a number must not reach the volume.
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/volume\x00\x00,f\x00\x00\x7F\xC0\x00\x00"), m[:]), 1)
	testing.expect(t, !m[0].has_value)
}

// Out of bounds access would stop the test.
@(test)
osc_survives_broken_packets :: proc(t: ^testing.T) {
	m: [8]Osc_Message
	whole := "#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x10/eq/dim\x00,i\x00\x00\x00\x00\x00\x01\x00\x00\x00\x14#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00"
	packet := make([]byte, len(whole)); defer delete(packet)
	for _ in 0 ..< 200_000 {
		copy(packet, whole)
		for _ in 0 ..< rand.int_max(4) { packet[rand.int_max(len(packet))] = byte(rand.int_max(256)) }
		count := osc_parse(packet[:rand.int_max(len(packet) + 1)], m[:])
		testing.expect(t, count <= len(m))
	}
}
