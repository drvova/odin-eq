package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"
import "dsp"
import "remote"

@(private="file") PRESET_FILTER :: "Parametric EQ (*.txt, *.pdf)\x00*.txt;*.pdf\x00All files\x00*.*\x00\x00"
@(private="file") SAVE_FILTER :: "Parametric EQ (*.txt)\x00*.txt\x00\x00"
@(private="file") WAV_FILTER :: "WAV files (*.wav)\x00*.wav\x00\x00"
@(private="file") IMPULSE_FILTER :: "Impulse response (*.wav)\x00*.wav\x00All files\x00*.*\x00\x00"
@(private="file") CURVE_FILTER  :: "Frequency response (*.csv, *.txt)\x00*.csv;*.txt\x00All files\x00*.*\x00\x00"

// `name` is what a save suggests. Returns "" when cancelled. The result lives in the temporary allocator.
file_dialog :: proc(save: bool, title, filter: string, extension := "txt", folder := "", name := "") -> string {
	path: [win.MAX_PATH_WIDE]u16
	_ = win.utf8_to_utf16(path[:len(path) - 1], name)
	info := win.OPENFILENAMEW{
		lStructSize = size_of(win.OPENFILENAMEW),
		hwndOwner   = win.HWND(rl.GetWindowHandle()),
		lpstrFilter = win.utf8_to_wstring(filter),
		lpstrTitle  = win.utf8_to_wstring(title),
		lpstrFile   = raw_data(path[:]),
		nMaxFile    = len(path),
		lpstrDefExt = win.utf8_to_wstring(extension),
		lpstrInitialDir = win.utf8_to_wstring(folder) if folder != "" else nil,
		Flags       = (win.SAVE_FLAGS if save else win.OPEN_FLAGS) | win.OFN_NOCHANGEDIR,
	}
	ok := win.GetSaveFileNameW(&info) if save else win.GetOpenFileNameW(&info)
	if !ok { return "" }
	result, _ := win.wstring_to_utf8(cstring16(raw_data(path[:])), -1, context.temp_allocator)
	return result
}

open_preset :: proc() {
	if path := file_dialog(false, "Open preset", PRESET_FILTER, folder = preset_folder()); path != "" { load_preset(path) }
}

load_preset :: proc(path: string) -> (ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil { warn("%s could not be read.", filepath.base(path)); return }
	content, moved := string(data), 0
	if is_pdf(path) {
		content, moved, ok = dsp.pdf_preset(data)
		if !ok { warn("%s is not an EQ sheet by oratory1990.", filepath.base(path)); return }
	}
	state, skipped := dsp.preset_parse(content)
	// Without a preamp in the file, nothing would keep the boosts from clipping.
	state.auto_preamp = is_pdf(path) && !strings.contains(content, "Preamp:")
	// Saving over a file that was not read completely would lose the rest of it.
	complete := skipped == 0 && moved == 0 && strings.equal_fold(filepath.ext(path), ".txt")
	return open_state(state, preset_label(path), path if complete else "", filepath.base(path), skipped, moved)
}

// A preset that is not in a file, so that Save asks for one.
open_preset_text :: proc(name, content: string) -> bool {
	state, skipped := dsp.preset_parse(content)
	return open_state(state, name, "", name, skipped, 0)
}

// `shown` is what messages call it.
@(private="file")
open_state :: proc(state: dsp.State, name, path, shown: string, skipped, moved: int) -> bool {
	if state.count == 0 && state.tilt == 0 && state.contrast == 0 {
		warn("%s contains no supported EQ filters.", shown)
		return false
	}
	commit_history(now = true)
	app.eq = state
	select_band(-1)
	use_preset(name, path, state)
	if moved > 0 {
		warn("Opened %s and moved %s up to 20 Hz, the lowest EQ offers.", shown, counted(moved, "band"))
	} else if skipped > 0 {
		warn("Opened %s, but skipped %s, so it may sound different.", shown, counted(skipped, "unsupported line"))
	} else {
		note("Opened %s", shown)
	}
	return true
}

@(private="file")
is_pdf :: proc(path: string) -> bool { return strings.equal_fold(filepath.ext(path), ".pdf") }

// Automatic headroom's share of an exported preamp.
@(private="file")
exported_ahr_db :: proc() -> f64 {
	return 0 if app.export_without_headroom else audio.engine_headroom_db(app.engine)
}

