package remote

import "core:math/rand"
import "core:strings"
import "core:testing"

@(test)
midi_controls_are_told_apart :: proc(t: ^testing.T) {
	control, value, ok := midi_decode(0x64_07_B2) // controller 7 on channel 3
	testing.expect(t, ok && control == {.Controller, 2, 7} && value == 100)
	control, value, ok = midi_decode(0x00_3C_90) // note on without velocity means off
	testing.expect(t, ok && control == {.Note, 0, 60} && value == 0)
	for other in ([]u32{0xF8, 0xFE, 0x40_00_E0, 0x05_C0}) {
		_, _, ok = midi_decode(other)
		testing.expectf(t, !ok, "%x", other)
	}
}

@(test)
buttons_act_once_per_press :: proc(t: ^testing.T) {
	testing.expect(t, midi_pressed(.Controller, 0, 127) && !midi_pressed(.Controller, 127, 0) && !midi_pressed(.Controller, 127, 127))
	testing.expect(t, midi_pressed(.Note, 0, 5) && !midi_pressed(.Controller, 0, 5))
}

@(test)
knob_never_makes_the_volume_jump :: proc(t: ^testing.T) {
	p: Pickup
	volume := -30.0 // the middle, 63.5
	moved: bool
	volume, moved = pickup_move(&p, 127, volume)
	testing.expect(t, !moved && volume == -30)
	volume, moved = pickup_move(&p, 90, volume)
	testing.expect(t, !moved && volume == -30)
	volume, moved = pickup_move(&p, 62, volume) // past it
	testing.expect(t, moved && abs(volume + 30) < 1)
	volume, moved = pickup_move(&p, 80, volume)
	testing.expect(t, moved && volume == knob_volume(80))
	volume = -50 // changed in the window
	volume, moved = pickup_move(&p, 81, volume)
	testing.expect(t, !moved && volume == -50)
	testing.expect(t, knob_volume(127) == 0 && knob_volume(0) == -80)
}

@(test)
osc_values_are_read :: proc(t: ^testing.T) {
	m: [4]Osc_Message
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/volume\x00\x00,f\x00\x00\xC1\x40\x00\x00"), m[:]), 1)
	testing.expect(t, m[0] == {"/eq/volume", -12, true})
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/mute\x00\x00\x00\x00,\x00\x00\x00"), m[:]), 1)
	testing.expect(t, m[0] == {"/eq/mute", 0, false})
	bundle := "#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x10/eq/dim\x00,i\x00\x00\x00\x00\x00\x01\x00\x00\x00\x0C/eq/a\x00\x00\x00,T\x00\x00"
	testing.expect_value(t, osc_parse(transmute([]byte)bundle, m[:]), 2)
	testing.expect(t, m[0] == {"/eq/dim", 1, true} && m[1] == {"/eq/a", 1, true})
	// Not a number must not reach the volume.
	testing.expect_value(t, osc_parse(transmute([]byte)string("/eq/volume\x00\x00,f\x00\x00\x7F\xC0\x00\x00"), m[:]), 1)
	testing.expect(t, !m[0].has_value)
}

// Out of bounds access would stop the test.
@(test)
osc_survives_broken_packets :: proc(t: ^testing.T) {
	m: [8]Osc_Message
	whole := "#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x10/eq/dim\x00,i\x00\x00\x00\x00\x00\x01\x00\x00\x00\x14#bundle\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00"
	packet := make([]byte, len(whole)); defer delete(packet)
	for _ in 0 ..< 200_000 {
		copy(packet, whole)
		for _ in 0 ..< rand.int_max(4) { packet[rand.int_max(len(packet))] = byte(rand.int_max(256)) }
		count := osc_parse(packet[:rand.int_max(len(packet) + 1)], m[:])
		testing.expect(t, count <= len(m))
	}
}

