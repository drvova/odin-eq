package vst3

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"

// The objects a plugin receives from its host. Plugins may keep streams and messages, so
// those count references; the others live as long as the plugin itself.

@(private)
uncounted :: proc "system" (_: rawptr) -> u32 { return 1 }

// ---- Host application ----

@(private)
Host_VTable :: struct {
	using _:         Unknown_VTable,
	get_name:        proc "system" (this: rawptr, name: ^Text) -> Result,
	create_instance: proc "system" (this: rawptr, cid, iid: ^Uid, object: ^rawptr) -> Result,
}

@(private)
host := struct { vtable: ^Host_VTable }{&host_vtable}

@(private="file")
host_vtable := Host_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = this if iid^ == UNKNOWN || iid^ == HOST_APPLICATION else nil
		return OK if object^ != nil else NO_INTERFACE
	},
	add_ref = uncounted, release = uncounted,
	get_name = proc "system" (_: rawptr, name: ^Text) -> Result {
		name^ = {}
		for c, i in ([?]u16{'O', 'd', 'i', 'n', ' ', 'E', 'Q'}) { name[i] = c }
		return OK
	},
	create_instance = proc "system" (_: rawptr, cid, iid: ^Uid, object: ^rawptr) -> Result {
		context = runtime.default_context()
		object^ = nil
		switch {
		case cid^ == MESSAGE && iid^ == MESSAGE:               object^ = message_make()
		case cid^ == ATTRIBUTE_LIST && iid^ == ATTRIBUTE_LIST: object^ = attributes_make()
		case: return NO_INTERFACE
		}
		return OK
	},
}

// ---- Messages between the two halves of a plugin ----

@(private="file") Attribute :: union { i64, f64, []byte } // text is UTF-16 with its zero

@(private="file")
Attributes :: struct {
	vtable: ^Attributes_VTable,
	refs:   i32, // atomic
	values: map[string]Attribute, // both owned
}

@(private="file")
Attributes_VTable :: struct {
	using _:    Unknown_VTable,
	set_int:    proc "system" (this: ^Attributes, id: cstring, value: i64) -> Result,
	get_int:    proc "system" (this: ^Attributes, id: cstring, value: ^i64) -> Result,
	set_float:  proc "system" (this: ^Attributes, id: cstring, value: f64) -> Result,
	get_float:  proc "system" (this: ^Attributes, id: cstring, value: ^f64) -> Result,
	set_string: proc "system" (this: ^Attributes, id: cstring, value: [^]u16) -> Result,
	get_string: proc "system" (this: ^Attributes, id: cstring, value: [^]u16, size: u32) -> Result,
	set_binary: proc "system" (this: ^Attributes, id: cstring, data: [^]byte, size: u32) -> Result,
	get_binary: proc "system" (this: ^Attributes, id: cstring, data: ^[^]byte, size: ^u32) -> Result,
}

@(private="file")
attributes_make :: proc() -> ^Attributes {
	a := new(Attributes)
	a.vtable, a.refs = &attributes_vtable, 1
	return a
}

@(private="file")
attributes_release :: proc(a: ^Attributes) -> u32 {
	left := sync.atomic_sub(&a.refs, 1) - 1
	if left > 0 { return u32(left) }
	for id, value in a.values {
		if data, is_data := value.([]byte); is_data { delete(data) }
		delete(id)
	}
	delete(a.values)
	free(a)
	return 0
}

@(private="file")
attribute_set :: proc(a: ^Attributes, id: cstring, value: Attribute) -> Result {
	if id == nil { return INVALID }
	if old, known := &a.values[string(id)]; known {
		if data, is_data := old.([]byte); is_data { delete(data) }
		old^ = value
	} else {
		a.values[strings.clone_from_cstring(id)] = value
	}
	return OK
}

@(private="file")
attribute_get :: proc(a: ^Attributes, id: cstring, $T: typeid) -> (value: T, ok: bool) {
	if id == nil { return }
	return a.values[string(id)].(T)
}