// Saves to the file the preset came from, or asks for one.
save_preset :: proc() {
	if path := app.presets[app.preset].path; path != "" { write_preset(path) } else { save_preset_as() }
}

save_preset_as :: proc() {
	if path := file_dialog(true, "Save preset", SAVE_FILTER, folder = preset_folder(), name = app.presets[app.preset].name); path != "" { write_preset(path) }
}

@(private="file")
preset_text :: proc() -> string {
	// `eq.preamp` is the last manual value; `preamp_db` is what Auto applies now.
	preamp := app.eq.preamp if app.export_without_headroom else app.preamp_db + exported_ahr_db()
	return dsp.preset_format(&app.eq, preamp, context.temp_allocator)
}

// Copies the selected bands, or the whole EQ with its preamp when none are.
copy_bands :: proc(all := false) {
	if all || app.selected < 0 {
		if app.eq == {auto_preamp = app.eq.auto_preamp} { note("There is nothing to copy yet."); return }
		rl.SetClipboardText(strings.clone_to_cstring(preset_text(), context.temp_allocator))
		note("Copied the whole EQ as text.")
		return
	}
	part := new(dsp.State, context.temp_allocator)
	for b, i in app.eq.bands[:app.eq.count] {
		if app.multi[i] || i == app.selected { dsp.band_add(part, b) }
	}
	content := dsp.preset_format(part, 0, context.temp_allocator)
	content = content[strings.index_byte(content, '\n') + 1:] // the preamp; see paste_bands
	rl.SetClipboardText(strings.clone_to_cstring(content, context.temp_allocator))
	note("Copied %s as text.", counted(part.count, "band"))
}

// Text with a preamp is a whole EQ and replaces this one. Bands alone are added to it.
paste_bands :: proc() {
	if app.locked { note("Bands are locked. Click the lock above the list to change them."); return }
	content := string(rl.GetClipboardText())
	state, skipped := dsp.preset_parse(content)
	if state.count == 0 && state.tilt == 0 && state.contrast == 0 {
		warn("The clipboard has no EQ settings, such as \"Filter 1: ON PK Fc 100 Hz Gain 3 dB Q 1\".")
		return
	}
	commit_history(now = true)
	whole := strings.contains(strings.to_lower(content, context.temp_allocator), "preamp:")
	pasted := state.count
	if whole {
		app.eq, app.preset = state, 0
		select_band(-1)
	} else {
		first := app.eq.count
		for b in state.bands[:state.count] {
			if _, ok := dsp.band_add(&app.eq, b); !ok { break }
		}
		pasted = app.eq.count - first
		select_band(first if pasted > 0 else -1)
		for i in first ..< app.eq.count { app.multi[i] = true }
	}
	skipped += state.count - pasted
	if skipped > 0 {
		warn("Pasted %s and skipped %s. Check that no filter is missing.", counted(pasted, "band"), counted(skipped, "other line"))
	} else {
		note("Pasted %s.", counted(pasted, "band"))
	}
}

@(private="file")
write_preset :: proc(path: string) {
	content := preset_text()
	if os.write_entire_file(path, content) != nil { warn("%s could not be saved.", filepath.base(path)); return }
	before := app.preset
	use_preset(preset_label(path), path, app.eq)
	// Earlier steps now belong to this file too. Otherwise undo followed by Save would
	// write to the file the preset was first opened from.
	for i := app.cursor; i >= 0 && app.history[i].preset == before; i -= 1 { app.history[i].preset = app.preset }
	library_refresh()
	note("Saved %s", filepath.base(path))
}

// Drops the suffix for display.
@(private="file")
preset_label :: proc(path: string) -> string {
	name := filepath.base(path)
	return name[:len(name) - 4] if strings.equal_fold(filepath.ext(name), ".txt") || is_pdf(name) else name
}

@(private="file")
use_preset :: proc(name, path: string, saved: dsp.State) {
	if path != "" {
		for &p, i in app.presets {
			if strings.equal_fold(p.path, path) { p.saved, app.preset = saved, i; return }
		}
	}
	append(&app.presets, Preset{strings.clone(name), strings.clone(path), saved})
	app.preset = len(app.presets) - 1
}

preset_changed :: proc() -> bool { return app.preset > 0 && app.eq != app.presets[app.preset].saved }

open_measurement :: proc() {
	if path := file_dialog(false, "Open measurement", CURVE_FILTER); path != "" { load_measurement(path) }
}

