package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"
import "dsp"
import "remote"

Dialog :: enum { None, Auto_EQ, Crossfeed, Engine, Settings, Stereo_Import, Setup, Shortcuts, Replace_WAV, Mixer, Hot_Keys, Phone, Plugins, App_Presets, Blind, Headphones, Balance, About, Restore, Delete_Preset }

// A convolution filter, loaded from a file or made by Auto-EQ.
Filter :: struct {
	impulse: dsp.Impulse,
	path:    string, // owned; "" when made by Auto-EQ
	precise: bool, // made by Auto-EQ
}

// One undo step.
Edit :: struct {
	eq:     dsp.State,
	filter: int, // as app.filter
	preset: int, // as app.preset
}

Preset :: struct {
	name:  string, // owned
	path:  string, // owned; where Save writes, "" when it has to ask
	saved: dsp.State, // as in the file
}

// Another headphone shown on the graph for comparison.
Overlay :: struct { path: string, curve: dsp.Curve } // both owned
MAX_OVERLAYS :: 6

// What the graph can hide. Hiding changes neither the sound nor what Auto-EQ works with.
Curve_Kind :: enum { Measurement, Original, Bounds, Target, Compared, Other_Channel }

Comparison :: struct {
	enabled:     bool, // show the Compare row
	reference:   dsp.State,
	reference_name: string, // owned; "" when the reference is no EQ
	only_change: bool, // B is what the present EQ adds and takes away, instead of `reference`
	program:     dsp.Program,
	preamp_db:   f64,
	listen_b:    bool, // play the reference instead of the current
	match:       bool, // level-match compared curves
	offset:      f64,  // dB applied to the reference while matching
	delta:       f64,  // how much louder the current EQ makes music than the reference, dB, before preamps
}

App :: struct {
	engine:          ^audio.Engine,
	source, output:  string, // device names, owned
	source_caps:     audio.Capabilities,
	source_volume:   f32, // 0 to 1; see audio.device_volume
	output_caps:     audio.Capabilities,
	output_config:   audio.Output_Config,
	slot:            int, // of the output in use, see outputs.odin
	slots:           [OUTPUTS]Remembered,
	refresh_devices: bool,
	block:           Input_Block,

	eq:              dsp.State,
	selected:        int, // band index or -1
	pointed:         int, // the band under the pointer in the last frame, on the graph or in the list, or -1
	pointed_now:     int, // the same for this frame, so far
	multi:           [dsp.MAX_BANDS]bool, // additional selection for group edits
	channel:         dsp.Channel, // editor channel (Both / Left / Right / Mid / Side)
	bypass:          bool,
	inspect:         bool, // audition only the selected band's area
	volume_db:       f64,
	volume_keys:     [3]f64, // levels that a key brings back
	monitor:         audio.Monitor,
	hot_keys:        [Action]Hot_Key,
	midi:            [Action]remote.Midi_Control,
	osc:             Osc_Config,
	phone:           Phone,
	inserts:         [dynamic]Insert, // see plugins.odin
	app_presets:     [dynamic]App_Preset, // see follow.odin
	mixer:           audio.Mixer, // filled only while its dialog shows
	mixer_scroll:    f32,
	flyout_wants:    Flyout_Wish, // carried out once drawing is over
	close_quits:     bool, // else closing the window leaves EQ in the background
	background_told: bool, // that it does so
	follow_devices:  bool, // switch between the outputs as their devices come and go
	restart:         bool, // start EQ again once it has ended
	update_by_hand:  bool, // else new versions install by themselves; see updates.odin
	compare:         Comparison,
	tone:            audio.Tone,
	tone_open:       bool,
	meters_open:     bool, // takes the place of the tone panel
	dialog:          Dialog,
	light:           bool,
	list_hidden:     bool,
	locked:          bool, // the graph and the list cannot change bands
	spectrum:        bool,
	route:           bool, // set the Windows output while running; see routing.odin
	route_back:      string, // owned; the Windows output to return to, "" when unchanged
	route_to:        string, // owned; the Windows output EQ set last
	preset_dir:      string, // owned; "" for the default folder
	library:         [dynamic]string, // owned names of the presets in that folder
	presets:         [dynamic]Preset, // kept until exit, because undo can return to any of them; the first means none
	preset:          int, // index of the one in use
	list_selected:   int, // the selected band the list last scrolled to
	marks:           [2]f64, // tone frequencies marking a peak or dip; 0 when unset
	filters:         [dynamic]Filter, // kept until exit, because undo can return to any of them
	filter:          int, // in use: 1 for filters[0] and so on, 0 for none
	impulse:         dsp.Impulse, // the filter in use; owned by `filters`
	impulse_path:    string, // owned
	precise:         bool, // `impulse` was made by Auto-EQ, not loaded from a file
	measurement:     dsp.Curve, // left channel only while `right` is set
	right:           dsp.Curve, // nil unless the channels were measured separately
	overlays:        [dynamic]Overlay,
	hidden:          bit_set[Curve_Kind; u32],
	wav_base:        string, // owned; the name the replace dialog asks about, see precise_names
	import_paths:    [2]string, // owned; files chosen in the left/right import dialog
	setup:           [2]string, // owned; input and output chosen in the setup dialog
	target:          dsp.Curve,
	bounds:          [2]dsp.Curve, // lower and upper edge of a preferred range, or nil
	bounds_offset:   f64, // dB, as shown
	// Files the curves came from, owned; "" without one. After a failed restore a path can
	// remain without its curve, so that the file is tried again on the next launch.
	measurement_path, right_path, target_path, bounds_path: string,
	fit_limit:       f64,
	fit_bands:       f64,
	fit_replace:     bool, // dialog choice: true clears before fitting
	fit_precise:     bool, // dialog choice: a convolution filter instead of bands
	export_without_headroom: bool, // leave the automatic preamp out of saved presets

	// Derived from `eq` whenever it changes.
	program:         dsp.Program,
	preamp_db:       f64,
	compiled:        Compile_Key,

	// history[cursor] is the last committed state.
	history:         [dynamic]Edit,
	cursor:          int,
	settle_until:    f64, // see settle

	graph:           Graph,
	list_scroll:     f32,
	meter_in:        f32,
	meter_out:       f32,
	peak_in, peak_out: Peak_Hold,
	clip_until:      f64,
	message:         string, // owned; "" shows the engine status
	message_until:   f64,
	message_is_warning: bool,
}

