package main

import "core:os"
import "core:sync"
import "core:thread"
import win "core:sys/windows"

foreign import urlmon "system:Urlmon.lib"

@(default_calling_convention="system", private="file")
foreign urlmon {
	URLDownloadToFileW :: proc(caller: rawptr, url, file: win.LPCWSTR, reserved: u32, callback: rawptr) -> win.HRESULT ---
}

// Loads one address at a time in the background. Must stay where it is while busy.
Download :: struct {
	worker:    ^thread.Thread, // nil when idle
	done:      bool, // atomic; from here on the worker touches nothing
	url, file: string, // owned
	data:      []byte, // owned; nil when it failed
}

// `temporary` names a file in the settings folder that no other download uses.
download_start :: proc(d: ^Download, url, temporary: string) -> bool {
	file, ok := session_path(temporary)
	if d.worker != nil || !ok { return false }
	set_string(&d.url, url)
	set_string(&d.file, file)
	d.done = false
	d.worker = thread.create_and_start_with_poly_data(d, download_thread)
	return true
}

// Hands over the result once, when it is there. The caller deletes it.
download_take :: proc(d: ^Download) -> (data: []byte, finished: bool) {
	if d.worker == nil || !sync.atomic_load(&d.done) { return nil, false }
	thread.destroy(d.worker)
	data = d.data
	d.worker, d.data = nil, nil
	return data, true
}

@(private="file")
download_thread :: proc(d: ^Download) {
	defer sync.atomic_store(&d.done, true)
	defer free_all(context.temp_allocator)
	if URLDownloadToFileW(nil, win.utf8_to_wstring(d.url), win.utf8_to_wstring(d.file), 0, nil) >= 0 {
		data, error := os.read_entire_file(d.file, context.allocator)
		if error == nil && len(data) > 0 { d.data = data }
	}
	os.remove(d.file)
}