open_target :: proc() {
	if path := file_dialog(false, "Open target", CURVE_FILTER); path != "" { load_target(path) }
}

load_target :: proc(path: string) -> bool {
	if !load_curve(&app.target, path) { return false }
	set_string(&app.target_path, path)
	app.hidden -= {.Target}
	return true
}

open_bounds :: proc() {
	if path := file_dialog(false, "Open preference bounds", CURVE_FILTER); path != "" { load_bounds(path) }
}

load_bounds :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil { warn("%s could not be read.", filepath.base(path)); return false }
	bounds, ok := dsp.curve_parse_bounds(string(data))
	if !ok { warn("%s needs three columns: frequency, lower level and upper level.", filepath.base(path)); return false }
	unload_bounds()
	app.bounds = bounds
	app.hidden -= {.Bounds}
	set_string(&app.bounds_path, path)
	note("Loaded %s", filepath.base(path))
	return true
}

unload_bounds :: proc() {
	for &curve in app.bounds { delete(curve); curve = nil }
	app.bounds_offset = 0
	set_string(&app.bounds_path, "")
}

open_overlay :: proc() {
	if len(app.overlays) == MAX_OVERLAYS { warn("Up to %d headphones can be compared.", MAX_OVERLAYS); return }
	if path := file_dialog(false, "Open measurement to compare", CURVE_FILTER); path != "" { load_overlay(path) }
}

load_overlay :: proc(path: string) -> bool {
	overlay: Overlay
	if !load_curve(&overlay.curve, path) { return false }
	set_string(&overlay.path, path)
	append(&app.overlays, overlay)
	app.hidden -= {.Compared}
	return true
}

remove_overlay :: proc(index: int) {
	delete(app.overlays[index].path)
	delete(app.overlays[index].curve)
	ordered_remove(&app.overlays, index)
}

load_measurement :: proc(path: string) -> bool {
	if !load_curve(&app.measurement, path) { return false }
	delete(app.right)
	app.right = nil
	set_string(&app.measurement_path, path)
	app.hidden -= {.Measurement}
	set_string(&app.right_path, "")
	return true
}

unload_measurement :: proc() {
	delete(app.measurement)
	delete(app.right)
	app.measurement, app.right = nil, nil
	set_string(&app.measurement_path, "")
	set_string(&app.right_path, "")
}

choose_import_path :: proc(side: int) {
	path := file_dialog(false, "Open right measurement" if side == 1 else "Open left measurement", CURVE_FILTER)
	if path != "" { set_string(&app.import_paths[side], path) }
}

load_stereo_measurement :: proc(left, right: string) -> bool {
	texts: [2]string
	for path, side in ([2]string{left, right}) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil { warn("%s could not be read.", filepath.base(path)); return false }
		texts[side] = string(data)
	}
	pair, ok := dsp.curve_parse_pair(texts[0], texts[1])
	if !ok { warn("One of the files has no frequency and level columns."); return false }
	unload_measurement()
	app.measurement, app.right = pair[0], pair[1]
	set_string(&app.measurement_path, left)
	app.hidden -= {.Measurement}
	set_string(&app.right_path, right)
	note("Loaded separate left and right measurements.")
	return true
}

load_curve :: proc(curve: ^dsp.Curve, path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil { warn("%s could not be read.", filepath.base(path)); return false }
	loaded, ok := dsp.curve_parse(string(data))
	if !ok { warn("%s has no frequency and level columns.", filepath.base(path)); return false }
	delete(curve^)
	curve^ = loaded
	note("Loaded %s", filepath.base(path))
	return true
}

@(rodata)
WAV_RATES := [?]int{44_100, 48_000, 88_200, 96_000, 176_400, 192_000}

// The files a WAV export writes, one per sample rate, and how many of them exist.
precise_names :: proc(base: string) -> (names: [len(WAV_RATES)]string, existing: int) {
	for rate, i in WAV_RATES {
		names[i] = fmt.tprintf("%s %d Hz.wav", base, rate)
		if os.exists(names[i]) { existing += 1 }
	}
	return
}

save_precise_wav :: proc() {
	if !app.precise { warn("First run Auto-EQ in Precise mode; that filter is what gets saved."); return }
	path := file_dialog(true, "Save as WAV", WAV_FILTER, "wav", name = app.presets[app.preset].name)
	if path == "" { return }
	base := path[:len(path) - 4] if strings.equal_fold(filepath.ext(path), ".wav") else path
	if _, existing := precise_names(base); existing > 0 {
		// The save dialog only asked about the bare name.
		set_string(&app.wav_base, base)
		app.dialog = .Replace_WAV
		return
	}
	write_precise_wav(base)
}