@(private="file")
copied :: proc(data: [^]byte, size: int) -> []byte {
	copy_of := make([]byte, size)
	copy(copy_of, data[:size])
	return copy_of
}

@(private="file")
attributes_vtable := Attributes_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = nil
		if iid^ != UNKNOWN && iid^ != ATTRIBUTE_LIST { return NO_INTERFACE }
		sync.atomic_add(&(^Attributes)(this).refs, 1)
		object^ = this
		return OK
	},
	add_ref = proc "system" (this: rawptr) -> u32 { return u32(sync.atomic_add(&(^Attributes)(this).refs, 1) + 1) },
	release = proc "system" (this: rawptr) -> u32 { context = runtime.default_context(); return attributes_release((^Attributes)(this)) },
	set_int = proc "system" (this: ^Attributes, id: cstring, value: i64) -> Result { context = runtime.default_context(); return attribute_set(this, id, value) },
	get_int = proc "system" (this: ^Attributes, id: cstring, value: ^i64) -> Result {
		context = runtime.default_context()
		found, ok := attribute_get(this, id, i64)
		if ok { value^ = found }
		return OK if ok else FALSE
	},
	set_float = proc "system" (this: ^Attributes, id: cstring, value: f64) -> Result { context = runtime.default_context(); return attribute_set(this, id, value) },
	get_float = proc "system" (this: ^Attributes, id: cstring, value: ^f64) -> Result {
		context = runtime.default_context()
		found, ok := attribute_get(this, id, f64)
		if ok { value^ = found }
		return OK if ok else FALSE
	},
	set_string = proc "system" (this: ^Attributes, id: cstring, value: [^]u16) -> Result {
		context = runtime.default_context()
		if value == nil { return INVALID }
		length := 0
		for value[length] != 0 { length += 1 }
		return attribute_set(this, id, copied(([^]byte)(value), (length + 1) * size_of(u16)))
	},
	get_string = proc "system" (this: ^Attributes, id: cstring, value: [^]u16, size: u32) -> Result {
		context = runtime.default_context()
		found, ok := attribute_get(this, id, []byte)
		if !ok || value == nil || size < size_of(u16) { return FALSE }
		units := min(len(found), int(size)) / size_of(u16)
		copy(([^]byte)(value)[:units * size_of(u16)], found)
		if units > 0 { value[units - 1] = 0 }
		return OK
	},
	set_binary = proc "system" (this: ^Attributes, id: cstring, data: [^]byte, size: u32) -> Result {
		context = runtime.default_context()
		if data == nil && size > 0 { return INVALID }
		return attribute_set(this, id, copied(data, int(size)))
	},
	get_binary = proc "system" (this: ^Attributes, id: cstring, data: ^[^]byte, size: ^u32) -> Result {
		context = runtime.default_context()
		found, ok := attribute_get(this, id, []byte)
		if !ok { size^ = 0; return FALSE }
		data^, size^ = raw_data(found), u32(len(found))
		return OK
	},
}

@(private="file")
Message :: struct {
	vtable:     ^Message_VTable,
	refs:       i32, // atomic
	id:         cstring, // owned
	attributes: ^Attributes,
}

@(private="file")
Message_VTable :: struct {
	using _:        Unknown_VTable,
	get_id:         proc "system" (this: ^Message) -> cstring,
	set_id:         proc "system" (this: ^Message, id: cstring),
	get_attributes: proc "system" (this: ^Message) -> ^Attributes,
}

@(private="file")
message_make :: proc() -> ^Message {
	m := new(Message)
	m.vtable, m.refs, m.attributes = &message_vtable, 1, attributes_make()
	return m
}

