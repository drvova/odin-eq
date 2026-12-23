// Hosts VST 3 plugins: finds and loads them, runs stereo sound through them, and shows their
// windows. Everything except `run` belongs to the main thread, as the standard demands.
package vst3

// The binary interface, from Steinberg's pluginterfaces 3.8 for 64-bit Windows. The order of
// procedures and fields is fixed.

Result :: distinct i32
OK              : Result : 0
FALSE           : Result : 1
NO_INTERFACE    : Result : -0x7FFF_BFFE // E_NOINTERFACE
NOT_IMPLEMENTED : Result : -0x7FFF_BFFF // E_NOTIMPL
INVALID         : Result : -0x7FF8_FFA9 // E_INVALIDARG

Uid :: distinct [16]u8
Text :: [128]u16

// As the SDK's INLINE_UID lays them out on Windows, which is that of a GUID.
@(private)
uid :: proc "contextless" (a, b, c, d: u32) -> Uid {
	return {
		u8(a), u8(a >> 8), u8(a >> 16), u8(a >> 24), u8(b >> 16), u8(b >> 24), u8(b), u8(b >> 8),
		u8(c >> 24), u8(c >> 16), u8(c >> 8), u8(c), u8(d >> 24), u8(d >> 16), u8(d >> 8), u8(d),
	}
}

@(private) UNKNOWN            := uid(0x00000000, 0x00000000, 0xC0000000, 0x00000046)
@(private) PLUGIN_FACTORY_2   := uid(0x0007B650, 0xF24B4C0B, 0xA464EDB9, 0xF00B2ABB)
@(private) PLUGIN_FACTORY_3   := uid(0x4555A2AB, 0xC1234E57, 0x9B122910, 0x36878931)
@(private) COMPONENT          := uid(0xE831FF31, 0xF2D54301, 0x928EBBEE, 0x25697802)
@(private) AUDIO_PROCESSOR    := uid(0x42043F99, 0xB7DA453C, 0xA569E79D, 0x9AAEC33D)
@(private) EDIT_CONTROLLER    := uid(0xDCD7BBE3, 0x7742448D, 0xA874AACC, 0x979C759E)
@(private) CONNECTION_POINT   := uid(0x70A4156F, 0x6E6E4026, 0x989148BF, 0xAA60D8D1)
@(private) COMPONENT_HANDLER  := uid(0x93A0BEA3, 0x0BD045DB, 0x8E890B0C, 0xC1E46AC6)
@(private) COMPONENT_HANDLER_2 := uid(0xF040B4B3, 0xA36045EC, 0xABCDC045, 0xB4D5A2CC)
@(private) HOST_APPLICATION   := uid(0x58E595CC, 0xDB2D4969, 0x8B6AAF8C, 0x36A664E5)
@(private) MESSAGE            := uid(0x936F033B, 0xC6C047DB, 0xBB0882F8, 0x13C1E613)
@(private) ATTRIBUTE_LIST     := uid(0x1E5F0AEB, 0xCC7F4533, 0xA2544011, 0x38AD5EE4)
@(private) STREAM             := uid(0xC3BF6EA2, 0x30994752, 0x9B6BF990, 0x1EE33E9B)
@(private) PARAMETER_CHANGES  := uid(0xA4779663, 0x0BB64A56, 0xB44384A8, 0x466FEB9D)
@(private) PARAM_VALUE_QUEUE  := uid(0x01263A18, 0xED074F6F, 0x98C9D356, 0x4686F9BA)
@(private) PLUG_FRAME         := uid(0x367FAF01, 0xAFA94693, 0x8D4DA2A0, 0xED0882A3)
@(private) VIEW_SCALE         := uid(0x65ED9690, 0x8AC44525, 0x8AADEF7A, 0x72EA703F)

@(private)
Unknown_VTable :: struct {
	query_interface: proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result,
	add_ref:         proc "system" (this: rawptr) -> u32,
	release:         proc "system" (this: rawptr) -> u32,
}
@(private) Unknown :: struct { using vtable: ^Unknown_VTable }