// Everything the audio thread's settings depend on.
Compile_Key :: struct {
	eq:       dsp.State,
	rate:     f64,
	bypass:   bool,
	tone:     audio.Tone,
	volume:   f64,
	monitor:  audio.Monitor,
	listen_b: bool,
	match:    bool,
	offset:   f64,
	// Bumped when audio starts or the impulse changes, which the fields above miss.
	revision: int,
}

DIM_DB :: -20 // until the user sets another level
NIGHT_LUFS :: -30 // the same

app: App
revision: int

main :: proc() {
	removing := slice.contains(os.args, UNINSTALL_FLAG)
	minimized := slice.contains(os.args, MINIMIZED_FLAG)
	if INSTALLER || removing { wizard_run(removing, slice.contains(os.args, UPDATE_FLAG) && !removing, minimized); return }
	run_app(minimized)
	if app.restart { start_again() }
}

run_app :: proc(minimized: bool) {
	if slice.contains(os.args, RESTART_FLAG) { wait_for_restart() }
	if show_running_instance() { return }
	if updates_install_waiting(minimized) { return }
	rl.SetTraceLogLevel(.WARNING)
	enable_dpi_awareness()
	flags := rl.ConfigFlags{.WINDOW_RESIZABLE, .WINDOW_HIGHDPI, .MSAA_4X_HINT, .VSYNC_HINT}
	if minimized { flags += {.WINDOW_HIDDEN} } // until it is minimized below, so that it does not flash up
	rl.SetConfigFlags(flags)
	rl.InitWindow(1400, 860, WINDOW_TITLE)
	defer rl.CloseWindow()
	window_init_frame()
	rl.SetExitKey(.KEY_NULL)

	app.selected = -1
	app.pointed, app.pointed_now = -1, -1
	app.graph.range_db = 20
	app.graph.all_curves = true
	app.fit_limit, app.fit_bands = 6, 8
	app.monitor.cutoff_hz, app.monitor.feed_db, app.monitor.dim_db = 650, -9.5, DIM_DB
	app.monitor.night_lufs = NIGHT_LUFS
	app.volume_keys = {-18, -12, -6}
	app.osc.port = OSC_PORT
	app.compare.reference.auto_preamp = true
	app.tone = {freq = 1000, level_db = -30}
	app.output_config.factor = 1
	append(&app.presets, Preset{})
	// Before miniaudio, which would otherwise choose the mode in which file dialogs hang.
	if win.CoInitializeEx(nil, .APARTMENTTHREADED) < 0 { warn("File dialogs may not open.") }
	app.engine = new(audio.Engine)
	if error := audio.engine_init(app.engine); error != "" { warn("%s", error) }
	defer audio.engine_destroy(app.engine)
	defer plugins_destroy()

	restore_problem := restore_staged()
	resume, last_version, first_start := session_load()
	if restore_problem != "" { warn("%s", restore_problem) }
	defer delete(last_version)
	set_theme(app.light)
	query_capabilities()
	append(&app.history, Edit{app.eq, app.filter, app.preset})
	compile()
	route_init()
	if resume { start_audio() } else { route_restore() }
	library_refresh()
	if app.source == "" && app.output == "" { open_setup() }
	defer session_save()
	defer follow_end() // first, so that the EQ from before is what gets saved
	defer route_restore()
	tray_init()
	defer tray_destroy()
	hot_keys_init()
	defer hot_keys_destroy()
	remote_init()
	defer remote_destroy()
	defer phone_close()
	defer finish_recording()
	if minimized {
		if app.close_quits { win.ShowWindow(win.HWND(rl.GetWindowHandle()), win.SW_SHOWMINNOACTIVE) } else { window_hide() }
	}
	updates_init(last_version, first_start)

	was_focused := true
	frame_rate: i32
	for !rl.WindowShouldClose() {
		plugins_update()
		if tray_update() { break }
		hot_keys_update()
		remote_update()
		phone_update()
		follow_update()
		sleep_update()
		record_update()
		follow_devices_update()
		headphones_update()
		updates_update()
		focused := rl.IsWindowFocused()
		// Half the rate is plenty for the meters while the user works elsewhere.
		rate: i32 = 60 if focused || rl.IsCursorOnScreen() else 30
		if rate != frame_rate {
			frame_rate = rate
			rl.SetTargetFPS(rate)
		}
		if app.refresh_devices || (focused && !was_focused) {
			// The Windows default output may have changed while the user was away.
			refresh_devices()
			app.refresh_devices = false
		}
		was_focused = focused

		if app.engine.running && !audio.engine_healthy(app.engine) {
			// Usually a device moved to another sample rate: follow it. An unplugged one
			// can still be listed for a moment, so a failure is not final yet.
			RECOVERY_SECONDS :: 10
			stop_audio()
			refresh_devices()
			app.block.recover_until = rl.GetTime() + RECOVERY_SECONDS
			start_audio()
		}
		block_update()
		listening_test_update()
		flyout_update()
		if app.message != "" && rl.GetTime() > app.message_until { set_string(&app.message, "") }

		if app.dialog == .None { handle_dropped_files() }
		shortcuts()
		update_meters()
		update_mixer()
		draw()
		compile()
		commit_history()
		session_autosave()
		free_all(context.temp_allocator)
	}
}