@(private="file")
message_vtable := Message_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = nil
		if iid^ != UNKNOWN && iid^ != MESSAGE { return NO_INTERFACE }
		sync.atomic_add(&(^Message)(this).refs, 1)
		object^ = this
		return OK
	},
	add_ref = proc "system" (this: rawptr) -> u32 { return u32(sync.atomic_add(&(^Message)(this).refs, 1) + 1) },
	release = proc "system" (this: rawptr) -> u32 {
		context = runtime.default_context()
		m := (^Message)(this)
		left := sync.atomic_sub(&m.refs, 1) - 1
		if left > 0 { return u32(left) }
		attributes_release(m.attributes)
		delete(m.id)
		free(m)
		return 0
	},
	get_id = proc "system" (this: ^Message) -> cstring { return this.id },
	set_id = proc "system" (this: ^Message, id: cstring) {
		context = runtime.default_context()
		old := this.id
		this.id = strings.clone_to_cstring(string(id)) if id != nil else nil
		delete(old)
	},
	get_attributes = proc "system" (this: ^Message) -> ^Attributes { return this.attributes },
}

// ---- Streams, which carry a plugin's settings ----

@(private)
Stream :: struct {
	using vtable: ^Stream_VTable,
	refs:         i32, // atomic
	at:           int,
	data:         [dynamic]byte,
}

@(private)
Stream_VTable :: struct {
	using _: Unknown_VTable,
	read:    proc "system" (this: ^Stream, buffer: [^]byte, size: i32, done: ^i32) -> Result,
	write:   proc "system" (this: ^Stream, buffer: [^]byte, size: i32, done: ^i32) -> Result,
	seek:    proc "system" (this: ^Stream, to: i64, mode: i32, result: ^i64) -> Result,
	tell:    proc "system" (this: ^Stream, at: ^i64) -> Result,
}

@(private="file") STREAM_LIMIT :: 256 << 20 // a fault in a plugin must not fill the memory

// Starts with a copy of `data`. The caller releases it.
@(private)
stream_make :: proc(data: []byte = nil) -> ^Stream {
	s := new(Stream)
	s.vtable, s.refs = &stream_vtable, 1
	append(&s.data, ..data)
	return s
}

@(private="file")
stream_vtable := Stream_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = nil
		if iid^ != UNKNOWN && iid^ != STREAM { return NO_INTERFACE }
		sync.atomic_add(&(^Stream)(this).refs, 1)
		object^ = this
		return OK
	},
	add_ref = proc "system" (this: rawptr) -> u32 { return u32(sync.atomic_add(&(^Stream)(this).refs, 1) + 1) },
	release = proc "system" (this: rawptr) -> u32 {
		context = runtime.default_context()
		s := (^Stream)(this)
		left := sync.atomic_sub(&s.refs, 1) - 1
		if left > 0 { return u32(left) }
		delete(s.data)
		free(s)
		return 0
	},
	read = proc "system" (this: ^Stream, buffer: [^]byte, size: i32, done: ^i32) -> Result {
		context = runtime.default_context()
		count := 0
		if size > 0 && this.at < len(this.data) { count = copy(buffer[:size], this.data[this.at:]) }
		this.at += count
		if done != nil { done^ = i32(count) }
		return OK if count == int(size) || done != nil else FALSE
	},
	write = proc "system" (this: ^Stream, buffer: [^]byte, size: i32, done: ^i32) -> Result {
		context = runtime.default_context()
		if done != nil { done^ = 0 }
		end := this.at + int(max(size, 0))
		if size < 0 || end > STREAM_LIMIT { return INVALID }
		if end > len(this.data) && resize(&this.data, end) != nil { return FALSE }
		copy(this.data[this.at:end], buffer[:size])
		this.at = end
		if done != nil { done^ = size }
		return OK
	},
	seek = proc "system" (this: ^Stream, to: i64, mode: i32, result: ^i64) -> Result {
		at: i64
		switch mode {
		case 0: at = to
		case 1: at = intrinsics.saturating_add(i64(this.at), to)
		case 2: at = intrinsics.saturating_add(i64(len(this.data)), to)
		case:   return INVALID
		}
		if at < 0 || at > STREAM_LIMIT { return INVALID }
		this.at = int(at)
		if result != nil { result^ = at }
		return OK
	},
	tell = proc "system" (this: ^Stream, at: ^i64) -> Result { at^ = i64(this.at); return OK },
}

// ---- Parameters ----

@(private) Param :: struct { id: u32, value: f64 }

// From one thread to one other. When it is full, the newest is lost.
@(private)
Param_Ring :: struct {
	items:       [4096]Param,
	read, write: u32, // atomic, counting up
}

