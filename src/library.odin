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
	path, _ := os.join_path({preset_folder(), strings.concatenate({name, ".txt"}, context.temp_allocator)}, context.temp_allocator)
	return load_preset(path)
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