// Writes what the precise filter and the bands do together, one file per sample rate,
// since a convolver needs the filter at the rate of the music.
write_precise_wav :: proc(base: string) {
	names, _ := precise_names(base)
	ahr_db := exported_ahr_db() // it can change while the files are written
	for rate, i in WAV_RATES {
		samples := dsp.precise_render(&app.eq, &app.impulse, f64(rate), ahr_db)
		data := dsp.impulse_format(samples, rate)
		error := os.write_entire_file(names[i], data)
		delete(data)
		delete(samples[0])
		delete(samples[1])
		if error != nil { warn("%s could not be saved.", filepath.base(names[i])); return }
	}
	for b in app.eq.bands[:app.eq.count] {
		if dsp.band_works(b) && (b.is_dynamic || b.channel == .Mid || b.channel == .Side) {
			warn("Saved %d files without the Mid, Side and dynamic bands, which a stereo WAV can't hold.", len(WAV_RATES))
			return
		}
	}
	note("Saved %d files, one per sample rate, including your bands and preamp.", len(WAV_RATES))
}

open_impulse :: proc() {
	if path := file_dialog(false, "Open impulse response", IMPULSE_FILTER); path != "" { load_impulse(path) }
}

load_impulse :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	defer delete(data)
	if err != nil { warn("%s could not be read.", filepath.base(path)); return false }
	loaded, error := dsp.impulse_parse(data)
	if error != "" { warn("%s %s.", filepath.base(path), error); return false }
	append(&app.filters, Filter{impulse = loaded, path = strings.clone(path)})
	select_filter(len(app.filters))
	note("Loaded %s", filepath.base(path))
	return true
}

// Takes ownership of a filter made by Auto-EQ.
use_precise :: proc(impulse: dsp.Impulse) {
	append(&app.filters, Filter{impulse = impulse, precise = true})
	select_filter(len(app.filters))
}

unload_impulse :: proc() { select_filter(0) }

// Applies app.filters[number - 1], or no convolution for 0.
select_filter :: proc(number: int) {
	filter: Filter
	if number > 0 { filter = app.filters[number - 1] }
	app.filter, app.impulse, app.precise = number, filter.impulse, filter.precise
	set_string(&app.impulse_path, filter.path)
	impulse_changed()
}

// A dropped .wav is an impulse response and a .csv a measurement. A dropped .pdf is a preset, and so is a .txt if it parses as one.
handle_dropped_files :: proc() {
	if !rl.IsFileDropped() { return }
	files := rl.LoadDroppedFiles()
	defer rl.UnloadDroppedFiles(files)
	for path in files.paths[:files.count] {
		p := string(path)
		if strings.equal_fold(filepath.ext(p), ".wav") { load_impulse(p); continue }
		if is_pdf(p) { load_preset(p); continue }
		data, _ := os.read_entire_file(p, context.temp_allocator)
		if state, _ := dsp.preset_parse(string(data)); state.count > 0 { load_preset(p) } else { load_measurement(p) }
	}
}

// ---- Session: restored on the next launch ----

@(private="file")
restore_curves :: proc(session: ^Session) -> (ok: bool) {
	ok = true
	if session.right != "" {
		ok &= load_stereo_measurement(session.measurement, session.right)
	} else if session.measurement != "" {
		ok &= load_measurement(session.measurement)
	}
	if session.target != "" { ok &= load_curve(&app.target, session.target) }
	if session.bounds != "" { ok &= load_bounds(session.bounds) }
	for path in session.overlays { ok &= load_overlay(path) }
	set_string(&app.measurement_path, session.measurement)
	set_string(&app.right_path, session.right)
	set_string(&app.target_path, session.target)
	set_string(&app.bounds_path, session.bounds)
	app.bounds_offset = clamp(session.bounds_offset, -dsp.GAIN_MAX, dsp.GAIN_MAX)
	return
}

Output_Session :: struct {
	used:           bool,
	output:         string,
	exclusive:      bool,
	upsampling:     int,
	filter:         audio.Filter_Length,
	volume_db:      f64,
	monitor:        audio.Monitor,
	eq:             string, // as a preset; "" for the output in use, whose EQ is in session.txt
	auto_preamp:    bool,
	impulse:        string,
	precise:        bool, // `impulse` is our own filter, kept next to this file
	preset_name:    string,
	preset_path:    string,
	preset_changed: bool,
}