@(test)
http_requests_are_read :: proc(t: ^testing.T) {
	whole := "POST /do?action=volume&db=-12.5 HTTP/1.1\r\nHost: x\r\nx-key: ABC\r\n\r\n"
	r, status := http_parse(transmute([]byte)whole)
	testing.expect(t, status == .Ok && r == {"POST", "/do?action=volume&db=-12.5", "/do", "action=volume&db=-12.5", "ABC"})
	db, ok := query_number(r.query, "db")
	testing.expect(t, ok && db == -12.5)
	for bad in ([]string{"a=nan", "a=inf", "a=", "b=1", ""}) {
		_, ok = query_number(bad, "a")
		testing.expect(t, !ok, bad)
	}
	for i in 0 ..< len(whole) {
		_, status = http_parse(transmute([]byte)whole[:i])
		testing.expect_value(t, status, Http_Status.Incomplete)
	}
}

@(test)
http_survives_broken_requests :: proc(t: ^testing.T) {
	odd := " \r\n:?/=&AH1\x00"
	whole := "GET /state?a=1 HTTP/1.1\r\nX-Key: A\r\n:\r\nb\r\n\r\n"
	data := make([]byte, len(whole)); defer delete(data)
	for _ in 0 ..< 200_000 {
		copy(data, whole)
		for _ in 0 ..< rand.int_max(5) { data[rand.int_max(len(data))] = odd[rand.int_max(len(odd))] }
		r, status := http_parse(data)
		if status == .Ok { query_number(r.query, "a") }
	}
}

@(test)
qr_takes_what_fits :: proc(t: ^testing.T) {
	_, ok := qr_encode("http://255.255.255.255:65535/#ABCDEFGHIJKLMNOP")
	testing.expect(t, ok)
	long: [QR_TEXT + 1]byte
	_, ok = qr_encode(string(long[:]))
	testing.expect(t, !ok)
	_, ok = qr_encode(string(long[:QR_TEXT]))
	testing.expect(t, ok)
}

@(test)
a_certificate_belongs_to_one_address_and_key :: proc(t: ^testing.T) {
	KEY :: "OdinEQ.Test"
	defer key_delete(KEY)
	der, ok := certificate_make(KEY, {192, 168, 1, 20})
	defer delete(der)
	testing.expect(t, ok)
	testing.expect(t, certificate_fits(der, {192, 168, 1, 20}) && !certificate_fits(der, {192, 168, 1, 21}) && !certificate_fits(der[:len(der) / 2], {192, 168, 1, 20}))
	server: Tls_Server
	server, ok = tls_open(der, KEY)
	testing.expect(t, ok)
	tls_close(&server)
	key_delete(KEY)
	_, ok = tls_open(der, KEY)
	testing.expect(t, !ok)
}

@(test)
only_the_right_key_signs_a_request :: proc(t: ^testing.T) {
	key := pair_key("CODE", "phone", "salt")
	testing.expect(t, key != pair_key("CODE", "phone", "other") && key != pair_key("CODF", "phone", "salt") && key != pair_key("CODE", "other", "salt"))
	request := Http_Request{method = "POST", target = "/do?action=mute"}
	sum := sign(key[:], "POST /do?action=mute abc 7")
	s, ok := signature_parse(strings.concatenate({"phone.abc.7.", to_hex(sum[:])}, context.temp_allocator))
	testing.expect(t, ok && s.id == "phone" && s.session == "abc" && s.count == 7 && signature_fits(s, key[:], request))
	changed := s
	changed.count = 8
	testing.expect(t, !signature_fits(changed, key[:], request))
	changed = s
	changed.session = "abd"
	testing.expect(t, !signature_fits(changed, key[:], request))
	testing.expect(t, !signature_fits(s, key[:], {method = "POST", target = "/do?action=power"}))
	other := pair_key("CODE", "phone", "other")
	testing.expect(t, !signature_fits(s, other[:], request))
	for bad in ([]string{"", "a.b.1", "a.b.1.00", "a.b.x.", "...", "a.b.-1."}) {
		_, ok = signature_parse(bad)
		testing.expectf(t, !ok, "%s", bad)
	}
}