@(private)
Class_Info_2 :: struct {
	cid:            Uid,
	cardinality:    i32,
	category:       [32]u8,
	name:           [64]u8,
	flags:          u32,
	sub_categories: [128]u8,
	vendor, version, sdk_version: [64]u8,
}

@(private)
Class_Info :: struct {
	cid:         Uid,
	cardinality: i32,
	category:    [32]u8,
	name:        [64]u8,
}

@(private)
Factory_VTable :: struct {
	using _:          Unknown_VTable,
	get_factory_info: rawptr,
	count_classes:    proc "system" (this: ^Factory) -> i32,
	get_class_info:   proc "system" (this: ^Factory, index: i32, info: ^Class_Info) -> Result,
	create_instance:  proc "system" (this: ^Factory, cid, iid: ^Uid, object: ^rawptr) -> Result,
	get_class_info_2: proc "system" (this: ^Factory, index: i32, info: ^Class_Info_2) -> Result, // IPluginFactory2
	get_class_info_unicode: rawptr, // IPluginFactory3, with the next
	set_host_context: proc "system" (this: ^Factory, host: rawptr) -> Result,
}
@(private) Factory :: struct { using vtable: ^Factory_VTable }

@(private) Media :: enum i32 { Audio, Event }
@(private) Direction :: enum i32 { Input, Output }

@(private)
Bus_Info :: struct {
	media:     Media,
	direction: Direction,
	channels:  i32,
	name:      Text,
	type:      i32,
	flags:     u32,
}

@(private)
Component_VTable :: struct {
	using _:                 Unknown_VTable,
	initialize:              proc "system" (this: ^Component, host: rawptr) -> Result,
	terminate:               proc "system" (this: ^Component) -> Result,
	get_controller_class_id: proc "system" (this: ^Component, cid: ^Uid) -> Result,
	set_io_mode:             proc "system" (this: ^Component, mode: i32) -> Result,
	get_bus_count:           proc "system" (this: ^Component, media: Media, direction: Direction) -> i32,
	get_bus_info:            proc "system" (this: ^Component, media: Media, direction: Direction, index: i32, info: ^Bus_Info) -> Result,
	get_routing_info:        rawptr,
	activate_bus:            proc "system" (this: ^Component, media: Media, direction: Direction, index: i32, state: b8) -> Result,
	set_active:              proc "system" (this: ^Component, state: b8) -> Result,
	set_state:               proc "system" (this: ^Component, stream: ^Stream) -> Result,
	get_state:               proc "system" (this: ^Component, stream: ^Stream) -> Result,
}
@(private) Component :: struct { using vtable: ^Component_VTable }

@(private)
Process_Setup :: struct {
	mode, sample_size, max_frames: i32,
	rate:                          f64,
}

@(private)
Bus_Buffers :: struct {
	channels: i32,
	silent:   u64, // one bit per channel
	buffers:  [^]rawptr, // of f32 or f64
}

@(private)
Process_Context :: struct {
	state:               u32,
	rate:                f64,
	project_samples:     i64,
	system_time:         i64,
	continuous_samples:  i64,
	project_quarters, bar_quarters, cycle_start, cycle_end: f64,
	tempo:               f64,
	beats, beat_unit:    i32,
	chord:               [4]u8,
	smpte_offset:        i32,
	frame_rate:          [2]u32,
	samples_to_clock:    i32,
}

@(private)
Process_Data :: struct {
	mode, sample_size, frames:         i32,
	input_count, output_count:         i32,
	inputs, outputs:                   [^]Bus_Buffers,
	input_changes, output_changes:     ^Changes,
	input_events, output_events:       rawptr,
	process_context:                   ^Process_Context,
}