// By name, so that files stay valid when actions are added.
@(private="file")
Saved_Hot_Key :: struct { action: string, key, modifiers: u32 }

@(private="file")
Saved_Midi :: struct { action: string, using _: remote.Midi_Control }

Session :: struct {
	using _:        Output_Session, // the one in use, also in files from before there were several
	slot:           int,
	outputs:        [OUTPUTS]Output_Session, // the others
	source:         string,
	running:        bool,
	volume_keys:    [3]f64,
	hot_keys:       []Saved_Hot_Key,
	midi:           []Saved_Midi,
	osc:            Osc_Config,
	phone:          Phone,
	plugins:        []Saved_Plugin,
	app_presets:    []App_Preset,
	light:          bool,
	close_quits:    bool,
	background_told: bool,
	update_by_hand: bool,
	follow_devices: bool,
	version:        string, // of the EQ that saved this; "" up to 1.2.2
	channel:        int,
	export_without_headroom: bool,
	spectrum:       bool,
	route:          bool,
	route_back:     string,
	preset_dir:     string,
	measurement:    string, // this and the following are paths
	right:          string,
	target:         string,
	bounds:         string,
	bounds_offset:  f64,
	overlays:       []string,
	hidden:         bit_set[Curve_Kind; u32],
	card_moved:     bool,
	card_at:        [2]f32,
}

session_path :: proc(name: string) -> (path: string, ok: bool) {
	root, err := os.user_config_dir(context.temp_allocator, roaming = true)
	if err != nil { return "", false }
	dir, _ := os.join_path({root, "OdinEQ"}, context.temp_allocator)
	if !os.exists(dir) && os.make_directory_all(dir) != nil { return "", false }
	joined, _ := os.join_path({dir, name}, context.temp_allocator)
	return joined, true
}

// Filters made by Auto-EQ, by output.
PRECISE_FILES := [OUTPUTS]string{"precise.wav", "precise-b.wav", "precise-c.wav"}

// What is on disk already, so that autosaving only writes changes.
@(private="file")
saved: struct {
	settings, eq: string,
	precise:      [OUTPUTS]int, // which of app.filters each of PRECISE_FILES holds, as app.filter
	checked_at:   f64,
}

// Saves changes within a few seconds, so that a crash cannot lose more than that.
session_autosave :: proc() {
	INTERVAL :: 2.0
	if rl.GetTime() - saved.checked_at < INTERVAL || rl.IsMouseButtonDown(.LEFT) { return }
	saved.checked_at = rl.GetTime()
	session_save(only_changes = true)
}

// Replaces a file in one step: a crash or power cut leaves the old or the new one, never a part.
replace_file :: proc(path: string, data: []byte) -> bool {
	temporary := fmt.tprintf("%s.new", path)
	file, err := os.create(temporary)
	if err != nil { return false }
	_, err = os.write(file, data)
	if err == nil { err = os.sync(file) }
	closed := os.close(file)
	return err == nil && closed == nil && os.rename(temporary, path) == nil
}

// Writes the output's filter to its file if Auto-EQ made it and it is not there yet.
@(private="file")
output_session :: proc(index: int) -> (session: Output_Session) {
	state, edit := output_state(index)
	if !state.used { return }
	preset := &app.presets[edit.preset]
	session = {
		used        = true,
		output      = state.output,
		exclusive   = state.config.exclusive,
		upsampling  = state.config.factor,
		filter      = state.config.filter,
		volume_db   = state.volume_db,
		monitor     = state.monitor,
		auto_preamp = edit.eq.auto_preamp,
		impulse     = state.impulse_path,
		preset_name = preset.name,
		preset_path = preset.path,
		preset_changed = edit.preset > 0 && edit.eq != preset.saved,
	}
	if index != app.slot { session.eq = dsp.preset_format(&edit.eq, edit.eq.preamp, context.temp_allocator) }
	if edit.filter == 0 || !app.filters[edit.filter - 1].precise { return }
	session.precise = true
	path := session_path(PRECISE_FILES[index]) or_else ""
	if saved.precise[index] != edit.filter && path != "" {
		impulse := &app.filters[edit.filter - 1].impulse
		data := dsp.impulse_format(impulse.samples, int(impulse.sample_rate), context.temp_allocator)
		saved.precise[index] = edit.filter if replace_file(path, data) else 0
	}
	session.impulse = path if saved.precise[index] == edit.filter else ""
	return
}

