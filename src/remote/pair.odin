package remote

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:strconv"
import "core:strings"

// Pairing with a phone. The code on the screen is a secret that never crosses the network: the
// phone shows that it knows it by a signature, each side adds something random, and both work
// out the same key. Every later request is signed with that key and counted, so that whoever
// listens can neither learn it nor send a request again. assets/remote.html has the other half.

Pair_Key :: [32]byte

// The header is "id.session.count.signature", the last one in hexadecimal digits.
Signature :: struct {
	id, session: string, // part of the header
	count:       i64,
	sum:         Pair_Key,
}

sign :: proc(key: []byte, text: string) -> (sum: Pair_Key) {
	hmac.sum(.SHA256, sum[:], transmute([]byte)text, key)
	return
}

pair_key :: proc(code, id, salt: string) -> Pair_Key {
	return sign(transmute([]byte)code, fmt.tprintf("key %s %s", id, salt))
}

signature_parse :: proc(header: string) -> (s: Signature, ok: bool) {
	parts := strings.split_n(header, ".", 4, context.temp_allocator)
	if len(parts) != 4 { return }
	s.id, s.session = parts[0], parts[1]
	s.count = strconv.parse_i64_of_base(parts[2], 10) or_return
	return s, s.count > 0 && from_hex(s.sum[:], parts[3])
}

signature_fits :: proc(s: Signature, key: []byte, request: Http_Request) -> bool {
	sum := sign(key, fmt.tprintf("%s %s %s %d", request.method, request.target, s.session, s.count))
	given := s.sum
	return crypto.compare_constant_time(sum[:], given[:]) == 1
}

// Which counts were used. Requests overtake each other, so the last few are remembered singly.
Counted :: struct { floor: i64, recent: [32]i64 }

count_once :: proc(c: ^Counted, count: i64) -> bool {
	if count <= c.floor { return false }
	oldest := 0
	for used, i in c.recent {
		if used == count { return false }
		if used < c.recent[oldest] { oldest = i }
	}
	c.floor = max(c.floor, c.recent[oldest])
	c.recent[oldest] = count
	return true
}

count_highest :: proc(c: Counted) -> (highest: i64) {
	for used in c.recent { highest = max(highest, used) }
	return
}

to_hex :: proc(data: []byte, allocator := context.temp_allocator) -> string { return string(hex.encode(data, allocator)) }

from_hex :: proc(into: []byte, digits: string) -> bool {
	if len(digits) != 2 * len(into) { return false }
	data, err := hex.decode(transmute([]byte)digits, context.temp_allocator)
	if err != nil { return false }
	copy(into, data)
	return true
}