draw :: proc() {
	TOP    :: 57
	HEADER :: 95
	SIDE   :: 331
	DOCK   :: 116
	STATUS :: 32
	rl.BeginDrawing()
	ui_begin()
	rl.ClearBackground(theme.bar)
	if flyout_shown() {
		draw_flyout(ui.width, ui.height)
		ui_end()
		rl.EndDrawing()
		return
	}
	modal := app.dialog != .None
	ui.blocked = modal
	app.pointed, app.pointed_now = app.pointed_now, -1
	w, h := ui.width, ui.height
	shown := &ui.shown
	glide(&shown.tone, app.tone_open)
	glide(&shown.meters, app.meters_open)
	glide(&shown.list, !app.list_hidden)
	main_width := w - snap(SIDE * shown.list)
	tone_height := snap(TONE_HEIGHT * shown.tone)
	meters_height := snap(METERS_HEIGHT * shown.meters)
	controls := h - DOCK - STATUS - tone_height - meters_height
	base := controls - LISTEN_HEIGHT

	display({GAP, TOP, main_width - GAP * (2 - shown.list / 2), base - TOP - GAP / 2})
	plot := rl.Rectangle{54, TOP + HEADER, main_width - 80, base - TOP - HEADER - 41}
	before := app.eq
	ui.frozen, ui.refused = app.locked, false
	graph(plot)
	if shown.list > 0 {
		ui.blocked = modal || shown.list < 1 // nothing can be hit while it moves
		band_list({main_width, TOP, SIDE, base - TOP})
		ui.blocked = modal
	}
	ui.frozen = false
	if app.locked && (app.eq != before || ui.refused) {
		app.eq = before
		if app.selected >= app.eq.count { select_band(-1) }
		note("Bands are locked. Click the lock above the list to change them.")
	}
	graph_header({0, TOP, main_width, HEADER}, plot)
	listen_row({0, base, w, LISTEN_HEIGHT})
	if tone_height > 0 {
		// It rises from behind the dock.
		ui.blocked = modal || shown.tone < 1
		if shown.tone < 1 { rl.BeginScissorMode(0, i32(controls), i32(w), i32(tone_height)) }
		tone_row({0, controls, w, TONE_HEIGHT})
		if shown.tone < 1 { rl.EndScissorMode() }
		ui.blocked = modal
	}
	if meters_height > 0 {
		y := controls + tone_height
		ui.blocked = modal || shown.meters < 1
		if shown.meters < 1 { rl.BeginScissorMode(0, i32(y), i32(w), i32(meters_height)) }
		meters_row({0, y, w, METERS_HEIGHT})
		if shown.meters < 1 { rl.EndScissorMode() }
		ui.blocked = modal
	}
	bottom_dock({0, h - DOCK - STATUS, w, DOCK})
	status_bar({0, h - STATUS, w, STATUS})
	top_bar({0, 0, w, TOP})
	ui.blocked = false
	draw_dialog(w, h)
	ui_end()
	rl.EndDrawing()
}

