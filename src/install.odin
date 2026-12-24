package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import win "core:sys/windows"

import "remote"

// Puts EQ on this computer for the current user and takes it off again. No administrator
// rights are needed. The windows for it are in wizard.odin.
//
// The setup program is this program built with INSTALLER on, which embeds the finished
// eq.exe. Removing is done by the installed eq.exe itself, started with UNINSTALL_FLAG.

INSTALLER :: #config(INSTALLER, false)
when INSTALLER {
	@(private="file") PROGRAM := #load("../build/eq.exe")
}

UNINSTALL_FLAG :: "--uninstall"
MINIMIZED_FLAG :: "--minimized"
UPDATE_FLAG    :: "--update" // the setup program updates without asking anything, then starts EQ

@(private="file") PROGRAM_FILE  :: "eq.exe"
@(private="file") UNINSTALL_KEY :: `Software\Microsoft\Windows\CurrentVersion\Uninstall\OdinEQ` // "Installed apps" in Windows
@(private="file") STARTUP_KEY   :: `Software\Microsoft\Windows\CurrentVersion\Run`

Install_Options :: struct { start_menu, desktop, startup: bool }

Installation :: struct {
	folder, version: string, // owned; "" when EQ is not installed
}

// One part of installing or removing. `run` returns what is wrong, or "" once it is done.
// It must be safe to repeat: it is called again for `patience` seconds before the user hears
// of the problem, because programs take a moment to close and virus scanners hold new files.
Step :: struct {
	label:    string,
	run:      proc() -> string,
	patience: f64,
}

@(rodata)
INSTALL_STEPS := []Step{
	{"Closing Odin EQ", close_running_app, 10},
	{"Copying the program", copy_program, 3},
	{"Creating shortcuts", create_shortcuts, 1},
	{"Registering with Windows", register, 1},
}

// The registration goes last, so that removing can be started again after a problem.
@(rodata)
REMOVE_STEPS := []Step{
	{"Closing Odin EQ", close_running_app, 10},
	{"Removing shortcuts", remove_shortcuts, 1},
	{"Removing settings", recycle_settings, 1},
	{"Removing the program", remove_program, 3},
	{"Finishing", unregister, 1},
}

// What the steps work on.
install: struct {
	folder:        string, // owned
	options:       Install_Options,
	previous:      Installation,
	drop_settings: bool, // while removing
	closing:       win.HANDLE, // the running copy that was asked to close
	leftover:      string, // owned; this program's own file, which only another process can delete
}

install_init :: proc() {
	folder, version := registry_text(UNINSTALL_KEY, "InstallLocation"), registry_text(UNINSTALL_KEY, "DisplayVersion")
	if folder != "" {
		set_string(&install.previous.folder, folder)
		set_string(&install.previous.version, version)
		set_string(&install.folder, folder)
		install.options = {os.exists(shortcut_path(win.FOLDERID_Programs)), os.exists(shortcut_path(win.FOLDERID_Desktop)), registry_text(STARTUP_KEY, WINDOW_TITLE) != ""}
	} else {
		set_string(&install.folder, join(known_folder(win.FOLDERID_LocalAppData), "Programs", WINDOW_TITLE))
		install.options = {start_menu = true}
	}
}

