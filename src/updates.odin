package main

import "core:crypto/hash"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import win "core:sys/windows"
import rl "vendor:raylib"

import "remote"

// Keeps EQ up to date from its releases on GitHub. A new setup program is downloaded in the
// background and runs when EQ starts next, or at once when the user asks for it, because
// updating interrupts the sound. The release list also holds what is new in each version.

HOME_PAGE :: "https://github.com/drvova/odin-eq"
@(private="file") LIST       :: "https://api.github.com/repos/drvova/odin-eq/releases?per_page=50"
@(private="file") FILES      :: HOME_PAGE + "/releases/download/"
@(private="file") SETUP_NAME :: "odin-eq-setup.exe"
@(private="file") LIST_FILE  :: "releases.json"
@(private="file") READY_FILE :: "odin-eq-update.exe" // checked, and waiting for the next start
@(private="file") USED_FILE  :: "odin-eq-update-used.exe" // renamed before it runs, so that a failing update cannot keep EQ from starting

updates: struct {
	download:    Download,
	for_setup:   bool, // the download is the setup program, not the list
	next_check:  f64,
	version:     string, // owned; of this program
	own:         remote.Version,
	arena:       virtual.Arena, // holds `releases`
	releases:    []remote.Release, // newest first
	reached:     bool, // the list came from GitHub since EQ started
	problem:     string, // literal; what went wrong last
	ready:       remote.Version, // of READY_FILE, 0 without one
	install_now: bool, // once it is
	installed:   bool, // this is the copy that the setup program installed, and so can update
}

// Runs the setup program that an earlier run of EQ downloaded. Returns true if EQ has to make way for it.
updates_install_waiting :: proc(minimized: bool) -> bool {
	used, _ := session_path(USED_FILE)
	os.remove(used)
	path, ok := session_path(READY_FILE)
	if !ok || !os.exists(path) || !installed_copy() { return false }
	waiting, known := remote.version_parse(file_version(path))
	own, _ := remote.version_parse(program_version())
	if !known || !remote.version_newer(waiting, own) { os.remove(path); return false }
	return run_setup(minimized)
}

@(private="file")
run_setup :: proc(minimized: bool) -> bool {
	path, _ := session_path(READY_FILE)
	used, _ := session_path(USED_FILE)
	os.remove(used)
	if os.rename(path, used) != nil { return false }
	command := fmt.tprintf(`"%s" %s%s`, used, UPDATE_FLAG, " " + MINIMIZED_FLAG if minimized else "")
	startup := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	process: win.PROCESS_INFORMATION
	if !win.CreateProcessW(nil, win.utf8_to_wstring(command), nil, nil, false, 0, nil, nil, &startup, &process) { return false }
	win.CloseHandle(process.hThread)
	win.CloseHandle(process.hProcess)
	return true
}

// `last` is the version that saved the settings, "" for one from before they said so, and `first`
// means that there were none.
updates_init :: proc(last: string, first: bool) {
	FIRST_CHECK :: 10
	updates.next_check = FIRST_CHECK
	updates.installed = installed_copy()
	set_string(&updates.version, program_version())
	own, known := remote.version_parse(updates.version)
	if !known { updates.next_check = max(f64); return } // a build without a version
	updates.own = own
	if path, ok := session_path(LIST_FILE); ok {
		if data, error := os.read_entire_file(path, context.temp_allocator); error == nil { releases_use(data) }
	}
	before, _ := remote.version_parse(last)
	if first || !remote.version_newer(own, before) { return }
	if bool(win.IsWindowVisible(win.HWND(rl.GetWindowHandle()))) && app.dialog == .None {
		open_about()
	} else {
		tray_tell(fmt.tprintf("EQ is updated to %s", updates.version), "See what is new under Settings, About.")
	}
}

// Called every frame.
updates_update :: proc() {
	HOUR :: 3600.0
	if updates.download.worker == nil {
		if !app.update_by_hand && rl.GetTime() > updates.next_check { updates_check() }
		return
	}
	data, finished := download_take(&updates.download)
	if !finished { return }
	defer delete(data)
	if !updates.for_setup {
		if !releases_use(data) {
			updates.next_check = rl.GetTime() + HOUR
			updates.problem = "GitHub could not be reached."
			return
		}
		updates.reached = true
		if path, ok := session_path(LIST_FILE); ok { replace_file(path, data) }
		if !app.update_by_hand { updates_fetch() }
		return
	}
	release := updates_available()
	path, _ := session_path(READY_FILE)
	sum: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, data, sum[:])
	if release == nil || remote.to_hex(sum[:]) != release.sha256 || !replace_file(path, data) {
		updates.problem, updates.install_now = "The update could not be downloaded.", false
		return
	}
	updates.ready = release.version
	if updates.install_now { updates_install(); return }
	tray_tell(fmt.tprintf("EQ %s is ready", version_text(release.version)), "It installs when EQ starts next, or now under Settings, About.")
}

updates_check :: proc() {
	DAY :: 24 * 3600.0
	updates.next_check = rl.GetTime() + DAY
	updates.for_setup, updates.problem = false, ""
	download_start(&updates.download, LIST, "releases.tmp")
}

// The newest release, if this program is older and can be updated to it.
updates_available :: proc() -> ^remote.Release {
	if len(updates.releases) == 0 { return nil }
	newest := &updates.releases[0]
	return newest if newest.file != "" && remote.version_newer(newest.version, updates.own) else nil
}

@(private="file")
updates_fetch :: proc() {
	release := updates_available()
	if release == nil || !updates.installed || updates.ready == release.version { return }
	updates.for_setup, updates.problem = true, ""
	download_start(&updates.download, release.file, "update.tmp")
}

// Installs the update now, after downloading it if necessary.
updates_install :: proc() {
	release := updates_available()
	if release == nil { return }
	updates.install_now = updates.ready != release.version
	if updates.install_now { updates_fetch(); return }
	updates.ready = {}
	if !run_setup(minimized = false) { updates.problem = "The update could not be started." } // else it closes EQ
}

// Turning automatic updates off also drops one that is waiting.
updates_by_hand :: proc(by_hand: bool) {
	app.update_by_hand = by_hand
	if !by_hand { updates.next_check = 0; return }
	path, _ := session_path(READY_FILE)
	os.remove(path)
	updates.ready = {}
}

@(private="file")
releases_use :: proc(data: []byte) -> bool {
	arena: virtual.Arena
	releases, ok := remote.releases_parse(data, FILES, SETUP_NAME, virtual.arena_allocator(&arena))
	if !ok { virtual.arena_destroy(&arena); return false }
	virtual.arena_destroy(&updates.arena)
	updates.arena, updates.releases = arena, releases
	about_stale()
	return true
}

version_text :: proc(v: remote.Version) -> string { return fmt.tprintf("%d.%d.%d", v[0], v[1], v[2]) }

// One line on where things stand, "" when nothing is known.
updates_status :: proc() -> string {
	release := updates_available()
	switch {
	case updates.download.worker != nil && updates.for_setup: return fmt.tprintf("Downloading %s…", version_text(release.version))
	case updates.download.worker != nil: return "Looking for updates…"
	case updates.problem != "": return updates.problem
	case release != nil && updates.ready == release.version: return fmt.tprintf("%s installs when EQ starts next.", version_text(release.version))
	case release != nil: return fmt.tprintf("Version %s is available.", version_text(release.version))
	case updates.reached: return "EQ is up to date."
	}
	return ""
}