shortcuts :: proc() {
	if ui_typing() || ui.menu_open || hot_keys_busy() { return }
	if rl.IsKeyPressed(.ESCAPE) {
		switch {
		case flyout_shown(): flyout_close()
		case midi_learn_cancel():
		case app.dialog != .None: app.dialog = .None
		case:                     select_band(-1)
		}
		return
	}
	control := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
	if control && rl.IsKeyPressed(.Q) { window_quit(); return }
	if flyout_shown() { return }
	if app.dialog == .Mixer && rl.IsKeyPressed(.V) { app.dialog = .None; return }
	if app.dialog != .None { return }
	band_keys()
	if control {
		shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
		switch {
		case rl.IsKeyPressed(.Z): if shift { redo() } else { undo() }
		case rl.IsKeyPressed(.Y): redo()
		case rl.IsKeyPressed(.O): open_preset()
		case rl.IsKeyPressed(.S): if shift { save_preset_as() } else { save_preset() }
		case rl.IsKeyPressed(.A): select_all()
		case rl.IsKeyPressed(.C): copy_bands()
		case rl.IsKeyPressed(.V): paste_bands()
		}
		return
	}
	if rl.IsMouseButtonDown(.LEFT) { return }
	switch {
	case rl.IsKeyPressed(.DELETE): delete_selection()
	case rl.IsKeyPressed(.SPACE):  toggle_bypass()
	case rl.IsKeyPressed(.M):      app.monitor.mute = !app.monitor.mute
	case rl.IsKeyPressed(.D):      app.monitor.dim = !app.monitor.dim
	case rl.IsKeyPressed(.ONE):    app.volume_db = app.volume_keys[0]
	case rl.IsKeyPressed(.TWO):    app.volume_db = app.volume_keys[1]
	case rl.IsKeyPressed(.THREE):  app.volume_db = app.volume_keys[2]
	case rl.IsKeyPressed(.N):      toggle_night()
	case rl.IsKeyPressed(.R):      toggle_recording()
	case rl.IsKeyPressed(.B):      toggle_comparison()
	case rl.IsKeyPressed(.V):      app.dialog = .Mixer
	case rl.IsKeyPressed(.P):      open_plugins()
	case rl.IsKeyPressed(.T):      toggle_tone_panel()
	case rl.IsKeyPressed(.G):      toggle_meters()
	case rl.IsKeyPressed(.I):      app.inspect = app.selected >= 0 && !app.inspect
	case rl.IsKeyPressed(.L):      cycle_theme()
	case rl.IsKeyPressed(.F2):     switch_output(0)
	case rl.IsKeyPressed(.F3):     switch_output(1)
	case rl.IsKeyPressed(.F4):     switch_output(2)
	case rl.IsKeyPressed(.F1):     app.dialog = .Shortcuts
	}
}

