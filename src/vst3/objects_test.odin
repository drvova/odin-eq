package vst3

import "base:runtime"
import "core:testing"

@(test)
layout_matches_the_sdk :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Class_Info), 116)
	testing.expect_value(t, size_of(Class_Info_2), 440)
	testing.expect_value(t, size_of(Bus_Info), 276)
	testing.expect_value(t, size_of(Process_Setup), 24)
	testing.expect_value(t, size_of(Bus_Buffers), 24)
	testing.expect_value(t, size_of(Process_Data), 80)
	testing.expect_value(t, size_of(Process_Context), 112)
}

@(test)
class_names_survive_text :: proc(t: ^testing.T) {
	id, ok := class_from_text(class_text(COMPONENT))
	testing.expect(t, ok && id == COMPONENT)
	for bad in ([]string{"", "12", "GG34567890123456789012345678901234"[:32]}) {
		_, ok = class_from_text(bad)
		testing.expect(t, !ok)
	}
}

@(test)
streams_read_what_was_written :: proc(t: ^testing.T) {
	context.allocator = runtime.default_context().allocator // plugins release without a context
	s := stream_make()
	defer s->release()
	data, back := [4]byte{1, 2, 3, 4}, [8]byte{}
	done: i32
	at: i64
	testing.expect(t, s->write(raw_data(data[:]), 4, &done) == OK && done == 4)
	testing.expect(t, s->seek(-3, 2, &at) == OK && at == 1)
	testing.expect(t, s->read(raw_data(back[:]), 8, &done) == OK && done == 3 && back[2] == 4)
	testing.expect(t, s->read(raw_data(back[:]), 8, &done) == OK && done == 0)
	testing.expect(t, s->seek(-1, 0, nil) == INVALID && s->seek(max(i64), 1, nil) == INVALID)
	testing.expect(t, s->write(raw_data(data[:]), -1, nil) == INVALID)
}

@(test)
messages_carry_attributes :: proc(t: ^testing.T) {
	iid := MESSAGE
	object: rawptr
	testing.expect(t, host.vtable.create_instance(&host, &iid, &iid, &object) == OK)
	Message_View :: struct { using vtable: ^struct {
		using _:        Unknown_VTable,
		get_id:         proc "system" (this: rawptr) -> cstring,
		set_id:         proc "system" (this: rawptr, id: cstring),
		get_attributes: proc "system" (this: rawptr) -> ^List,
	} }
	List :: struct { using vtable: ^struct {
		using _:    Unknown_VTable,
		set_int:    proc "system" (this: ^List, id: cstring, value: i64) -> Result,
		get_int:    proc "system" (this: ^List, id: cstring, value: ^i64) -> Result,
		_:          [2]rawptr,
		set_string: proc "system" (this: ^List, id: cstring, value: [^]u16) -> Result,
		get_string: proc "system" (this: ^List, id: cstring, value: [^]u16, size: u32) -> Result,
	} }
	m := (^Message_View)(object)
	defer m->release()
	m->set_id("hello")
	testing.expect(t, m->get_id() == "hello")
	list := m->get_attributes()
	number: i64
	testing.expect(t, list->get_int("n", &number) == FALSE)
	list->set_int("n", 5)
	list->set_int("n", 7)
	testing.expect(t, list->get_int("n", &number) == OK && number == 7)
	word, back := [4]u16{'a', 'b', 'c', 0}, [3]u16{9, 9, 9}
	list->set_string("n", raw_data(word[:])) // takes the place of the number
	testing.expect(t, list->get_int("n", &number) == FALSE)
	testing.expect(t, list->get_string("n", raw_data(back[:]), size_of(back)) == OK && back == {'a', 'b', 0})
}

@(test)
blocks_carry_the_last_value :: proc(t: ^testing.T) {
	c := new(Changes); defer free(c)
	c.vtable = &changes_vtable
	id, index := u32(5), i32(-1)
	queue := c.vtable.add(c, &id, &index)
	queue.vtable.add_point(queue, 0, 0.25, nil)
	queue.vtable.add_point(queue, 9, 0.5, nil)
	testing.expect(t, c.vtable.add(c, &id, &index) == queue && index == 0 && c.count == 1)
	offset: i32
	value: f64
	testing.expect(t, queue.vtable.get_point(queue, 0, &offset, &value) == OK && value == 0.5)
	for i in u32(100) ..< 400 { id = i; c.vtable.add(c, &id, &index) }
	testing.expect(t, int(c.count) == len(c.queues) && index == -1 && c.vtable.get(c, c.count) == nil)
}