// Makes a saved output the present state, except for its EQ. False when its filter could not be opened.
@(private="file")
restore_output :: proc(session: ^Output_Session, index: int) -> (ok: bool) {
	ok = true
	app.eq.auto_preamp = session.auto_preamp
	set_string(&app.output, session.output)
	app.volume_db = clamp(session.volume_db, -80, 0)
	switch session.upsampling {
	case 2, 4, 8, 16: app.output_config = {true, session.upsampling, session.filter}
	case:             app.output_config = {session.exclusive, 1, session.filter}
	}
	app.monitor = session.monitor
	if app.monitor.cutoff_hz == 0 { app.monitor.cutoff_hz = 650 }
	if app.monitor.feed_db == 0 { app.monitor.feed_db = -9.5 }
	if app.monitor.dim_db == 0 { app.monitor.dim_db = DIM_DB }
	if app.monitor.listen < min(audio.Listen) || app.monitor.listen > max(audio.Listen) { app.monitor.listen = .Stereo }
	if app.monitor.night_lufs == 0 { app.monitor.night_lufs = NIGHT_LUFS }
	app.monitor.night_lufs = clamp(app.monitor.night_lufs, -50, -10)
	app.monitor.normal_db = clamp(app.monitor.normal_db, -80, 0)
	for &ms in app.monitor.delay_ms { ms = clamp(ms, 0, audio.MAX_DELAY_MS) }

	select_filter(0)
	if session.impulse != "" {
		// Outputs with the same file share it, and then switch without a pause.
		known := 0
		for f, i in app.filters { if !session.precise && f.path == session.impulse { known = i + 1 } }
		if known > 0 { select_filter(known) } else { ok = load_impulse(session.impulse) }
		if ok && session.precise {
			filter := &app.filters[app.filter - 1]
			set_string(&filter.path, "")
			filter.precise = true
			select_filter(app.filter)
			saved.precise[index] = app.filter
		} else if !ok && !session.precise {
			set_string(&app.impulse_path, session.impulse) // perhaps on a drive that is not connected now
		}
	}

	app.preset = 0
	if session.preset_name != "" {
		in_file := app.eq
		if session.preset_changed {
			in_file = {}
			// Another output may have the same preset unchanged.
			for p in app.presets { if p.path != "" && strings.equal_fold(p.path, session.preset_path) { in_file = p.saved } }
		}
		use_preset(session.preset_name, session.preset_path, in_file)
	}
	return
}

session_save :: proc(only_changes := false) {
	settings_path := session_path("settings.json") or_else ""
	eq_path := session_path("session.txt") or_else ""
	if settings_path == "" || eq_path == "" { warn("Settings could not be saved."); return }
	overlays := make([]string, len(app.overlays), context.temp_allocator)
	for o, i in app.overlays { overlays[i] = o.path }
	session := Session{
		slot        = app.slot,
		source      = app.source,
		running     = audio_wanted(),
		volume_keys = app.volume_keys,
		light       = app.light,
		close_quits = app.close_quits,
		background_told = app.background_told,
		update_by_hand = app.update_by_hand,
		follow_devices = app.follow_devices,
		version     = updates.version,
		channel     = int(app.channel),
		export_without_headroom = app.export_without_headroom,
		spectrum    = app.spectrum,
		route       = app.route,
		route_back  = app.route_back,
		preset_dir  = app.preset_dir,
		measurement = app.measurement_path,
		right       = app.right_path,
		target      = app.target_path,
		bounds      = app.bounds_path,
		bounds_offset = app.bounds_offset,
		overlays    = overlays,
		hidden      = app.hidden,
		card_moved  = app.graph.card_moved,
		card_at     = app.graph.card_at,
	}
	(^Output_Session)(&session)^ = output_session(app.slot) // its first member, which has no name so that JSON does not nest it
	for &other, i in session.outputs { if i != app.slot { other = output_session(i) } }
	hot_keys := make([dynamic]Saved_Hot_Key, context.temp_allocator)
	for hot_key, action in app.hot_keys {
		if hot_key.key != 0 { append(&hot_keys, Saved_Hot_Key{fmt.tprint(action), hot_key.key, hot_key.modifiers}) }
	}
	session.hot_keys = hot_keys[:]
	midi := make([dynamic]Saved_Midi, context.temp_allocator)
	for control, action in app.midi {
		if control.kind != .None { append(&midi, Saved_Midi{action = fmt.tprint(action), kind = control.kind, channel = control.channel, number = control.number}) }
	}
	session.plugins, session.app_presets = plugins_session(), app.app_presets[:]
	session.midi, session.osc, session.phone = midi[:], app.osc, app.phone
	data, err := json.marshal(session, {pretty = true}, context.temp_allocator)
	eq := dsp.preset_format(&app.eq, app.eq.preamp, context.temp_allocator)
	if only_changes && string(data) == saved.settings && eq == saved.eq { return }
	// Remembered even if writing fails, so that autosaving warns once per change.
	set_string(&saved.settings, string(data))
	set_string(&saved.eq, eq)
	if err != nil || !replace_file(settings_path, data) || !replace_file(eq_path, transmute([]byte)eq) {
		warn("Settings could not be saved.")
	}
}