// Tab walks through the bands by frequency; arrows and Page keys change the selected ones.
band_keys :: proc() {
	pressed :: proc(key: rl.KeyboardKey) -> bool { return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key) }
	if rl.IsMouseButtonDown(.LEFT) || app.eq.count == 0 { return }
	fine := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
	if pressed(.TAB) {
		select_neighbour(-1 if fine else 1)
		return
	}
	if app.selected < 0 { return }
	octaves, rise, widen: f64
	if pressed(.RIGHT)     { octaves += 1.0 / 12 }
	if pressed(.LEFT)      { octaves -= 1.0 / 12 }
	if pressed(.UP)        { rise += 0.5 }
	if pressed(.DOWN)      { rise -= 0.5 }
	if pressed(.PAGE_UP)   { widen += 1 }
	if pressed(.PAGE_DOWN) { widen -= 1 }
	if octaves == 0 && rise == 0 && widen == 0 { return }
	if app.locked { note("Bands are locked. Click the lock above the list to change them."); return }
	if fine { octaves, rise, widen = octaves / 4, rise / 5, widen / 4 }
	held := app.eq.bands[app.selected]
	move_selection(held.freq * math.pow(2, octaves), held.gain + rise)
	for &b, i in app.eq.bands[:app.eq.count] {
		if app.multi[i] { b.q = clamp(b.q * math.pow(1.1, widen), dsp.Q_MIN, dsp.Q_MAX) }
	}
	settle()
}

// Bands at the same frequency follow each other by index.
select_neighbour :: proc(step: int) {
	order := make([]int, app.eq.count, context.temp_allocator)
	for &index, i in order { index = i }
	slice.stable_sort_by(order, proc(a, b: int) -> bool { return app.eq.bands[a].freq < app.eq.bands[b].freq })
	at, found := slice.linear_search(order, app.selected)
	if !found { at = -1 if step > 0 else 0 }
	select_band(order[(at + step + len(order)) %% len(order)])
}

// ---- Editing ----

add_band :: proc(freq, gain: f64, q := 1.0, channel := dsp.Channel(999)) {
	ch := app.channel if channel == dsp.Channel(999) else channel
	index, ok := dsp.band_add(&app.eq, {type = .Peak, channel = ch, enabled = true, freq = freq, gain = gain, q = q})
	if !ok { warn("The limit of %d bands is reached.", dsp.MAX_BANDS); return }
	select_band(index)
}

remove_band :: proc(index: int) {
	for i in index ..< app.eq.count - 1 { app.multi[i] = app.multi[i + 1] }
	app.multi[app.eq.count - 1] = false
	dsp.band_remove(&app.eq, index)
	if app.selected == index { select_band(-1) } else if app.selected > index { app.selected -= 1 }
}

select_band :: proc(index: int) {
	app.selected = index
	for &b in app.multi { b = false }
	if index >= 0 { app.multi[index] = true }
}

select_all :: proc() {
	for i in 0 ..< app.eq.count { app.multi[i] = true }
	if app.eq.count > 0 && app.selected < 0 { app.selected = 0 }
}

// By frequency. Each band keeps its slot, and with it its colour and its sound.
sort_bands :: proc() {
	slice.stable_sort_by(app.eq.bands[:app.eq.count], proc(a, b: dsp.Band) -> bool { return a.freq < b.freq })
	select_band(-1)
}

delete_selection :: proc() {
	if app.locked { return }
	any_marked := false
	for i in 0 ..< app.eq.count { if app.multi[i] { any_marked = true; break } }
	if !any_marked {
		if app.selected >= 0 { remove_band(app.selected) }
		return
	}
	// Removing shifts indices; walk from the end.
	for i := app.eq.count - 1; i >= 0; i -= 1 {
		if app.multi[i] { dsp.band_remove(&app.eq, i) }
	}
	for &b in app.multi { b = false }
	select_band(-1)
}

toggle_bypass :: proc() {
	app.bypass = !app.bypass
	app.inspect = app.inspect && !app.bypass
}

toggle_night :: proc() {
	app.monitor.night = !app.monitor.night
	if app.monitor.night { note("Night mode: loud parts are turned down to %.0f LUFS.", app.monitor.night_lufs) } else { note("Night mode is off.") }
}

toggle_comparison :: proc() {
	app.compare.enabled = !app.compare.enabled
	if !app.compare.enabled { app.compare.listen_b = false }
}

