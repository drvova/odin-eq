package main

import "core:fmt"
import "audio"

// Three outputs to switch between. Each remembers its device and everything that is set up
// for it by ear, so that headphones and speakers do not share one EQ or volume.

OUTPUTS :: 3
OUTPUT_NAMES := [OUTPUTS]string{"A", "B", "C"}

// What one output remembers. While it is in use, `App` holds the present state and this is out of date.
Remembered :: struct {
	used:         bool,
	output:       string, // owned
	config:       audio.Output_Config,
	volume_db:    f64,
	monitor:      audio.Monitor, // see keep_shared
	impulse_path: string, // owned
	history:      [dynamic]Edit, // its own, or undo could bring in the EQ of another output
	cursor:       int, // of the present EQ, filter and preset
}

// The present state of an output, whether it is in use or not. Strings stay with their owner.
output_state :: proc(index: int) -> (state: Remembered, edit: Edit) {
	if index == app.slot {
		return {true, app.output, app.output_config, app.volume_db, app.monitor, app.impulse_path, app.history, app.cursor}, {app.eq, app.filter, app.preset}
	}
	state = app.slots[index]
	if state.used { edit = state.history[state.cursor] }
	return
}

// Puts the present state aside under `app.slot`. The history moves along with it.
remember_output :: proc() {
	slot := &app.slots[app.slot]
	set_string(&slot.output, app.output)
	set_string(&slot.impulse_path, app.impulse_path)
	slot.used, slot.config, slot.volume_db, slot.monitor = true, app.output_config, app.volume_db, app.monitor
	slot.history, slot.cursor = app.history, app.cursor
	app.history, app.cursor = {}, 0
}

switch_output :: proc(index: int) {
	if index == app.slot { return }
	commit_history(now = true)
	app.settle_until = 0
	from := app.slot
	remember_output()
	app.slot = index
	if !app.slots[index].used {
		append(&app.history, Edit{app.eq, app.filter, app.preset})
		note("Output %s starts as a copy of %s. Now choose its device, volume and EQ.", OUTPUT_NAMES[index], OUTPUT_NAMES[from])
		return
	}
	next, edit := app.slots[index], app.slots[index].history[app.slots[index].cursor]
	// Stopped before anything changes, so that no device plays at the volume of another.
	restart := audio_wanted() && (next.output != app.output || next.config != app.output_config || edit.filter != app.filter)
	if restart { stop_audio() }
	set_string(&app.output, next.output)
	app.output_config, app.volume_db = next.config, next.volume_db
	app.monitor = keep_shared(next.monitor)
	app.eq, app.preset = edit.eq, edit.preset
	if edit.filter != app.filter { select_filter(edit.filter) }
	set_string(&app.impulse_path, next.impulse_path)
	app.history, app.cursor = next.history, next.cursor
	select_band(-1)
	query_capabilities()
	note("Output %s: %s", OUTPUT_NAMES[index], app.output if app.output != "" else "no device chosen")
	if missing_device() == "" { check_upsampling() } // the capture may have changed since
	if restart { start_audio() }
}

// Every output with its device, for lists.
output_labels :: proc() -> []string {
	labels := make([]string, OUTPUTS, context.temp_allocator)
	for name, i in OUTPUT_NAMES {
		state, _ := output_state(i)
		device := state.output if state.output != "" else "no device chosen"
		labels[i] = fmt.tprintf("%s: %s", name, device if state.used else "not set up yet")
	}
	return labels
}

// Plays to this device: with the output that was set up for it if there is one, else with the present one.
play_to :: proc(device: string) {
	if device == app.output { return }
	for i in 0 ..< OUTPUTS {
		if state, _ := output_state(i); i != app.slot && state.used && state.output == device { switch_output(i); return }
	}
	choose_device(&app.output, device)
}

// Balance, delay, crossfeed and polarity belong to an output. The rest is about how the user listens
// now: switching must not end a mute.
@(private="file")
keep_shared :: proc(monitor: audio.Monitor) -> audio.Monitor {
	m, now := monitor, app.monitor
	m.mute, m.dim, m.dim_db, m.listen, m.headroom = now.mute, now.dim, now.dim_db, now.listen, now.headroom
	m.night, m.night_lufs = now.night, now.night_lufs
	return m
}
