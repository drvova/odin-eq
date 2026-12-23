package vst3

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import win "core:sys/windows"

MAX_FRAMES :: 1024 // the most `run` accepts
@(private="file") MAX_LATENCY :: 1 << 17 // frames, a power of two
@(private="file") MAX_BUSES :: 16
@(private="file") MAX_CHANNELS :: 64 // of a bus
@(private="file") ERROR_BAD_EXE_FORMAT :: 193

// Allocate once and never move: the plugin keeps pointers into it.
Plugin :: struct {
	name, vendor: string, // owned
	latency:      int, // frames, valid after `prepare`
	failed:       bool, // it does not take the sample rate and lets sound pass
	restart:      bool, // the plugin asks for another `prepare`
	dirty:        bool, // its settings changed since they were last read

	module:       ^Module,
	component:    ^Component,
	processor:    ^Processor,
	controller:   ^Controller,
	combined:     bool, // component and controller are one object
	connections:  [2]^Connection, // of both halves, nil when not connected
	handler:      Handler,
	editor:       Editor,
	active, processing: bool,
	double:       bool, // it calculates in 64 bits

	on:           bool, // atomic
	to_plugin, from_plugin: Param_Ring,

	// Render thread while processing.
	changes_in, changes_out: Changes,
	buses:        [Direction][MAX_BUSES]Bus_Buffers,
	bus_count:    [Direction]i32,
	main:         [Direction][2]rawptr,
	spare:        [Direction][MAX_CHANNELS]rawptr, // the other buses: silence in, and what comes out is dropped
	samples:      [Direction][2][MAX_FRAMES]f64, // holds f32 when not `double`
	silence, waste: [MAX_FRAMES]f64,
	moment:       Process_Context,
	dry:          [MAX_LATENCY][2]f64, // a ring, to blend with sound that is `latency` late
	dry_at:       int,
	wet:          f64, // 0 to 1, on its way to `on`
	wet_step:     f64,
}

Class :: struct {
	id:           Uid,
	name, vendor: string,
}

// ---- Modules: the files that hold plugins ----

@(private)
Module :: struct {
	path:    string, // owned
	handle:  win.HMODULE,
	factory: ^Factory,
	users:   int,
}

@(private="file") modules: [dynamic]^Module

@(private="file")
module_open :: proc(path: string) -> (m: ^Module, error: string) {
	for known in modules { if strings.equal_fold(known.path, path) { known.users += 1; return known, "" } }
	file := path
	if os.is_dir(path) { file, _ = os.join_path({path, "Contents", "x86_64-win", filepath.base(path)}, context.temp_allocator) }
	if !os.exists(file) { return nil, "was not found" }
	handle := win.LoadLibraryExW(win.utf8_to_wstring(file), nil, {.LOAD_WITH_ALTERED_SEARCH_PATH})
	if handle == nil { return nil, "is no 64-bit plugin" if win.GetLastError() == ERROR_BAD_EXE_FORMAT else "could not be loaded" }
	init := (proc "system" () -> b8)(win.GetProcAddress(handle, "InitDll"))
	get_factory := (proc "system" () -> ^Factory)(win.GetProcAddress(handle, "GetPluginFactory"))
	if get_factory == nil { win.FreeLibrary(handle); return nil, "is no VST 3 plugin" }
	if init != nil && !init() { win.FreeLibrary(handle); return nil, "could not start" }
	factory := get_factory()
	if factory == nil { module_unload(handle); return nil, "could not start" }
	if newest := query(factory, PLUGIN_FACTORY_3, Factory); newest != nil {
		newest->set_host_context(&host)
		newest->release()
	}
	m = new(Module)
	m^ = {strings.clone(path), handle, factory, 1}
	append(&modules, m)
	return
}

@(private="file")
module_unload :: proc(handle: win.HMODULE) {
	exit := (proc "system" () -> b8)(win.GetProcAddress(handle, "ExitDll"))
	if exit != nil { exit() }
	win.FreeLibrary(handle)
}

