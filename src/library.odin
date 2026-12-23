package main

import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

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
}

library_load :: proc(index: int) {
	path, _ := os.join_path({preset_folder(), strings.concatenate({app.library[index], ".txt"}, context.temp_allocator)}, context.temp_allocator)
	load_preset(path)
}

choose_preset_folder :: proc() {
	com := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if com >= 0 { win.CoUninitialize() }
	NEW_DIALOG_STYLE :: 0x40
	info := win.BROWSEINFOW{
		hwndOwner = win.HWND(rl.GetWindowHandle()),
		lpszTitle = win.utf8_to_wstring("Folder for presets. Choose one in OneDrive or Dropbox to share them between computers."),
		ulFlags   = win.BIF_RETURNONLYFSDIRS | NEW_DIALOG_STYLE,
	}
	chosen := win.SHBrowseForFolderW(&info)
	if chosen == nil { return }
	defer win.CoTaskMemFree(chosen)
	path: [win.MAX_PATH_WIDE]u16
	if !win.SHGetPathFromIDListW(chosen, raw_data(path[:])) { warn("This folder cannot be used."); return }
	name, _ := win.wstring_to_utf8(cstring16(raw_data(path[:])), -1, context.temp_allocator)
	set_string(&app.preset_dir, name)
	library_refresh()
	note("Presets are now in %s", name)
}
