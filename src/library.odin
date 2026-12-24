package main

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

foreign import shlwapi "system:Shlwapi.lib"

@(private="file", default_calling_convention="system")
foreign shlwapi {
	StrCmpLogicalW :: proc(a, b: win.LPCWSTR) -> i32 ---
}

// Presets are ordinary files in one folder. Pointing it at a folder that OneDrive, Dropbox
// or the like keeps in sync shares them between computers.

preset_folder :: proc() -> string {
	if app.preset_dir != "" { return app.preset_dir }
	path := session_path("presets") or_else ""
	if path != "" && !os.exists(path) { os.make_directory(path) }
	return path
}

// Reads the folder again, so presets that arrived from another computer show up.
library_refresh :: proc() {
	for name in app.library { delete(name) }
	clear(&app.library)
	entries, err := os.read_all_directory_by_path(preset_folder(), context.temp_allocator)
	if err != nil { return }
	for entry in entries {
		if entry.type == .Directory || !strings.equal_fold(filepath.ext(entry.name), ".txt") { continue }
		append(&app.library, strings.clone(filepath.stem(entry.name)))
	}
	// The order Explorer uses, with 2 before 10.
	slice.sort_by(app.library[:], proc(a, b: string) -> bool { return StrCmpLogicalW(win.utf8_to_wstring(a), win.utf8_to_wstring(b)) < 0 })
}

library_open :: proc(name: string) -> (ok: bool) {
	return load_preset(library_path(name))
}

// The preset that is `step` places further in the folder, from the start again after the last.
library_step :: proc(step: int) {
	library_refresh()
	count := len(app.library)
	if count == 0 { note("There are no presets in the preset folder yet."); return }
	at, found := slice.linear_search(app.library[:], app.presets[app.preset].name)
	if !found { at = -1 if step > 0 else count }
	// Past any that do not open, or it would try the same one for ever.
	for n in 1 ..= count { if library_open(app.library[(at + step * n) %% count]) { return } }
}

@(private="file") deleting: string // owned; the preset that the dialog asks about

ask_to_delete :: proc(name: string) {
	set_string(&deleting, name)
	app.dialog = .Delete_Preset
}

@(private="file")
library_path :: proc(name: string) -> string {
	path, _ := os.join_path({preset_folder(), strings.concatenate({name, ".txt"}, context.temp_allocator)}, context.temp_allocator)
	return path
}

draw_delete_preset_dialog :: proc(w, h: f32) {
	in_use := strings.equal_fold(app.presets[app.preset].path, library_path(deleting))
	r := dialog_frame("Delete this preset?", w, h, 460, 200 if in_use else 178)
	x, width := r.x + 20, r.width - 40
	text_fitted({x, r.y + 52, width, 22}, deleting)
	message := "Its file goes to the Recycle Bin. It is in use, so the EQ is cleared too. Undo (Ctrl+Z) brings the bands back." if in_use else "Its file goes to the Recycle Bin."
	text_wrapped({x, r.y + 78, width, 20}, message, theme.muted, .Small)
	y := r.y + r.height - 52
	if button({"delete-cancel", 0}, {x, y, 120, 36}, "Cancel") { app.dialog = .None }
	if primary_button({"delete-apply", 0}, {r.x + r.width - 140, y, 120, 36}, "Delete") {
		app.dialog = .None
		delete_preset(deleting, in_use)
	}
}

@(private="file")
delete_preset :: proc(name: string, in_use: bool) {
	path := library_path(name)
	if os.exists(path) && !recycle(path) { warn("%s could not be deleted.", name); return }
	if in_use { reset_eq() }
	// Saving must not write the file again without asking for a name.
	for &p in app.presets { if strings.equal_fold(p.path, path) { set_string(&p.path, "") } }
	for &entry in app.app_presets { if strings.equal_fold(entry.preset, name) { set_string(&entry.preset, "") } }
	library_refresh()
	note("Deleted %s. It is in the Recycle Bin.", name)
}

@(private="file")
recycle :: proc(path: string) -> bool {
	names := win.utf8_to_utf16(strings.concatenate({path, "\x00"}, context.temp_allocator), context.temp_allocator) // a list, so it ends with two zeros
	operation := win.SHFILEOPSTRUCTW{
		hwnd   = win.HWND(rl.GetWindowHandle()),
		wFunc  = win.FO_DELETE,
		pFrom  = cstring16(raw_data(names)),
		// Without questions, except when a drive has no bin and the file would be gone for good.
		fFlags = win.FOF_ALLOWUNDO | win.FOF_SILENT | win.FOF_NOCONFIRMATION | win.FOF_NOERRORUI | win.FOF_WANTNUKEWARNING,
	}
	return win.SHFileOperationW(&operation) == 0 && !operation.fAnyOperationsAborted && !os.exists(path)
}

choose_preset_folder :: proc() {
	name, ok := folder_dialog("Folder for presets", preset_folder())
	if !ok { return }
	set_string(&app.preset_dir, name)
	library_refresh()
	note("Presets are now in %s", name)
}

// `ok` is false when the user cancels.
folder_dialog :: proc(title, start: string) -> (path: string, ok: bool) {
	dialog: ^win.IFileOpenDialog
	if win.CoCreateInstance(win.CLSID_FileOpenDialog, nil, win.CLSCTX_INPROC_SERVER, win.IID_IFileOpenDialog, (^rawptr)(&dialog)) < 0 {
		warn("The folder dialog could not be opened.")
		return
	}
	defer dialog->Release()
	dialog->SetOptions(win.FOS_PICKFOLDERS | win.FOS_FORCEFILESYSTEM)
	dialog->SetTitle(win.utf8_to_wstring(title))
	folder: ^win.IShellItem
	if win.SHCreateItemFromParsingName(win.utf8_to_wstring(start), nil, win.IID_IShellItem, (^rawptr)(&folder)) >= 0 {
		dialog->SetFolder(folder)
		folder->Release()
	}
	if dialog->Show(win.HWND(rl.GetWindowHandle())) < 0 { return }
	chosen: ^win.IShellItem
	if dialog->GetResult(&chosen) < 0 { return }
	defer chosen->Release()
	wide: win.LPWSTR
	if chosen->GetDisplayName(.FILESYSPATH, &wide) < 0 { return }
	defer win.CoTaskMemFree(rawptr(wide))
	name, err := win.wstring_to_utf8(cstring16(wide), -1, context.temp_allocator)
	return name, err == nil
}