@(private="file")
module_close :: proc(m: ^Module) {
	m.users -= 1
	if m.users > 0 { return }
	for known, i in modules { if known == m { unordered_remove(&modules, i); break } }
	m.factory->release()
	module_unload(m.handle)
	delete(m.path)
	free(m)
}

@(private="file")
fixed_text :: proc(buffer: []u8) -> string {
	end, found := slice.linear_search(buffer, 0)
	return strings.to_valid_utf8(string(buffer[:end if found else len(buffer)]), "?", context.temp_allocator) or_else ""
}

// The effects in a file, in the temporary allocator. Instruments, which take no sound, are left out.
classes :: proc(path: string) -> (found: []Class, error: string) {
	m: ^Module
	if m, error = module_open(path); error != "" { return }
	defer module_close(m)
	return module_classes(m), ""
}

@(private="file")
module_classes :: proc(m: ^Module) -> []Class {
	list := make([dynamic]Class, context.temp_allocator)
	detailed := query(m.factory, PLUGIN_FACTORY_2, Factory)
	defer drop(&detailed)
	for i in 0 ..< m.factory->count_classes() {
		info: Class_Info
		if m.factory->get_class_info(i, &info) != OK || fixed_text(info.category[:]) != "Audio Module Class" { continue }
		class := Class{info.cid, fixed_text(info.name[:]), ""}
		more: Class_Info_2
		if detailed != nil && detailed->get_class_info_2(i, &more) == OK {
			kinds := fixed_text(more.sub_categories[:])
			if strings.has_prefix(kinds, "Instrument") { continue }
			class.vendor = fixed_text(more.vendor[:])
		}
		append(&list, class)
	}
	return list[:]
}

// Names a class in settings files.
class_text :: proc(id: Uid) -> string {
	DIGITS := "0123456789ABCDEF"
	text := make([]byte, 32, context.temp_allocator)
	for b, i in id { text[2 * i], text[2 * i + 1] = DIGITS[b >> 4], DIGITS[b & 15] }
	return string(text)
}

class_from_text :: proc(text: string) -> (id: Uid, ok: bool) {
	if len(text) != 32 { return }
	for c, i in transmute([]byte)text {
		digit: u8
		switch c {
		case '0' ..= '9': digit = c - '0'
		case 'A' ..= 'F': digit = c - 'A' + 10
		case: return
		}
		id[i / 2] = id[i / 2] << 4 | digit
	}
	return id, true
}

// ---- Life ----

// Settings are both halves as `settings` gave them, or nil for a new plugin. Errors complete
// a sentence that starts with the plugin's name.
load :: proc(path: string, class: Uid, settings: [2][]byte = {}) -> (p: ^Plugin, error: string) {
	module: ^Module
	if module, error = module_open(path); error != "" { return }
	p = new(Plugin)
	p.module = module
	if error = start(p, class, settings); error != "" { unload(p); return nil, error }
	return
}