@(test)
a_request_counts_once :: proc(t: ^testing.T) {
	c: Counted
	testing.expect(t, count_once(&c, 100) && !count_once(&c, 100) && count_once(&c, 102) && count_once(&c, 101) && !count_once(&c, 101))
	for i in 200 ..< 300 { testing.expect(t, count_once(&c, i64(i))) }
	for i in 0 ..< 300 { testing.expectf(t, !count_once(&c, i64(i)), "%d", i) }
	testing.expect(t, count_highest(c) == 299)
}

@(test)
versions_compare_by_number :: proc(t: ^testing.T) {
	version, ok := version_parse("v1.10.2")
	testing.expect(t, ok && version == {1, 10, 2})
	for bad in ([]string{"", "1.2", "1.2.3.4", "v1.2.x", "1.2.-3", "1..3", "latest"}) {
		_, ok = version_parse(bad)
		testing.expectf(t, !ok, "%q", bad)
	}
	testing.expect(t, version_newer({1, 10, 0}, {1, 9, 9}) && version_newer({2, 0, 0}, {1, 9, 9}))
	testing.expect(t, !version_newer({1, 2, 3}, {1, 2, 3}) && !version_newer({1, 2, 9}, {1, 3, 0}))
}

@(test)
releases_are_sorted_and_only_safe_files_count :: proc(t: ^testing.T) {
	SUM :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	ASSET :: `"assets":[{"name":"setup.exe","size":5,"digest":"sha256:` + SUM + `","browser_download_url":"https://good/`
	list, ok := releases_parse(transmute([]byte)string(`[
		{"tag_name":"v1.2.0","body":"old","published_at":"2026-01-02T03:04:05Z","draft":false,"prerelease":false,"assets":[]},
		{"tag_name":"v1.10.0","body":null,"published_at":"2026-02-02T03:04:05Z",` + ASSET + `setup.exe"}]},
		{"tag_name":"v1.11.0","draft":true,` + ASSET + `setup.exe"}]},
		{"tag_name":"v1.12.0","prerelease":true,` + ASSET + `setup.exe"}]},
		{"tag_name":"nightly",` + ASSET + `setup.exe"}]},
		{"tag_name":"v1.3.0","assets":[{"name":"setup.exe","digest":"sha256:` + SUM + `","browser_download_url":"https://evil/setup.exe"}]},
		{"tag_name":"v1.4.0","assets":[{"name":"setup.exe","digest":null,"browser_download_url":"https://good/setup.exe"}]}
	]`), "https://good/", "setup.exe", context.temp_allocator)
	testing.expect(t, ok && len(list) == 4)
	testing.expect(t, list[0].version == {1, 10, 0} && list[0].file == "https://good/setup.exe" && list[0].sha256 == SUM && list[0].date == "2026-02-02")
	testing.expect(t, list[1].version == {1, 4, 0} && list[1].file == "")
	testing.expect(t, list[2].version == {1, 3, 0} && list[2].file == "")
	testing.expect(t, list[3].version == {1, 2, 0} && list[3].file == "" && list[3].notes[0].text == "old")
	for bad in ([]string{"", "[]", "<html>", `{"message":"API rate limit exceeded"}`}) {
		_, ok = releases_parse(transmute([]byte)bad, "https://good/", "setup.exe", context.temp_allocator)
		testing.expectf(t, !ok, "%q", bad)
	}
}

@(test)
release_notes_become_plain_lines :: proc(t: ^testing.T) {
	notes := notes_parse("**The setup file of this version is no longer offered.**\r\n\r\nNew since 1.1.0:\r\n\r\n**Control**\r\n- **Mixer** (V). See [the terms](https://x/y) and `Ctrl+Q`.\n- a [b\n## Sound\n\nDownload `odin-eq-setup.exe` and run it.\n\nSHA-256: `00`", context.temp_allocator)
	expected := []Note{{.Text, "New since 1.1.0:"}, {.Heading, "Control"}, {.Item, "Mixer (V). See the terms and Ctrl+Q."}, {.Item, "a [b"}, {.Heading, "Sound"}}
	testing.expect_value(t, len(notes), len(expected))
	for note, i in notes { testing.expect_value(t, note, expected[i]) }
	testing.expect(t, len(notes_parse("", context.temp_allocator)) == 0)
}