set_reference :: proc(state: dsp.State, name: string) {
	app.compare.reference = state
	app.compare.only_change = false
	set_string(&app.compare.reference_name, name)
	revision += 1
}

reset_eq :: proc() {
	commit_history(now = true)
	app.eq = {auto_preamp = true}
	if app.precise { unload_impulse() }
	select_band(-1)
	app.preset = 0
}

toggle_tone_panel :: proc() {
	app.tone_open = !app.tone_open
	if app.tone_open { app.meters_open = false }
}

inspecting :: proc() -> bool { return app.inspect && app.selected >= 0 && !app.bypass }

// Records one undo step per finished gesture rather than one per frame.
// Joins a run of small changes, by the wheel or by keys, into one undo step.
settle :: proc() { app.settle_until = rl.GetTime() + 0.6 }

commit_history :: proc(now := false) {
	last := &app.history[app.cursor]
	if app.eq == last.eq { last.preset = app.preset }
	if !now && rl.GetTime() < app.settle_until { return }
	if rl.IsMouseButtonDown(.LEFT) || (app.filter == last.filter && app.eq == last.eq) { return }
	LIMIT :: 200
	resize(&app.history, app.cursor + 1)
	append(&app.history, Edit{app.eq, app.filter, app.preset})
	if len(app.history) > LIMIT { ordered_remove(&app.history, 0) }
	app.cursor = len(app.history) - 1
}

undo :: proc() { step_history(-1) }
redo :: proc() { step_history(+1) }

@(private="file")
step_history :: proc(step: int) {
	commit_history(now = true)
	next := app.cursor + step
	if next < 0 || next >= len(app.history) { return }
	app.cursor = next
	app.eq = app.history[next].eq
	if filter := app.history[next].filter; filter != app.filter { select_filter(filter) }
	select_band(-1)
	app.preset = app.history[next].preset
}

// ---- Audio ----

display_rate :: proc() -> f64 {
	return app.engine.sample_rate if app.engine.running else 48_000
}

compile :: proc() {
	monitor := app.monitor
	if inspecting() {
		band := &app.eq.bands[app.selected]
		monitor.inspect_hz, monitor.inspect_q = band.freq, band.q
	}
	tone, bypass := app.tone, app.bypass
	if app.dialog == .Balance {
		// Exactly what the new bands will change: the EQ is on, and nothing mixes the two sides.
		tone, bypass = balance_tone(), false
		monitor.listen, monitor.crossfeed, monitor.inspect_hz = .Stereo, false, 0
	}
	c := &app.compare
	// Two filtered sounds that nearly cancel can still peak where neither does, which Auto cannot foresee.
	change := c.only_change && reference_heard() && !bypass
	monitor.headroom ||= change
	volume := app.volume_db + sleep_fade_db()
	key := Compile_Key{app.eq, display_rate(), bypass, tone, volume, monitor, reference_heard(), c.enabled && c.match, c.offset, revision}
	if key == app.compiled { return }
	rebuild := key.rate != app.compiled.rate || key.revision != app.compiled.revision
	if rebuild || key.eq != app.compiled.eq {
		app.program, app.preamp_db = dsp.program_make(&app.eq, key.rate, &app.impulse)
	}
	if rebuild {
		c.program, c.preamp_db = dsp.program_make(&c.reference, key.rate, &app.impulse)
	}
	if key.match {
		c.delta = dsp.program_level_db(&app.program, key.rate) - dsp.program_level_db(&c.program, key.rate)
	}
	app.compiled = key
	if app.engine.running {
		program := &app.program
		if key.listen_b && !c.only_change { program = &c.program }
		program.only_change = change
		program.bypass = bypass
		program.gain = math.pow(10, listening_preamp() / 20)
		audio.engine_publish(app.engine, program, tone, volume, monitor)
	}
}

// The preamp of whichever side is playing, in dB. Matching brings the reference to the
// loudness of the current EQ; if it would clip there, both come down together.
listening_preamp :: proc() -> f64 {
	c := &app.compare
	if !c.enabled || c.only_change { return app.preamp_db }
	current, reference := app.preamp_db, c.preamp_db
	if c.match {
		matched := current + c.delta + c.offset
		excess := max(matched - reference, 0) // its own preamp is the most it can take
		current, reference = current - excess, matched - excess
	}
	return reference if reference_heard() else current
}