@(private="file")
start :: proc(p: ^Plugin, class: Uid, settings: [2][]byte) -> (error: string) {
	module := p.module
	known := false
	for c in module_classes(module) { if c.id == class { p.name, p.vendor, known = strings.clone(c.name), strings.clone(c.vendor), true } }
	if !known { return "is no longer in its file" }

	class, wanted := class, COMPONENT
	if module.factory->create_instance(&class, &wanted, (^rawptr)(&p.component)) != OK || p.component == nil { return "could not be created" }
	if p.component->initialize(&host) != OK { drop(&p.component); return "could not start" }
	p.processor = query(p.component, AUDIO_PROCESSOR, Processor)
	if p.processor == nil { return "does not process sound" }
	if error = arrange(p); error != "" { return }

	p.controller = query(p.component, EDIT_CONTROLLER, Controller)
	p.combined = p.controller != nil
	if !p.combined {
		id: Uid
		wanted = EDIT_CONTROLLER
		if p.component->get_controller_class_id(&id) == OK && module.factory->create_instance(&id, &wanted, (^rawptr)(&p.controller)) == OK && p.controller != nil {
			if p.controller->initialize(&host) != OK { drop(&p.controller) }
		}
	}
	if p.controller != nil {
		p.handler = {&handler_vtable, &handler_2_vtable, p}
		p.controller->set_component_handler(&p.handler)
	}
	if p.controller != nil && !p.combined {
		p.connections = {query(p.component, CONNECTION_POINT, Connection), query(p.controller, CONNECTION_POINT, Connection)}
		if p.connections[0] != nil && p.connections[1] != nil {
			p.connections[0]->connect(p.connections[1])
			p.connections[1]->connect(p.connections[0])
		}
	}

	if settings[0] != nil {
		stream := stream_make(settings[0])
		p.component->set_state(stream)
		stream->release()
	}
	if p.controller != nil {
		stream := stream_make(settings[0])
		if settings[0] == nil { p.component->get_state(stream); stream.at = 0 }
		p.controller->set_component_state(stream)
		stream->release()
		if settings[1] != nil {
			stream = stream_make(settings[1])
			p.controller->set_state(stream)
			stream->release()
		}
	}

	p.changes_in.vtable, p.changes_out.vtable = &changes_vtable, &changes_vtable
	p.double = p.processor->can_process_sample_size(1) == OK
	for direction in Direction {
		for &channel, side in p.main[direction] { channel = &p.samples[direction][side] }
		for &channel in p.spare[direction] { channel = &p.silence if direction == .Input else &p.waste }
	}
	p.on, p.wet = true, 1
	// Active from now on, so that changes in its window arrive also while EQ is stopped.
	prepare(p, 48_000)
	// Some take their settings only while they process, and until then would report others.
	if p.processing { process(p, 0) }
	p.dirty = settings[0] == nil
	return
}

unload :: proc(p: ^Plugin) {
	editor_close(p)
	if p.component != nil { rest(p) }
	if p.connections[0] != nil && p.connections[1] != nil {
		p.connections[0]->disconnect(p.connections[1])
		p.connections[1]->disconnect(p.connections[0])
	}
	drop(&p.connections[0])
	drop(&p.connections[1])
	if p.controller != nil {
		p.controller->set_component_handler(nil)
		if !p.combined { p.controller->terminate() }
		drop(&p.controller)
	}
	drop(&p.processor)
	if p.component != nil { p.component->terminate() }
	drop(&p.component)
	module_close(p.module)
	delete(p.name)
	delete(p.vendor)
	free(p)
}

// Stereo through the main buses. Others, such as side chains, stay off.
@(private="file")
arrange :: proc(p: ^Plugin) -> (error: string) {
	STEREO :: 0b11
	arrangements: [Direction][MAX_BUSES]u64
	for direction in Direction {
		count := p.component->get_bus_count(.Audio, direction)
		if count < 1 { return "takes no sound" if direction == .Input else "gives no sound" }
		if count > MAX_BUSES { return "has too many inputs or outputs" }
		p.bus_count[direction] = count
		for i in 1 ..< count { p.processor->get_bus_arrangement(direction, i, &arrangements[direction][i]) }
		arrangements[direction][0] = STEREO
	}
	p.processor->set_bus_arrangements(raw_data(arrangements[.Input][:]), p.bus_count[.Input], raw_data(arrangements[.Output][:]), p.bus_count[.Output])
	for direction in Direction {
		for i in 0 ..< p.bus_count[direction] {
			info: Bus_Info
			if p.component->get_bus_info(.Audio, direction, i, &info) != OK { return "does not describe its inputs and outputs" }
			if i == 0 && info.channels != 2 { return "does not work in stereo" }
			if info.channels > MAX_CHANNELS { return "has too many channels" }
			p.buses[direction][i] = {channels = info.channels, buffers = raw_data(p.main[direction][:]) if i == 0 else raw_data(p.spare[direction][:])}
			p.component->activate_bus(.Audio, direction, i, i == 0)
		}
	}
	return ""
}

