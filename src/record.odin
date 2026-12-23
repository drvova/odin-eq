package main

import "core:fmt"
import "core:path/filepath"
import win "core:sys/windows"

import "audio"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention="system", private="file")
foreign kernel32 {
	GetLocalTime :: proc(now: ^win.SYSTEMTIME) ---
}

// Recording what plays, see audio/recorder.odin.

@(private="file") recorded: string // owned; the file in progress, or the last one

toggle_recording :: proc() {
	if audio.recording(app.engine) { finish_recording(); return }
	if !app.engine.running { note("Recording needs music. Start EQ first."); return }
	now: win.SYSTEMTIME
	GetLocalTime(&now)
	name := fmt.tprintf("EQ %d-%02d-%02d %02d.%02d", now.year, now.month, now.day, now.hour, now.minute)
	path := file_dialog(true, "Record to", "WAV file\x00*.wav\x00", "wav", name = name)
	if path == "" || !app.engine.running { return }
	if !audio.recording_start(app.engine, path) { warn("%s could not be created.", filepath.base(path)); return }
	set_string(&recorded, path)
}

// Also before the program ends, so that the file is complete.
finish_recording :: proc() {
	if !audio.recording(app.engine) { return }
	rate_changed := audio.recording_ended(app.engine)
	error, seconds, lost := audio.recording_stop(app.engine)
	name, length := filepath.base(recorded), format_length(seconds)
	switch {
	case error == .Write: warn("%s could not be written further. It holds %s.", name, length)
	case error == .Full:  warn("%s reached 4 GB, the most a WAV file can hold, after %s.", name, length)
	case rate_changed:    warn("%s ends after %s, because the sample rate changed.", name, length)
	case lost > 0:        warn("%s misses %.1f s, because the disk was too slow.", name, lost)
	case:                 note("Saved %s, %s.", name, length)
	}
}

record_update :: proc() { if audio.recording_ended(app.engine) { finish_recording() } }

format_length :: proc(seconds: f64) -> string {
	s := int(seconds)
	return fmt.tprintf("%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) if s >= 3600 else fmt.tprintf("%d:%02d", s / 60, s % 60)
}
