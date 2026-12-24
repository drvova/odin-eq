package remote

import "core:encoding/json"
import "core:strconv"
import "core:strings"

// Reads the list of releases that GitHub keeps for a program, with what is new in each.

Version :: [3]int

Release :: struct {
	version:      Version,
	date:         string, // like 2026-12-23
	notes:        []Note,
	file, sha256: string, // the address of the setup program and its checksum in hex; "" without a usable one
}

Note_Kind :: enum { Text, Heading, Item }
Note :: struct { kind: Note_Kind, text: string }

// Takes "1.2.3" and "v1.2.3".
version_parse :: proc(s: string) -> (version: Version, ok: bool) {
	parts := strings.split(strings.trim_prefix(s, "v"), ".", context.temp_allocator)
	if len(parts) != len(version) { return }
	for part, i in parts {
		for c in part { if c < '0' || c > '9' { return } }
		version[i] = strconv.parse_int(part, 10) or_return
	}
	return version, true
}

version_newer :: proc(a, b: Version) -> bool {
	for part, i in a { if part != b[i] { return part > b[i] } }
	return false
}

// The newest first. A setup program counts only if it is called `file_name`, lies under `folder`
// and has a checksum, so that no answer can make EQ run a file from elsewhere or a damaged one.
// The result, which is allocated in many pieces, is meant for an arena.
releases_parse :: proc(data: []byte, folder, file_name: string, allocator := context.allocator) -> (releases: []Release, ok: bool) {
	Asset :: struct { name, digest, browser_download_url: string }
	Entry :: struct {
		tag_name, body, published_at: string,
		draft, prerelease: bool,
		assets: []Asset,
	}
	entries: []Entry
	if json.unmarshal(data, &entries, allocator = allocator) != nil { return }
	list := make([dynamic]Release, allocator)
	for entry in entries {
		version := version_parse(entry.tag_name) or_continue
		if entry.draft || entry.prerelease { continue }
		release := Release{version = version, date = entry.published_at[:min(10, len(entry.published_at))], notes = notes_parse(entry.body, allocator)}
		for asset in entry.assets {
			sha256 := strings.trim_prefix(asset.digest, "sha256:")
			if asset.name == file_name && strings.has_prefix(asset.browser_download_url, folder) && sha256 != asset.digest && len(sha256) == 64 {
				release.file, release.sha256 = asset.browser_download_url, sha256
			}
		}
		at := len(list)
		for at > 0 && version_newer(version, list[at - 1].version) { at -= 1 }
		inject_at(&list, at, release)
	}
	return list[:], len(list) > 0
}

// Turns the Markdown of a release into plain lines. What only helps on the web page is left out:
// the hint that a setup file is gone, and everything from the download instructions on.
notes_parse :: proc(body: string, allocator := context.allocator) -> []Note {
	notes := make([dynamic]Note, allocator)
	rest := body
	for whole in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(whole)
		if strings.has_prefix(line, "Download `") { break }
		if line == "" || strings.has_prefix(line, "**The setup file of this version") { continue }
		note := Note{.Text, line}
		switch {
		case strings.has_prefix(line, "- "), strings.has_prefix(line, "* "): note = {.Item, line[2:]}
		case strings.has_prefix(line, "#"): note = {.Heading, strings.trim_left(line, "# ")}
		case len(line) > 4 && strings.has_prefix(line, "**") && strings.index(line[2:], "**") == len(line) - 4: note.kind = .Heading
		}
		note.text = without_markup(note.text, allocator)
		append(&notes, note)
	}
	return notes[:]
}

// Drops * and `, and keeps only the words of a [link](address).
@(private="file")
without_markup :: proc(s: string, allocator := context.allocator) -> string {
	plain := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '*', '`': continue
		case '[':
			middle := strings.index(s[i:], "](")
			if middle < 0 { break }
			end := strings.index_byte(s[i + middle:], ')')
			if end < 0 { break }
			strings.write_string(&plain, s[i + 1:i + middle])
			i += middle + end
			continue
		}
		strings.write_byte(&plain, s[i])
	}
	return strings.to_string(plain)
}