// Before sound runs through it. Not while `run` can be called.
prepare :: proc(p: ^Plugin, rate: f64) {
	rest(p)
	REALTIME :: 0
	setup := Process_Setup{REALTIME, 1 if p.double else 0, MAX_FRAMES, rate}
	p.failed = p.processor->setup_processing(&setup) != OK || p.component->set_active(true) != OK
	p.active = !p.failed
	p.latency = 0
	p.dry, p.dry_at = {}, 0
	p.wet = 1 if sync.atomic_load(&p.on) else 0
	FADE_SECONDS :: 0.02
	p.wet_step = 1 / (FADE_SECONDS * rate)
	PLAYING, TEMPO, TIME_SIGNATURE, CONTINUOUS :: 1 << 1, 1 << 10, 1 << 13, 1 << 17
	p.moment = {state = PLAYING | TEMPO | TIME_SIGNATURE | CONTINUOUS, rate = rate, tempo = 120, beats = 4, beat_unit = 4}
	if p.active {
		p.processor->set_processing(true) // many do not implement it
		p.processing = true
		p.latency = int(p.processor->get_latency_samples())
		if p.latency >= MAX_LATENCY { p.failed, p.latency = true, 0 }
	}
	p.restart = false
}

@(private="file")
rest :: proc(p: ^Plugin) {
	if p.processing { p.processor->set_processing(false) }
	if p.active { p.component->set_active(false) }
	p.processing, p.active = false, false
}

set_on :: proc(p: ^Plugin, on: bool) { sync.atomic_store(&p.on, on) }

// Render thread. Turned off, a plugin goes on working unheard, so that nothing jumps.
run :: proc(p: ^Plugin, block: [][2]f64) {
	assert_contextless(len(block) <= MAX_FRAMES)
	if p.failed { return }
	for frame, i in block {
		p.dry[(p.dry_at + i) & (MAX_LATENCY - 1)] = frame
		for sample, side in frame {
			if p.double { p.samples[.Input][side][i] = sample } else { ([^]f32)(&p.samples[.Input][side])[i] = f32(sample) }
		}
	}
	works := process(p, len(block))
	target := 1.0 if works && sync.atomic_load(&p.on) else 0
	for &frame, i in block {
		p.wet = min(p.wet + p.wet_step, target) if p.wet < target else max(p.wet - p.wet_step, target)
		dry := p.dry[(p.dry_at + i - p.latency) & (MAX_LATENCY - 1)]
		for &sample, side in frame {
			wet := p.samples[.Output][side][i] if p.double else f64(([^]f32)(&p.samples[.Output][side])[i])
			sample = wet if p.wet == 1 else dry[side] if p.wet == 0 else wet * p.wet + dry[side] * (1 - p.wet)
		}
	}
	p.dry_at = (p.dry_at + len(block)) & (MAX_LATENCY - 1)
}

// Carries changed parameters both ways. Zero frames do only that.
@(private="file")
process :: proc(p: ^Plugin, frames: int) -> bool {
	p.changes_in.count, p.changes_out.count = 0, 0
	for {
		param := param_peek(&p.to_plugin) or_break
		queue, _ := changes_queue(&p.changes_in, param.id)
		if queue == nil { break } // the rest with the next block
		queue.param.value, queue.points = param.value, 1
		param_skip(&p.to_plugin)
	}
	p.silence = {} // a plugin may have written to it
	for direction in Direction { for &bus, i in p.buses[direction][:p.bus_count[direction]] { bus.silent = max(u64) if direction == .Input && i > 0 else 0 } }
	data := Process_Data{
		sample_size = 1 if p.double else 0, frames = i32(frames),
		input_count = p.bus_count[.Input], output_count = p.bus_count[.Output],
		inputs = raw_data(p.buses[.Input][:]), outputs = raw_data(p.buses[.Output][:]),
		input_changes = &p.changes_in, output_changes = &p.changes_out, process_context = &p.moment,
	}
	result := p.processor->process(&data)
	p.moment.project_samples += i64(frames)
	p.moment.continuous_samples += i64(frames)
	for q in p.changes_out.queues[:p.changes_out.count] { if q.points > 0 { param_push(&p.from_plugin, q.param) } }
	return result == OK
}

