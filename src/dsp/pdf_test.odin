package dsp

import "core:fmt"
import "core:hash"
import "core:testing"

// Wraps a stream the way a PDF does, uncompressed inside its zlib container.
@(private="file")
stored :: proc(content: string) -> string {
	n, sum := len(content), hash.adler32(transmute([]byte)content)
	header := [7]byte{0x78, 0x01, 1, byte(n), byte(n >> 8), ~byte(n), ~byte(n >> 8)}
	footer := [4]byte{byte(sum >> 24), byte(sum >> 16), byte(sum >> 8), byte(sum)}
	return fmt.tprintf("<< /Filter /FlateDecode >>\nstream\n%s%s%s\nendstream", string(header[:]), content, string(footer[:]))
}

@(test)
eq_sheets_are_read :: proc(t: ^testing.T) {
	// Font F1 uses ordinary letters. F2 numbers its letters: ! is 1, " is 2 and # a comma.
	page := "BT /F1 1 Tf (Preamp gain:) Tj ET BT\n(-5,8 dB) Tj ET\n" +
	        "BT (Band 1) Tj ET BT (PEAK) Tj ET BT /F2 1 Tf [(!) 3 (\\042) -4 (!)] TJ /F1 1 Tf ( Hz) Tj ET BT (-3,1 dB) Tj ET BT /F2 1 Tf (!#\\\") Tj ET\n" +
	        "BT /F1 1 Tf (Band 2) Tj ET BT\r\n(HIGH_SHELF) Tj ET BT (15 Hz) Tj ET BT (5,5 dB) Tj ET BT (0,71) Tj ET BT (1,89) Tj ET\n" +
	        "BT (Band 3) Tj ET BT (Band 4) Tj ET"
	letters := "2 beginbfrange\n<21><22><0031>\n<23><23><002c>\nendbfrange\n"
	file := fmt.tprintf("%%PDF-1.3\n1 0 obj\n<< /Font << /F1 2 0 R/F2 3 0 R >> >>\nendobj\n2 0 obj\n<< /Type /Font >>\nendobj\n" +
		"3 0 obj\n<< /Type /Font /ToUnicode 4 0 R >>\nendobj\n4 0 obj\n%s\nendobj\n5 0 obj\n%s\nendobj\n", stored(letters), stored(page))

	preset, moved, ok := pdf_preset(transmute([]byte)file)
	testing.expect(t, ok)
	testing.expect_value(t, moved, 1)
	s, skipped := preset_parse(preset)
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, s.count, 2)
	testing.expect_value(t, s.preamp, -5.8)
	b := s.bands[0]
	testing.expect(t, b.type == .Peak && b.freq == 121 && b.gain == -3.1 && b.q == 1.2)
	b = s.bands[1]
	testing.expect(t, b.type == .High_Shelf && b.freq == FREQ_MIN && b.gain == 5.5 && b.q == 0.71)

	_, _, ok = pdf_preset(transmute([]byte)string("%PDF-1.3\n1 0 obj\n<< >>\nendobj\n"))
	testing.expect(t, !ok)
}

@(test)
bounds_keep_their_distance :: proc(t: ^testing.T) {
	for text in ([]string{"Hz,low,high\n20,81,87\n1000,79,81\n20000,70,80\n", "20;87,0;81,0\n1000;81,0;79,0\n20000;80,0;70,0\n"}) {
		bounds, ok := curve_parse_bounds(text)
		testing.expect(t, ok)
		defer for curve in bounds { delete(curve) }
		testing.expect(t, abs(curve_at(bounds[1], 20) - curve_at(bounds[0], 20) - 6) < 1e-9)
		testing.expect(t, abs(curve_at(bounds[1], 1000) - curve_at(bounds[0], 1000) - 2) < 1e-9)
		testing.expect(t, abs(curve_at(bounds[1], 1000) + curve_at(bounds[0], 1000)) < 1)
	}
	_, ok := curve_parse_bounds("20,1\n1000,2\n")
	testing.expect(t, !ok)
}