// Returns whether audio was running when the session was saved.
// `version` is Session.version, owned; `first` means that nothing was saved yet.
session_load :: proc() -> (resume: bool, version: string, first: bool) {
	if path, ok := session_path("session.txt"); ok && os.exists(path) {
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
			app.eq, _ = dsp.preset_parse(string(data))
		}
	}
	app.eq.auto_preamp = true
	path, ok := session_path("settings.json")
	if !ok || !os.exists(path) { return false, "", true }
	session: Session
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || json.unmarshal(data, &session, allocator = context.temp_allocator) != nil {
		// Set aside, because the next save would overwrite it.
		aside := session_path("settings-unreadable.json") or_else ""
		if aside != "" && os.rename(path, aside) == nil {
			warn("Saved settings could not be read, so defaults are used. The old file is now settings-unreadable.json.")
		} else {
			warn("Saved settings could not be read, so defaults are used.")
		}
		return false, "", true
	}
	set_string(&app.source, session.source)
	current, loaded := app.eq, true
	for &other, i in session.outputs {
		if !other.used || i == session.slot { continue }
		app.slot = i
		app.eq, _ = dsp.preset_parse(other.eq)
		loaded &= restore_output(&other, i)
		append(&app.history, Edit{app.eq, app.filter, app.preset})
		remember_output()
	}
	app.slot = clamp(session.slot, 0, OUTPUTS - 1)
	app.eq = current
	loaded &= restore_output(&session, app.slot)
	if session.volume_keys != 0 { for db, i in session.volume_keys { app.volume_keys[i] = clamp(db, -80, 0) } } // files from before have none
	for s in session.hot_keys {
		if action, known := reflect.enum_from_name(Action, s.action); known && usable({s.key, s.modifiers}) { app.hot_keys[action] = {s.key, s.modifiers} }
	}
	plugins_restore(session.plugins)
	app_presets_restore(session.app_presets)
	app.phone.on, app.phone.secure = session.phone.on, session.phone.secure
	for saved in session.phone.paired {
		append(&app.phone.paired, Paired{id = strings.clone(saved.id), name = strings.clone(saved.name), key = strings.clone(saved.key)})
	}
	for s in session.midi {
		if action, known := reflect.enum_from_name(Action, s.action); known && (s.kind == .Note || s.kind == .Controller) { app.midi[action] = {s.kind, s.channel, s.number} }
	}
	if session.osc.port >= 1024 && session.osc.port <= 65535 && session.osc.access >= .Off && session.osc.access <= .Network { app.osc = session.osc }
	app.light = session.light
	app.close_quits, app.background_told = session.close_quits, session.background_told
	app.update_by_hand, app.follow_devices = session.update_by_hand, session.follow_devices
	if session.channel >= 0 && session.channel < len(dsp.Channel) { app.channel = dsp.Channel(session.channel) }
	app.export_without_headroom = session.export_without_headroom
	app.spectrum, app.route = session.spectrum, session.route
	set_string(&app.route_back, session.route_back)
	set_string(&app.preset_dir, session.preset_dir)
	loaded &= restore_curves(&session)
	if !loaded {
		warn("Some files from last time could not be opened. They may have moved.")
	} else if !app.message_is_warning {
		set_string(&app.message, "")
	}
	app.hidden = session.hidden // loading a curve shows it
	app.graph.card_moved, app.graph.card_at = session.card_moved, session.card_at
	return session.running, strings.clone(session.version), false
}