// Once a frame. `running` tells whether `run` is being called.
update :: proc(p: ^Plugin, running: bool) {
	if !running && p.processing {
		if _, waiting := param_peek(&p.to_plugin); waiting { process(p, 0) }
	}
	for {
		param := param_peek(&p.from_plugin) or_break
		param_skip(&p.from_plugin)
		if p.controller != nil { p.controller->set_param_normalized(param.id, param.value) }
	}
}

// Everything the user set in the plugin, for `load`, in the temporary allocator.
settings :: proc(p: ^Plugin) -> (halves: [2][]byte) {
	p.dirty = false
	stream := stream_make()
	if p.component->get_state(stream) == OK { halves[0] = slice.clone(stream.data[:], context.temp_allocator) }
	stream->release()
	if p.controller == nil { return }
	stream = stream_make()
	if p.controller->get_state(stream) == OK { halves[1] = slice.clone(stream.data[:], context.temp_allocator) }
	stream->release()
	return
}

// ---- What the plugin's window tells the host ----

@(private)
Handler :: struct {
	vtable:   ^Handler_VTable,
	vtable_2: ^Handler_2_VTable, // a second interface; `this` points here
	plugin:   ^Plugin,
}

@(private="file")
Handler_VTable :: struct {
	using _:           Unknown_VTable,
	begin_edit:        proc "system" (this: ^Handler, id: u32) -> Result,
	perform_edit:      proc "system" (this: ^Handler, id: u32, value: f64) -> Result,
	end_edit:          proc "system" (this: ^Handler, id: u32) -> Result,
	restart_component: proc "system" (this: ^Handler, flags: i32) -> Result,
}

@(private="file")
Handler_2_VTable :: struct {
	using _:             Unknown_VTable,
	set_dirty:           proc "system" (this: rawptr, state: b8) -> Result,
	request_open_editor: proc "system" (this: rawptr, name: cstring) -> Result,
	start_group_edit:    proc "system" (this: rawptr) -> Result,
	finish_group_edit:   proc "system" (this: rawptr) -> Result,
}

@(private="file")
handler_query :: proc "contextless" (h: ^Handler, iid: ^Uid, object: ^rawptr) -> Result {
	switch iid^ {
	case UNKNOWN, COMPONENT_HANDLER: object^ = h
	case COMPONENT_HANDLER_2:        object^ = &h.vtable_2
	case:                            object^ = nil; return NO_INTERFACE
	}
	return OK
}

@(private="file")
handler_vtable := Handler_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result { return handler_query((^Handler)(this), iid, object) },
	add_ref = uncounted, release = uncounted,
	begin_edit = proc "system" (_: ^Handler, _: u32) -> Result { return OK },
	perform_edit = proc "system" (this: ^Handler, id: u32, value: f64) -> Result {
		context = runtime.default_context()
		param_push(&this.plugin.to_plugin, {id, value})
		this.plugin.dirty = true
		return OK
	},
	end_edit = proc "system" (this: ^Handler, _: u32) -> Result { this.plugin.dirty = true; return OK },
	restart_component = proc "system" (this: ^Handler, flags: i32) -> Result {
		context = runtime.default_context()
		RELOAD, IO, LATENCY :: 1 << 0, 1 << 1, 1 << 3
		p := this.plugin
		p.dirty = true
		if flags & (RELOAD | IO) != 0 { p.restart = true }
		// Some tell this every time they start, and would never come to rest.
		if flags & LATENCY != 0 && p.active && int(p.processor->get_latency_samples()) != p.latency { p.restart = true }
		return OK
	},
}

@(private="file")
handler_2_vtable := Handler_2_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		return handler_query((^Handler)(uintptr(this) - offset_of(Handler, vtable_2)), iid, object)
	},
	add_ref = uncounted, release = uncounted,
	set_dirty = proc "system" (this: rawptr, _: b8) -> Result {
		(^Handler)(uintptr(this) - offset_of(Handler, vtable_2)).plugin.dirty = true
		return OK
	},
	request_open_editor = proc "system" (_: rawptr, _: cstring) -> Result { return NOT_IMPLEMENTED },
	start_group_edit = proc "system" (_: rawptr) -> Result { return OK },
	finish_group_edit = proc "system" (_: rawptr) -> Result { return OK },
}