@(private)
Processor_VTable :: struct {
	using _:                 Unknown_VTable,
	set_bus_arrangements:    proc "system" (this: ^Processor, inputs: [^]u64, input_count: i32, outputs: [^]u64, output_count: i32) -> Result,
	get_bus_arrangement:     proc "system" (this: ^Processor, direction: Direction, index: i32, arrangement: ^u64) -> Result,
	can_process_sample_size: proc "system" (this: ^Processor, size: i32) -> Result,
	get_latency_samples:     proc "system" (this: ^Processor) -> u32,
	setup_processing:        proc "system" (this: ^Processor, setup: ^Process_Setup) -> Result,
	set_processing:          proc "system" (this: ^Processor, state: b8) -> Result,
	process:                 proc "system" (this: ^Processor, data: ^Process_Data) -> Result,
	get_tail_samples:        proc "system" (this: ^Processor) -> u32,
}
@(private) Processor :: struct { using vtable: ^Processor_VTable }

@(private)
Controller_VTable :: struct {
	using _:               Unknown_VTable,
	initialize:            proc "system" (this: ^Controller, host: rawptr) -> Result,
	terminate:             proc "system" (this: ^Controller) -> Result,
	set_component_state:   proc "system" (this: ^Controller, stream: ^Stream) -> Result,
	set_state:             proc "system" (this: ^Controller, stream: ^Stream) -> Result,
	get_state:             proc "system" (this: ^Controller, stream: ^Stream) -> Result,
	get_parameter_count:   proc "system" (this: ^Controller) -> i32,
	get_parameter_info:    rawptr,
	get_string_by_value:   rawptr,
	get_value_by_string:   rawptr,
	normalized_to_plain:   rawptr,
	plain_to_normalized:   rawptr,
	get_param_normalized:  proc "system" (this: ^Controller, id: u32) -> f64,
	set_param_normalized:  proc "system" (this: ^Controller, id: u32, value: f64) -> Result,
	set_component_handler: proc "system" (this: ^Controller, handler: rawptr) -> Result,
	create_view:           proc "system" (this: ^Controller, name: cstring) -> ^View,
}
@(private) Controller :: struct { using vtable: ^Controller_VTable }

@(private)
Connection_VTable :: struct {
	using _:    Unknown_VTable,
	connect:    proc "system" (this, other: ^Connection) -> Result,
	disconnect: proc "system" (this, other: ^Connection) -> Result,
	notify:     proc "system" (this: ^Connection, message: rawptr) -> Result,
}
@(private) Connection :: struct { using vtable: ^Connection_VTable }

@(private) View_Rect :: struct { left, top, right, bottom: i32 }

@(private)
View_VTable :: struct {
	using _:               Unknown_VTable,
	is_type_supported:     proc "system" (this: ^View, type: cstring) -> Result,
	attached:              proc "system" (this: ^View, parent: rawptr, type: cstring) -> Result,
	removed:               proc "system" (this: ^View) -> Result,
	on_wheel:              rawptr,
	on_key_down:           rawptr,
	on_key_up:             rawptr,
	get_size:              proc "system" (this: ^View, size: ^View_Rect) -> Result,
	on_size:               proc "system" (this: ^View, size: ^View_Rect) -> Result,
	on_focus:              proc "system" (this: ^View, state: b8) -> Result,
	set_frame:             proc "system" (this: ^View, frame: rawptr) -> Result,
	can_resize:            proc "system" (this: ^View) -> Result,
	check_size_constraint: proc "system" (this: ^View, size: ^View_Rect) -> Result,
}
@(private) View :: struct { using vtable: ^View_VTable }

@(private)
View_Scale_VTable :: struct {
	using _:                  Unknown_VTable,
	set_content_scale_factor: proc "system" (this: ^View_Scale, factor: f32) -> Result,
}
@(private) View_Scale :: struct { using vtable: ^View_Scale_VTable }

// Asks an object for another of its interfaces. The caller releases it.
@(private)
query :: proc(object: ^$T, iid: Uid, $I: typeid) -> ^I {
	iid := iid
	found: rawptr
	if object == nil || object->query_interface(&iid, &found) != OK { return nil }
	return (^I)(found)
}

@(private)
drop :: proc(object: ^^$T) {
	if object^ != nil { object^->release() }
	object^ = nil
}