@(private)
param_push :: proc(r: ^Param_Ring, p: Param) {
	write := sync.atomic_load(&r.write)
	if write - sync.atomic_load(&r.read) == len(r.items) { return }
	r.items[write % len(r.items)] = p
	sync.atomic_store(&r.write, write + 1)
}

@(private)
param_peek :: proc(r: ^Param_Ring) -> (p: Param, ok: bool) {
	read := sync.atomic_load(&r.read)
	if read == sync.atomic_load(&r.write) { return }
	return r.items[read % len(r.items)], true
}

@(private)
param_skip :: proc(r: ^Param_Ring) { sync.atomic_add(&r.read, 1) }

// What changes within one block. The last value of each parameter is enough: a block
// lasts a few milliseconds.
@(private)
Changes :: struct {
	vtable: ^Changes_VTable,
	count:  i32,
	queues: [128]Queue,
}

@(private)
Queue :: struct {
	vtable: ^Queue_VTable,
	param:  Param,
	points: i32, // 0 or 1
}

@(private)
Changes_VTable :: struct {
	using _: Unknown_VTable,
	count:   proc "system" (this: ^Changes) -> i32,
	get:     proc "system" (this: ^Changes, index: i32) -> ^Queue,
	add:     proc "system" (this: ^Changes, id: ^u32, index: ^i32) -> ^Queue,
}

@(private)
Queue_VTable :: struct {
	using _:         Unknown_VTable,
	get_id:          proc "system" (this: ^Queue) -> u32,
	get_point_count: proc "system" (this: ^Queue) -> i32,
	get_point:       proc "system" (this: ^Queue, index: i32, offset: ^i32, value: ^f64) -> Result,
	add_point:       proc "system" (this: ^Queue, offset: i32, value: f64, index: ^i32) -> Result,
}

// The queue for a parameter, a new one if it has none yet; nil when there is no more room.
@(private)
changes_queue :: proc "contextless" (c: ^Changes, id: u32) -> (queue: ^Queue, index: i32) {
	for &q, i in c.queues[:c.count] { if q.param.id == id { return &q, i32(i) } }
	if int(c.count) == len(c.queues) { return nil, -1 }
	queue, index = &c.queues[c.count], c.count
	queue^ = {vtable = &queue_vtable, param = {id = id}}
	c.count += 1
	return
}

@(private)
changes_vtable := Changes_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = this if iid^ == UNKNOWN || iid^ == PARAMETER_CHANGES else nil
		return OK if object^ != nil else NO_INTERFACE
	},
	add_ref = uncounted, release = uncounted,
	count = proc "system" (this: ^Changes) -> i32 { return this.count },
	get = proc "system" (this: ^Changes, index: i32) -> ^Queue { return &this.queues[index] if index >= 0 && index < this.count else nil },
	add = proc "system" (this: ^Changes, id: ^u32, index: ^i32) -> ^Queue {
		queue, at := changes_queue(this, id^)
		if index != nil { index^ = at }
		return queue
	},
}

@(private="file")
queue_vtable := Queue_VTable{
	query_interface = proc "system" (this: rawptr, iid: ^Uid, object: ^rawptr) -> Result {
		object^ = this if iid^ == UNKNOWN || iid^ == PARAM_VALUE_QUEUE else nil
		return OK if object^ != nil else NO_INTERFACE
	},
	add_ref = uncounted, release = uncounted,
	get_id = proc "system" (this: ^Queue) -> u32 { return this.param.id },
	get_point_count = proc "system" (this: ^Queue) -> i32 { return this.points },
	get_point = proc "system" (this: ^Queue, index: i32, offset: ^i32, value: ^f64) -> Result {
		if index < 0 || index >= this.points { return FALSE }
		offset^, value^ = 0, this.param.value
		return OK
	},
	add_point = proc "system" (this: ^Queue, _: i32, value: f64, index: ^i32) -> Result {
		this.param.value, this.points = value, 1
		if index != nil { index^ = 0 }
		return OK
	},
}
