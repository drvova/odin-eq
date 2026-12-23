package remote

import "core:math"
import "core:strconv"
import "core:strings"

// As much of HTTP as the phone page needs: requests without a body.

Http_Request :: struct { method, path, query, key: string } // all part of the data

Http_Status :: enum { Incomplete, Ok, Bad }

http_parse :: proc(data: []byte) -> (request: Http_Request, status: Http_Status) {
	head := string(data)
	end := strings.index(head, "\r\n\r\n")
	if end < 0 { return {}, .Incomplete }
	head = head[:end]
	line, _ := strings.split_lines_iterator(&head)
	first, second := strings.index_byte(line, ' '), strings.last_index_byte(line, ' ')
	if first <= 0 || second <= first + 1 || !strings.has_prefix(line[second + 1:], "HTTP/1.") { return {}, .Bad }
	request.method, request.path = line[:first], line[first + 1:second]
	if request.path[0] != '/' { return {}, .Bad }
	if mark := strings.index_byte(request.path, '?'); mark >= 0 { request.path, request.query = request.path[:mark], request.path[mark + 1:] }
	for header in strings.split_lines_iterator(&head) {
		colon := strings.index_byte(header, ':')
		if colon > 0 && strings.equal_fold(header[:colon], "X-Key") { request.key = strings.trim_space(header[colon + 1:]) }
	}
	return request, .Ok
}

// The value of `name` in "a=1&b=2". Nothing here needs escapes.
query_value :: proc(query, name: string) -> (value: string, ok: bool) {
	rest := query
	for pair in strings.split_iterator(&rest, "&") {
		equals := strings.index_byte(pair, '=')
		if equals >= 0 && pair[:equals] == name { return pair[equals + 1:], true }
	}
	return
}

query_number :: proc(query, name: string) -> (value: f64, ok: bool) {
	digits := query_value(query, name) or_return
	value = strconv.parse_f64(digits) or_return
	return value, !math.is_nan(value) && !math.is_inf(value)
}

// Takes the same time wherever the keys differ, so that it cannot be guessed piece by piece.
key_matches :: proc(given, key: string) -> bool {
	if len(given) != len(key) || key == "" { return false }
	different: u8
	for i in 0 ..< len(key) { different |= given[i] ~ key[i] }
	return different == 0
}