// EQ always gets a folder of its own inside the one the user picks.
install_choose_folder :: proc(chosen: string) {
	own := strings.has_suffix(strings.to_lower(chosen, context.temp_allocator), strings.to_lower(`\` + WINDOW_TITLE, context.temp_allocator))
	set_string(&install.folder, chosen if own || strings.equal_fold(chosen, install.previous.folder) else join(chosen, WINDOW_TITLE))
}

install_size_mb :: proc() -> f64 {
	when INSTALLER { return f64(len(PROGRAM)) / (1 << 20) } else { return 0 }
}

// Whether this program is the copy that the setup program put in place.
installed_copy :: proc() -> bool {
	folder := registry_text(UNINSTALL_KEY, "InstallLocation")
	return folder != "" && strings.equal_fold(join(folder, PROGRAM_FILE), os.get_executable_path(context.temp_allocator) or_else "")
}

launch_installed :: proc(minimized: bool) {
	win.ShellExecuteW(nil, "open", win.utf8_to_wstring(join(install.folder, PROGRAM_FILE)), MINIMIZED_FLAG if minimized else nil, win.utf8_to_wstring(install.folder), win.SW_SHOWNORMAL)
}

// The version from eq.rc.
program_version :: proc() -> string { return file_version(os.get_executable_path(context.temp_allocator) or_else "") }

// The same of another copy of this program.
file_version :: proc(file: string) -> string {
	path := win.utf8_to_wstring(file)
	size := win.GetFileVersionInfoSizeW(path, nil)
	if size == 0 { return "" }
	info := make([]byte, size, context.temp_allocator)
	value: [^]u16
	length: u32
	if !win.GetFileVersionInfoW(path, 0, size, raw_data(info)) ||
	   !win.VerQueryValueW(raw_data(info), `\StringFileInfo\040904b0\ProductVersion`, (^rawptr)(&value), &length) { return "" }
	return win.wstring_to_utf8(cstring16(value), -1, context.temp_allocator) or_else ""
}

// ---- Steps ----

// Asks EQ to close as its close button would, so it saves its settings and gives the
// Windows output back.
@(private="file")
close_running_app :: proc() -> string {
	if install.closing != nil && win.WaitForSingleObject(install.closing, 0) == win.WAIT_OBJECT_0 {
		win.CloseHandle(install.closing)
		install.closing = nil
	}
	if window := running_window(); window != nil {
		if install.closing == nil {
			id: u32
			win.GetWindowThreadProcessId(window, &id)
			install.closing = win.OpenProcess(win.SYNCHRONIZE, false, id)
		}
		win.PostMessageW(window, win.WM_CLOSE, 0, 0)
	}
	if install.closing == nil && !app_running() { return "" }
	return "Odin EQ is still open. Close it and any file window it shows, then try again."
}

@(private="file")
copy_program :: proc() -> string {
	when INSTALLER {
		path := join(install.folder, PROGRAM_FILE)
		if !os.exists(install.folder) && os.make_directory_all(install.folder) != nil {
			return "The folder could not be created. Go back and choose another one."
		}
		if !replace_file(path, PROGRAM) {
			os.remove(fmt.tprintf("%s.new", path))
			return "The program could not be written. Its file may be in use, the disk full or the folder protected."
		}
		// Moved to another folder: the old copy would never be updated or removed.
		if old := install.previous.folder; old != "" && !strings.equal_fold(old, install.folder) {
			os.remove(join(old, PROGRAM_FILE))
			win.RemoveDirectoryW(win.utf8_to_wstring(old)) // only if nothing else is in it
		}
	}
	return ""
}

@(private="file")
create_shortcuts :: proc() -> string {
	ok := set_shortcut(shortcut_path(win.FOLDERID_Programs), install.options.start_menu)
	ok &= set_shortcut(shortcut_path(win.FOLDERID_Desktop), install.options.desktop)
	if install.options.startup {
		ok &= registry_set(STARTUP_KEY, WINDOW_TITLE, fmt.tprintf(`"%s" %s`, join(install.folder, PROGRAM_FILE), MINIMIZED_FLAG))
	} else {
		ok &= registry_remove_value(STARTUP_KEY, WINDOW_TITLE)
	}
	return "" if ok else "The shortcuts could not be created."
}

@(private="file")
register :: proc() -> string {
	program := join(install.folder, PROGRAM_FILE)
	year, month, day := time.date(time.now())
	ok := registry_set(UNINSTALL_KEY, "DisplayName", WINDOW_TITLE)
	ok &= registry_set(UNINSTALL_KEY, "DisplayVersion", program_version())
	ok &= registry_set(UNINSTALL_KEY, "DisplayIcon", program)
	ok &= registry_set(UNINSTALL_KEY, "InstallDate", fmt.tprintf("%04d%02d%02d", year, int(month), day))
	ok &= registry_set(UNINSTALL_KEY, "UninstallString", fmt.tprintf(`"%s" %s`, program, UNINSTALL_FLAG))
	ok &= registry_set(UNINSTALL_KEY, "EstimatedSize", u32(install_size_mb() * 1024))
	ok &= registry_set(UNINSTALL_KEY, "NoModify", u32(1))
	ok &= registry_set(UNINSTALL_KEY, "NoRepair", u32(1))
	ok &= registry_set(UNINSTALL_KEY, "InstallLocation", install.folder)
	return "" if ok else "Windows did not accept the registration, so EQ would be missing from its list of installed apps."
}

@(private="file")
remove_shortcuts :: proc() -> string {
	install.options = {}
	return "" if create_shortcuts() == "" else "The shortcuts could not be removed."
}

// To the Recycle Bin, because the folder can hold presets that exist nowhere else.
@(private="file")
recycle_settings :: proc() -> string {
	folder := join(known_folder(win.FOLDERID_RoamingAppData), "OdinEQ")
	if !install.drop_settings { return "" }
	remote.key_delete(PHONE_KEY)
	if !os.exists(folder) { return "" }
	paths := win.utf8_to_utf16(strings.concatenate({folder, "\x00\x00"}, context.temp_allocator), context.temp_allocator) // a list, which ends with an empty path
	operation := win.SHFILEOPSTRUCTW{wFunc = win.FO_DELETE, pFrom = cstring16(raw_data(paths)), fFlags = win.FOF_ALLOWUNDO | win.FOF_NO_UI}
	if win.SHFileOperationW(&operation) != 0 || os.exists(folder) { return "Your settings could not be moved to the Recycle Bin." }
	return ""
}

// Deletes only what was installed, never the folder's other contents.
@(private="file")
remove_program :: proc() -> string {
	folder := install.previous.folder
	path := join(folder, PROGRAM_FILE)
	own := os.get_executable_path(context.temp_allocator) or_else ""
	win.SetCurrentDirectoryW(win.utf8_to_wstring(known_folder(win.FOLDERID_LocalAppData))) // it cannot be removed while in use
	if install.leftover == "" && strings.equal_fold(path, own) {
		// Windows lets a running program be moved, but not deleted.
		aside := join(os.get_env("TEMP", context.temp_allocator), fmt.tprintf("OdinEQ-removed-%d.exe", win.GetCurrentProcessId()))
		moved := bool(win.MoveFileExW(win.utf8_to_wstring(path), win.utf8_to_wstring(aside), 0)) // fails on another drive
		set_string(&install.leftover, aside if moved else path)
	} else if install.leftover == "" && os.exists(path) && os.remove(path) != nil {
		return "The program is in use and could not be removed."
	}
	win.RemoveDirectoryW(win.utf8_to_wstring(folder)) // only if nothing else is in it
	return ""
}

@(private="file")
unregister :: proc() -> string {
	status := RegDeleteTreeW(win.HKEY_CURRENT_USER, UNINSTALL_KEY)
	return "" if status == 0 || status == i32(win.ERROR_FILE_NOT_FOUND) else "Odin EQ could not be taken off the list of installed apps."
}

// Has a hidden command prompt delete this program's file once it has ended. Call last.
install_finish :: proc() {
	if install.leftover == "" { return }
	// As variables, so that no character in a path can be taken for a command.
	os.set_env("ODINEQ_FILE", install.leftover)
	os.set_env("ODINEQ_FOLDER", install.previous.folder)
	system := known_folder(win.FOLDERID_System)
	command := fmt.tprintf(`"%s\cmd.exe" /d /c for /l %%i in (1,1,30) do @if exist "%%ODINEQ_FILE%%" (ping -n 2 127.0.0.1 >nul & del /f /q "%%ODINEQ_FILE%%" & rmdir "%%ODINEQ_FOLDER%%")`, system)
	startup := win.STARTUPINFOW{cb = size_of(win.STARTUPINFOW)}
	process: win.PROCESS_INFORMATION
	if win.CreateProcessW(nil, win.utf8_to_wstring(command), nil, nil, false, win.CREATE_NO_WINDOW, nil, win.utf8_to_wstring(system), &startup, &process) {
		win.CloseHandle(process.hThread)
		win.CloseHandle(process.hProcess)
	}
}

// ---- Folders and shortcuts ----

@(private="file")
join :: proc(parts: ..string) -> string { return strings.join(parts, `\`, context.temp_allocator) }

@(private="file")
known_folder :: proc(id: win.GUID) -> string {
	id := id
	wide: win.LPWSTR
	defer win.CoTaskMemFree(rawptr(wide))
	if win.SHGetKnownFolderPath(&id, 0, nil, &wide) < 0 { return "" }
	return win.wstring_to_utf8(cstring16(wide), -1, context.temp_allocator) or_else ""
}

@(private="file")
shortcut_path :: proc(folder: win.GUID) -> string { return join(known_folder(folder), WINDOW_TITLE + ".lnk") }

// Creates or updates the shortcut at `path`, or removes it.
@(private="file")
set_shortcut :: proc(path: string, wanted: bool) -> bool {
	if !wanted { return !os.exists(path) || os.remove(path) == nil }
	class, link_id, file_id := CLSID_ShellLink, IID_IShellLinkW, IID_IPersistFile
	link: ^IShellLinkW
	if win.CoCreateInstance(&class, nil, win.CLSCTX_INPROC_SERVER, &link_id, (^rawptr)(&link)) < 0 { return false }
	defer link->Release()
	link->SetPath(win.utf8_to_wstring(join(install.folder, PROGRAM_FILE)))
	link->SetWorkingDirectory(win.utf8_to_wstring(install.folder))
	link->SetDescription("System-wide equalizer")
	file: ^IPersistFile
	if link->QueryInterface(&file_id, (^rawptr)(&file)) < 0 { return false }
	defer file->Release()
	return file->Save(win.utf8_to_wstring(path), true) >= 0
}

// ---- Registry, under the current user ----

registry_text :: proc(key, name: string) -> string {
	buffer: [1024]u16
	size := u32(size_of(buffer))
	if win.RegGetValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(key), win.utf8_to_wstring(name), win.RRF_RT_REG_SZ, nil, &buffer, &size) != 0 { return "" }
	return win.wstring_to_utf8(cstring16(raw_data(buffer[:])), -1, context.temp_allocator) or_else ""
}

registry_number :: proc(key, name: string) -> (value: u32, ok: bool) {
	size := u32(size_of(value))
	ok = win.RegGetValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(key), win.utf8_to_wstring(name), win.RRF_RT_REG_DWORD, nil, &value, &size) == 0
	return
}

@(private="file")
registry_set :: proc(key, name: string, value: union { string, u32 }) -> bool {
	status: win.LSTATUS
	switch v in value {
	case string:
		wide := slice.concatenate([][]u16{win.utf8_to_utf16(v, context.temp_allocator), {0}}, context.temp_allocator)
		status = win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(key), win.utf8_to_wstring(name), win.REG_SZ, raw_data(wide), u32(len(wide) * 2))
	case u32:
		number := v
		status = win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(key), win.utf8_to_wstring(name), win.REG_DWORD, &number, size_of(number))
	}
	return status == 0
}

@(private="file")
registry_remove_value :: proc(key, name: string) -> bool {
	status := RegDeleteKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(key), win.utf8_to_wstring(name))
	return status == 0 || status == i32(win.ERROR_FILE_NOT_FOUND)
}

// ---- Windows calls that Odin does not declare ----

foreign import advapi32 "system:Advapi32.lib"

@(private="file", default_calling_convention="system")
foreign advapi32 {
	RegDeleteTreeW     :: proc(key: win.HKEY, subkey: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteKeyValueW :: proc(key: win.HKEY, subkey, name: win.LPCWSTR) -> win.LSTATUS ---
}

@(private="file") CLSID_ShellLink  :: win.GUID{0x00021401, 0x0000, 0x0000, {0xC0, 0, 0, 0, 0, 0, 0, 0x46}}
@(private="file") IID_IShellLinkW  :: win.GUID{0x000214F9, 0x0000, 0x0000, {0xC0, 0, 0, 0, 0, 0, 0, 0x46}}
@(private="file") IID_IPersistFile :: win.GUID{0x0000010B, 0x0000, 0x0000, {0xC0, 0, 0, 0, 0, 0, 0, 0x46}}

// Methods that are not used are only placeholders: their order is what counts.
@(private="file")
IShellLinkW :: struct #raw_union {
	#subtype unknown: win.IUnknown,
	using vtable: ^struct {
		using _: win.IUnknown_VTable,
		GetPath, GetIDList, SetIDList, GetDescription: rawptr,
		SetDescription:      proc "system" (this: ^IShellLinkW, text: win.LPCWSTR) -> win.HRESULT,
		GetWorkingDirectory: rawptr,
		SetWorkingDirectory: proc "system" (this: ^IShellLinkW, path: win.LPCWSTR) -> win.HRESULT,
		GetArguments, SetArguments, GetHotkey, SetHotkey, GetShowCmd, SetShowCmd, GetIconLocation, SetIconLocation, SetRelativePath, Resolve: rawptr,
		SetPath:             proc "system" (this: ^IShellLinkW, path: win.LPCWSTR) -> win.HRESULT,
	},
}

@(private="file")
IPersistFile :: struct #raw_union {
	#subtype unknown: win.IUnknown,
	using vtable: ^struct {
		using _: win.IUnknown_VTable,
		GetClassID, IsDirty, Load: rawptr,
		Save: proc "system" (this: ^IPersistFile, path: win.LPCWSTR, remember: win.BOOL) -> win.HRESULT,
	},
}
