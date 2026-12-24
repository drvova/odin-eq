package main

import "core:archive/zip"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import win "core:sys/windows"

// Keeps everything the user has set up in one zip file, and brings it back on this or another
// computer: settings, outputs with their EQ, presets, and copies of the curves and filters in use.
// Paired phones stay out of it, because their keys must not travel.
//
// Restoring happens while EQ starts, before the settings are read, so EQ restarts for it.

@(private="file") FILTER :: "EQ backup (*.zip)\x00*.zip\x00\x00"
@(private="file") STAGED_FILE :: "restore.zip" // to be restored at the next start
@(private="file") SETTINGS, EQ_TEXT :: "settings.json", "session.txt" // in the zip, called as in the folder
@(private="file") PRESETS,  FILES   :: "presets/", "files/"
@(private="file") MAX_SIZE :: 512 << 20 // of one file in a backup

RESTART_FLAG :: "--restart" // waits until the copy that started this one has ended

@(private="file") backup: struct {
	chosen: string, // owned; what the restore dialog asks about
	made:   string, // owned; when that backup was made
}

back_up :: proc() {
	year, month, day := time.date(time.now())
	path := file_dialog(true, "Back up everything", FILTER, "zip", name = fmt.tprintf("Odin EQ backup %04d-%02d-%02d.zip", year, int(month), day))
	if path == "" { return }
	missing, ok := write_backup(path)
	switch {
	case !ok:         warn("The backup could not be written.")
	case missing > 0: warn("Backed up to %s, but without %s that could not be found.", filepath.base(path), counted(missing, "file"))
	case:             note("Backed up everything to %s", filepath.base(path))
	}
}

// Every path in a session to a file that has to come along.
@(private="file")
session_files :: proc(session: ^Session) -> []^string {
	paths := make([dynamic]^string, context.temp_allocator)
	append(&paths, &session.measurement, &session.right, &session.target, &session.bounds, &session.impulse, &session.preset_path)
	for &path in session.overlays { append(&paths, &path) }
	for &output in session.outputs { append(&paths, &output.impulse, &output.preset_path) }
	return paths[:]
}

@(private="file")
write_backup :: proc(path: string) -> (missing: int, ok: bool) {
	session_save()
	context.allocator = context.temp_allocator
	session: Session
	settings := os.read_entire_file(session_path(SETTINGS) or_return, context.temp_allocator) or_else nil
	eq := os.read_entire_file(session_path(EQ_TEXT) or_return, context.temp_allocator) or_else nil
	if eq == nil || json.unmarshal(settings, &session) != nil { return }

	writer: zip.Writer
	if zip.create(&writer, path) != nil { return }
	defer zip.close(&writer)
	inside: map[string]string // where a file on this computer went, by its path in lower case
	library_refresh()
	for name in app.library {
		file := strings.concatenate({name, ".txt"})
		from, _ := os.join_path({preset_folder(), file}, context.temp_allocator)
		data := os.read_entire_file(from, context.temp_allocator) or_continue
		to := strings.concatenate({PRESETS, file})
		if zip.write_entry(&writer, to, data) != nil { return }
		inside[strings.to_lower(from)] = to
	}
	for file in session_files(&session) {
		if file^ == "" { continue }
		key := strings.to_lower(file^)
		if key not_in inside {
			data, error := os.read_entire_file(file^, context.temp_allocator)
			if error != nil { missing += 1; continue }
			to := fmt.tprintf("%s%d %s", FILES, len(inside), filepath.base(file^)) // the number keeps equal names apart
			if zip.write_entry(&writer, to, data) != nil { return }
			inside[key] = to
		}
		file^ = inside[key]
	}
	session.phone, session.preset_dir, session.route_back = {}, "", ""
	settings, _ = json.marshal(session, {pretty = true})
	if settings == nil || zip.write_entry(&writer, SETTINGS, settings) != nil || zip.write_entry(&writer, EQ_TEXT, eq) != nil { return }
	return missing, zip.commit(&writer) == nil
}

// Reads the files of a backup by their names in it. Returns nil if it is none.
@(private="file")
read_backup :: proc(path: string) -> (files: map[string][]byte, session: Session) {
	context.allocator = context.temp_allocator
	reader: zip.Reader
	if zip.open(&reader, path) != nil { return nil, {} }
	defer zip.close(&reader)
	it := zip.iterator_create(&reader)
	defer zip.iterator_destroy(&it)
	for info in zip.iterate(&it) {
		if info.type != .Regular || info.size > MAX_SIZE { continue }
		data: [dynamic]byte
		if zip.extract_current(&it, &data) != nil { return nil, {} } // damaged
		files[strings.clone(info.path)] = data[:]
	}
	if EQ_TEXT not_in files || json.unmarshal(files[SETTINGS] or_else nil, &session) != nil { return nil, {} }
	return
}

open_restore :: proc() {
	path := file_dialog(false, "Restore a backup", FILTER, "zip")
	if path == "" { return }
	if files, _ := read_backup(path); files == nil { warn("%s is not a backup of EQ, or it is damaged.", filepath.base(path)); return }
	set_string(&backup.chosen, path)
	info, _ := os.stat(path, context.temp_allocator)
	year, month, day := time.date(info.modification_time)
	set_string(&backup.made, fmt.tprintf("%04d-%02d-%02d", year, int(month), day))
	app.dialog = .Restore
}