start_audio :: proc() {
	if app.source == "" || app.output == "" { open_setup(); return }
	if error := audio.engine_start(app.engine, app.source, app.output, app.output_config, &app.impulse, loaded_plugins()); error != "" {
		if block_detect() || missing_device() != "" || rl.GetTime() < app.block.recover_until {
			app.block.waiting = true
		} else {
			block_clear()
			route_restore() // nothing would play what apps send to the captured device
			warn("%s", error)
		}
		return
	}
	block_clear()
	revision += 1
	route_apply()
}

stop_audio :: proc() {
	audio.engine_stop(app.engine)
	block_clear()
}

restart_audio :: proc() {
	if audio_wanted() { stop_audio(); start_audio() }
}

choose_device :: proc(slot: ^string, name: string) {
	if slot == &app.output && name != app.output && app.output_config.exclusive { limit_volume() }
	set_string(slot, name)
	query_capabilities()
	running := audio_wanted()
	stop_audio() // so that source_rate() describes the new device
	check_upsampling()
	if running { start_audio() }
}

check_upsampling :: proc() {
	if app.output_config.factor > 1 && !factor_supported(app.output_config.factor) {
		app.output_config.factor = 1
		note("Upsampling was turned off because this device does not support the rate.")
	}
}

// Exclusive mode can bypass the Windows volume, so a level that was comfortable before,
// or on another device, could be dangerously loud now.
@(private="file")
limit_volume :: proc() {
	SAFE_VOLUME_DB :: -30
	if app.volume_db <= SAFE_VOLUME_DB { return }
	app.volume_db = SAFE_VOLUME_DB
	note("Volume set to −30 dB, because exclusive mode can ignore the Windows volume. Raise it slowly.")
}

configure_output :: proc(config: audio.Output_Config) {
	if config.exclusive && !app.output_config.exclusive { limit_volume() }
	app.output_config = config
	restart_audio()
}

impulse_changed :: proc() {
	revision += 1
	restart_audio()
}

refresh_devices :: proc() {
	if error := audio.engine_refresh_devices(app.engine); error != "" { warn("%s", error) }
	query_capabilities()
}

query_capabilities :: proc() {
	app.source_caps, app.output_caps, app.source_volume = {}, {}, 1
	if d, ok := audio.engine_find_device(app.engine, app.source); ok {
		app.source_caps = audio.capabilities_query(d)
		app.source_volume = audio.device_volume(d)
	}
	if d, ok := audio.engine_find_device(app.engine, app.output); ok { app.output_caps = audio.capabilities_query(d) }
}

// The rate being captured, or the one to expect while stopped.
source_rate :: proc() -> int {
	return int(app.engine.source_rate) if app.engine.running else app.source_caps.mix_rate
}

factor_supported :: proc(factor: int) -> bool {
	return audio.supports_exclusive(&app.output_caps, source_rate() * factor)
}

source_is_default :: proc() -> bool {
	device, ok := audio.engine_find_device(app.engine, app.source)
	return ok && device.is_default
}

// ---- Messages ----

set_string :: proc(slot: ^string, value: string) {
	if slot^ != "" { delete(slot^) }
	slot^ = "" if value == "" else strings.clone(value)
}

// "1 band", "2 bands".
counted :: proc(count: int, noun: string) -> string {
	return fmt.tprintf("%d %s%s", count, noun, "" if count == 1 else "s")
}

note :: proc(format: string, args: ..any) {
	set_string(&app.message, fmt.aprintf(format, ..args))
	app.message_is_warning = false
	app.message_until = rl.GetTime() + 4
}

warn :: proc(format: string, args: ..any) {
	set_string(&app.message, fmt.aprintf(format, ..args))
	app.message_is_warning = true
	app.message_until = rl.GetTime() + 6
}

// Colour from the band's stable slot, so dragging bands keeps each its colour.
// A band that is off is grey.
band_color :: proc(b: dsp.Band) -> rl.Color {
	return theme.bands[b.slot % len(theme.bands)] if b.enabled else theme.faint
}

// Appends every band of `other` (channel-respecting) after the current ones.
merge_state :: proc(other: ^dsp.State) {
	for b in other.bands[:other.count] { dsp.band_add(&app.eq, b) }
	if other.tilt != 0 { app.eq.tilt = other.tilt }
	if other.contrast != 0 { app.eq.contrast = other.contrast }
	app.eq.tilt_range = other.tilt_range
}
