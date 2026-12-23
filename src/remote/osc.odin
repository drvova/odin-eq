package remote

import "core:math"

// Open Sound Control 1.0, as far as a remote control needs it: the address and the first
// argument. Packets come from the network, so nothing in them is trusted.

Osc_Message :: struct {
	address:   string, // part of the packet
	value:     f64,
	has_value: bool,
}

// Fills `messages` from a packet, which holds one message or a bundle of them. A broken
// part ends the reading; what came before it counts.
osc_parse :: proc(packet: []byte, messages: []Osc_Message) -> (count: int) {
	read_element(packet, messages, &count, 0)
	return
}

@(private="file")
read_element :: proc(data: []byte, messages: []Osc_Message, count: ^int, depth: int) -> bool {
	DEPTH :: 4 // of bundles in bundles
	if count^ == len(messages) || depth > DEPTH { return false }
	address, rest := read_string(data) or_return
	if address != "#bundle" {
		if len(address) < 2 || address[0] != '/' { return false }
		message := Osc_Message{address = address}
		message.value, message.has_value = read_argument(rest)
		messages[count^] = message
		count^ += 1
		return true
	}
	TIME :: 8 // when to act; always at once here
	if len(rest) < TIME { return false }
	rest = rest[TIME:]
	for len(rest) >= 4 {
		size := int(read_u32(rest))
		rest = rest[4:]
		if size > len(rest) || size == 0 { return false }
		read_element(rest[:size], messages, count, depth + 1) or_return
		rest = rest[size:]
	}
	return true
}

// Strings end with a zero and are filled up to a multiple of four bytes.
@(private="file")
read_string :: proc(data: []byte) -> (s: string, rest: []byte, ok: bool) {
	for b, i in data {
		if b != 0 { continue }
		end := (i + 4) &~ 3
		if end > len(data) { return }
		return string(data[:i]), data[end:], true
	}
	return
}

@(private="file")
read_argument :: proc(data: []byte) -> (value: f64, ok: bool) {
	types, rest := read_string(data) or_return
	if len(types) < 2 || types[0] != ',' { return }
	switch types[1] {
	case 'T': return 1, true
	case 'F': return 0, true
	case 'i': if len(rest) >= 4 { return f64(i32(read_u32(rest))), true }
	case 'f': if len(rest) >= 4 { value = f64(transmute(f32)read_u32(rest)) } else { return }
	case 'd': if len(rest) >= 8 { value = transmute(f64)(u64(read_u32(rest)) << 32 | u64(read_u32(rest[4:]))) } else { return }
	}
	if types[1] != 'f' && types[1] != 'd' { return 0, false }
	if math.is_nan(value) || math.is_inf(value) { return 0, false }
	return value, true
}

@(private="file")
read_u32 :: proc(b: []byte) -> u32 { return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3]) }