draw_restore_dialog :: proc(w, h: f32) {
	r := dialog_frame("Restore this backup?", w, h, 500, 220)
	x, width := r.x + 20, r.width - 40
	name := filepath.base(backup.chosen)
	text_fitted({x, r.y + 52, width, 22}, name)
	explain({x, r.y + 52, width, 22}, backup.chosen)
	text({x, r.y + 75, width, 20}, fmt.tprintf("Saved %s", backup.made), theme.muted, .Small)
	text_wrapped({x, r.y + 106, width, 20}, "It takes the place of your settings, outputs and EQ. Your presets stay, and what you have now is backed up first. EQ restarts, so the sound stops for a moment.", theme.muted, .Small)
	y := r.y + r.height - 52
	if button({"restore-cancel", 0}, {x, y, 120, 36}, "Cancel") { app.dialog = .None }
	if primary_button({"restore-apply", 0}, {r.x + r.width - 140, y, 120, 36}, "Restore") {
		app.dialog = .None
		stage_restore(backup.chosen)
	}
}

@(private="file")
stage_restore :: proc(path: string) {
	folder, ok := session_path("backups")
	if !ok || (!os.exists(folder) && os.make_directory(folder) != nil) { warn("Nothing was restored, because your present settings could not be backed up."); return }
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	before, _ := os.join_path({folder, fmt.tprintf("Before restoring %04d-%02d-%02d %02d%02d%02d.zip", year, int(month), day, hour, minute, second)}, context.temp_allocator)
	if _, written := write_backup(before); !written { warn("Nothing was restored, because your present settings could not be backed up."); return }
	data, error := os.read_entire_file(path, context.temp_allocator)
	staged, _ := session_path(STAGED_FILE)
	if error != nil || !replace_file(staged, data) { warn("The backup could not be read."); return }
	app.restart = true
	window_quit()
}

// Called before the settings are read. A problem leaves them as they are.
restore_staged :: proc() -> (problem: string) {
	staged, ok := session_path(STAGED_FILE)
	if !ok || !os.exists(staged) { return "" }
	defer os.remove(staged) // tried once, or a bad backup could keep EQ from starting
	context.allocator = context.temp_allocator
	files, session := read_backup(staged)
	if files == nil { return "The backup could not be read, so nothing was restored." }

	// What belongs to this computer stays.
	present: Session
	settings_path, _ := session_path(SETTINGS)
	eq_path, _ := session_path(EQ_TEXT)
	if data, error := os.read_entire_file(settings_path, context.temp_allocator); error == nil { json.unmarshal(data, &present) }
	session.phone, session.route_back, session.preset_dir = present.phone, present.route_back, present.preset_dir
	presets := present.preset_dir
	if presets == "" || !os.exists(presets) { presets = session_path("presets") or_else ""; session.preset_dir = "" }
	others, _ := session_path("restored")

	placed: map[string]string
	for name, data in files {
		folder, file := "", ""
		switch {
		case strings.has_prefix(name, PRESETS): folder, file = presets, name[len(PRESETS):]
		case strings.has_prefix(name, FILES):   folder, file = others, name[len(FILES):]
		case: continue
		}
		if file == "" || strings.index_any(file, `/\:`) >= 0 { continue } // never outside the folder
		placed[name] = place_file(folder, file, data)
		if placed[name] == "" { return "The files of the backup could not be written, so nothing was restored." }
	}
	// A filter made by Auto-EQ has a place of its own for each output, see output_session.
	precise :: proc(output: ^Output_Session, index: int, files: map[string][]byte) -> bool {
		if !output.precise || output.impulse not_in files { return true }
		path, _ := session_path(PRECISE_FILES[index])
		if !replace_file(path, files[output.impulse]) { return false }
		output.impulse = path
		return true
	}
	session.slot = clamp(session.slot, 0, OUTPUTS - 1)
	written := precise(&session, session.slot, files)
	for &output, i in session.outputs { if i != session.slot { written &= precise(&output, i, files) } }
	for file in session_files(&session) { if to, found := placed[file^]; found { file^ = to } }
	settings, error := json.marshal(session, {pretty = true})
	if !written || error != nil || !replace_file(eq_path, files[EQ_TEXT]) || !replace_file(settings_path, settings) {
		return "The backup could not be restored completely."
	}
	return ""
}

// Writes a file without replacing one of the same name that differs. Returns where it is, "" on failure.
@(private="file")
place_file :: proc(folder, name: string, data: []byte) -> string {
	if !os.exists(folder) && os.make_directory_all(folder) != nil { return "" }
	for n in 1 ..= 99 {
		file := name if n == 1 else fmt.tprintf("%s (%d)%s", filepath.stem(name), n, filepath.ext(name))
		path, _ := os.join_path({folder, file}, context.temp_allocator)
		if os.exists(path) {
			there, error := os.read_entire_file(path, context.temp_allocator)
			if error != nil || string(there) != string(data) { continue }
			return path
		}
		return path if replace_file(path, data) else ""
	}
	return ""
}

// Starts this program again. The new copy waits until this one has ended.
start_again :: proc() {
	own := os.get_executable_path(context.temp_allocator) or_else ""
	win.ShellExecuteW(nil, "open", win.utf8_to_wstring(own), RESTART_FLAG, nil, win.SW_SHOWNORMAL)
}

wait_for_restart :: proc() {
	PATIENCE :: 15 * time.Second
	begin := time.tick_now()
	for app_running() && time.tick_since(begin) < PATIENCE { time.sleep(50 * time.Millisecond) }
}
