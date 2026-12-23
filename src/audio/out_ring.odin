package audio

import "core:sync"

import "../dsp"

@(private) OUT_FRAMES :: 1 << 18 // power of two; 0.34 s at 768 kHz

// Carries finished audio from the render thread to the device thread, so a long
// transform can never delay the device. One writer, one reader, no locks.
@(private)
Out_Ring :: struct {
	frames:    [OUT_FRAMES]dsp.Frame,
	write_pos: u64, // atomic
	read_pos:  u64, // atomic
	depth:     int, // fill level the writer maintains
	space:     sync.Sema, // posted after every read
	primed:    bool, // reader only
	dropouts:  u64, // atomic
}

@(private)
out_ring_init :: proc(r: ^Out_Ring, depth: int) {
	r^ = {} // cleared in place; a literal with fields would pass 4 MB through the stack
	r.depth = min(depth, OUT_FRAMES / 2)
}

@(private)
out_ring_wants :: proc(r: ^Out_Ring) -> bool {
	return int(r.write_pos - sync.atomic_load_explicit(&r.read_pos, .Acquire)) < r.depth
}

@(private)
out_ring_write :: proc(r: ^Out_Ring, block: []dsp.Frame) {
	for frame, i in block { r.frames[(r.write_pos + u64(i)) % OUT_FRAMES] = frame }
	sync.atomic_store_explicit(&r.write_pos, r.write_pos + u64(len(block)), .Release)
}

@(private)
out_ring_read :: proc(r: ^Out_Ring, block: []dsp.Frame) {
	available := int(sync.atomic_load_explicit(&r.write_pos, .Acquire) - r.read_pos)
	if available >= r.depth { r.primed = true }
	count := min(available, len(block)) if r.primed else 0
	for &frame, i in block[:count] { frame = r.frames[(r.read_pos + u64(i)) % OUT_FRAMES] }
	for &frame in block[count:] { frame = 0 }
	if r.primed && count < len(block) { sync.atomic_add(&r.dropouts, 1) }
	sync.atomic_store_explicit(&r.read_pos, r.read_pos + u64(count), .Release)
	sync.sema_post(&r.space)
}
