package audio

import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

import "../dsp"

// Writes the music after EQ and before the volume to a WAV file. The render thread only copies
// it into a ring; another thread writes, so that a slow disk never interrupts the sound.

@(private="file") RING_FRAMES :: 1 << 17 // 2.7 s at 48 kHz
@(private="file") POLL :: 50 * time.Millisecond
@(private="file") HEADER_EVERY :: 100 // polls; what is on disk stays playable if the PC loses power
@(private="file") MAX_FRAMES :: (1 << 32 - 1 - dsp.WAV_HEADER) / size_of(Sample_Pair) // a WAV file ends at 4 GB

Recording_Error :: enum u32 { None, Write, Full }

@(private)
Recorder :: struct {
	ring:    [RING_FRAMES]Sample_Pair,
	written: u64, // atomic; frames ever put into the ring
	read:    u64, // atomic
	on:      bool, // atomic
	lost:    u64, // atomic; frames the disk was too slow for
	rate:    f64,

	file:    ^os.File,
	writer:  ^thread.Thread,
	stop:    bool, // atomic
	error:   Recording_Error, // atomic
	saved:   u64, // atomic; frames in the file
}

// UI thread only, like the rest that is not private.
recording_start :: proc(e: ^Engine, path: string) -> (ok: bool) {
	r := &e.recorder
	assert(r.writer == nil && e.running)
	file, error := os.create(path)
	if error != nil { return false }
	r.file, r.rate = file, e.source_rate
	r.stop, r.error, r.saved, r.lost = false, .None, 0, 0
	r.read = sync.atomic_load(&r.written) // the counts go on, as a last block may still arrive after a stop
	if !write_header(r) { os.close(file); return false }
	r.writer = thread.create_and_start_with_data(r, writer_thread)
	if r.writer == nil { os.close(file); return false }
	sync.atomic_store(&r.on, true)
	return true
}

// Finishes the file. `lost` is in seconds.
recording_stop :: proc(e: ^Engine) -> (error: Recording_Error, seconds, lost: f64) {
	r := &e.recorder
	if r.writer == nil { return }
	sync.atomic_store(&r.on, false)
	sync.atomic_store(&r.stop, true)
	thread.destroy(r.writer) // joins
	r.writer = nil
	return r.error, f64(r.saved) / r.rate, f64(r.lost) / r.rate
}

recording :: proc(e: ^Engine) -> bool { return e.recorder.writer != nil }

recording_seconds :: proc(e: ^Engine) -> f64 { return f64(sync.atomic_load(&e.recorder.saved)) / e.recorder.rate }

// Whether the file cannot go on: the disk refused, the file is full, or the music changed its sample rate.
recording_ended :: proc(e: ^Engine) -> bool {
	r := &e.recorder
	return r.writer != nil && (sync.atomic_load(&r.error) != .None || (e.running && e.source_rate != r.rate))
}

// Render thread.
@(private)
recorder_push :: proc(r: ^Recorder, rate: f64, music: []dsp.Frame) {
	if !sync.atomic_load(&r.on) || r.rate != rate { return }
	if r.written + u64(len(music)) - sync.atomic_load(&r.read) > RING_FRAMES {
		sync.atomic_add(&r.lost, u64(len(music)))
		return
	}
	for frame, i in music { r.ring[(r.written + u64(i)) % RING_FRAMES] = {f32(frame[0]), f32(frame[1])} }
	sync.atomic_store(&r.written, r.written + u64(len(music)))
}

@(private="file")
writer_thread :: proc(data: rawptr) {
	r := (^Recorder)(data)
	for polls := 1; ; polls += 1 {
		stopping := sync.atomic_load(&r.stop) // before the last look at the ring
		if r.error == .None {
			if error := write_new(r); error != .None { sync.atomic_store(&r.error, error) }
			if (stopping || polls % HEADER_EVERY == 0) && !write_header(r) { sync.atomic_store(&r.error, .Write) }
		}
		if stopping { break }
		time.sleep(POLL)
	}
	if os.close(r.file) != nil && r.error == .None { r.error = .Write }
}

@(private="file")
write_new :: proc(r: ^Recorder) -> Recording_Error {
	for read := r.read; read < sync.atomic_load(&r.written); {
		start := int(read % RING_FRAMES)
		count := min(int(sync.atomic_load(&r.written) - read), RING_FRAMES - start)
		if r.saved + u64(count) > MAX_FRAMES { return .Full }
		bytes := ([^]byte)(&r.ring[start])[:count * size_of(Sample_Pair)]
		if n, error := os.write_at(r.file, bytes, dsp.WAV_HEADER + i64(r.saved) * size_of(Sample_Pair)); error != nil || n != len(bytes) { return .Write }
		read += u64(count)
		sync.atomic_store(&r.saved, r.saved + u64(count))
		sync.atomic_store(&r.read, read)
	}
	return .None
}

@(private="file")
write_header :: proc(r: ^Recorder) -> bool {
	header := dsp.wav_header(int(r.rate), int(r.saved))
	n, error := os.write_at(r.file, header[:], 0)
	return error == nil && n == len(header)
}
