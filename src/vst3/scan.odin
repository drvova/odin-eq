package vst3

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Found :: struct { name, path: string } // both owned

// Lists plugin files in the folders the standard names, without loading them, because a
// plugin that fails would take EQ with it.
scan :: proc() -> []Found {
	list: [dynamic]Found
	for place in ([2][2]string{{"CommonProgramFiles", "VST3"}, {"LOCALAPPDATA", "Programs\\Common\\VST3"}}) {
		root := os.get_env(place[0], context.temp_allocator)
		if root == "" { continue }
		folder, _ := os.join_path({root, place[1]}, context.temp_allocator)
		scan_folder(folder, &list, 0)
	}
	slice.sort_by(list[:], proc(a, b: Found) -> bool { return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator) })
	return list[:]
}

scan_delete :: proc(list: []Found) {
	for f in list { delete(f.name); delete(f.path) }
	delete(list)
}

@(private)
scan_folder :: proc(folder: string, list: ^[dynamic]Found, depth: int) {
	DEPTH :: 6 // links can lead in circles
	if depth > DEPTH { return }
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil { return }
	for entry in entries {
		if strings.equal_fold(filepath.ext(entry.name), ".vst3") {
			append(list, Found{strings.clone(entry.name[:len(entry.name) - len(".vst3")]), strings.clone(entry.fullpath)})
		} else if entry.type == .Directory {
			scan_folder(entry.fullpath, list, depth + 1) // of a vendor
		}
	}
}
