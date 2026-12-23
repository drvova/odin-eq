package remote

// A QR code for a short text: always version 3 with the least error correction, which holds
// QR_TEXT bytes and suits a code shown on a screen. Follows ISO/IEC 18004.

QR_SIZE :: 29 // modules a side, without the empty border of 4 that readers need
QR_TEXT :: 53

@(private="file") DATA  :: 55 // code words
@(private="file") CHECK :: 15

// True is dark. `ok` is false when the text is too long.
qr_encode :: proc(text: string) -> (dark: [QR_SIZE][QR_SIZE]bool, ok: bool) { // [row][column]
	if len(text) > QR_TEXT { return }
	words: [DATA + CHECK]u8
	// A mode of 4 bits for bytes and a length of 8, so every byte lies across two words.
	BYTES :: 0b0100
	words[0] = BYTES << 4 | u8(len(text) >> 4)
	words[1] = u8(len(text) & 0xF) << 4
	for i in 0 ..< len(text) {
		words[1 + i] |= text[i] >> 4
		words[2 + i] = text[i] << 4
	}
	for i in len(text) + 2 ..< DATA { words[i] = 0xEC if (i - len(text)) % 2 == 0 else 0x11 }
	add_check(&words)

	fixed: [QR_SIZE][QR_SIZE]bool // not for data
	set :: proc(dark, fixed: ^[QR_SIZE][QR_SIZE]bool, row, column: int, on: bool) {
		if row < 0 || column < 0 || row >= QR_SIZE || column >= QR_SIZE { return }
		dark[row][column], fixed[row][column] = on, true
	}
	for i in 0 ..< QR_SIZE {
		set(&dark, &fixed, 6, i, i % 2 == 0)
		set(&dark, &fixed, i, 6, i % 2 == 0)
	}
	for corner in ([3][2]int{{3, 3}, {3, QR_SIZE - 4}, {QR_SIZE - 4, 3}}) {
		for y in -4 ..= 4 { for x in -4 ..= 4 {
			ring := max(abs(x), abs(y))
			set(&dark, &fixed, corner[0] + y, corner[1] + x, ring != 2 && ring != 4)
		} }
	}
	for y in -2 ..= 2 { for x in -2 ..= 2 { set(&dark, &fixed, 22 + y, 22 + x, max(abs(x), abs(y)) != 1) } }

	FORMAT :: 0b111_0111_1100_0100 // least correction, mask 0, with its own check bits
	for i in 0 ..< 15 {
		on := FORMAT >> uint(i) & 1 != 0
		switch {
		case i < 6:  set(&dark, &fixed, i, 8, on)
		case i < 8:  set(&dark, &fixed, i + 1, 8, on)
		case i == 8: set(&dark, &fixed, 8, 7, on)
		case:        set(&dark, &fixed, 8, 14 - i, on)
		}
		if i < 8 { set(&dark, &fixed, 8, QR_SIZE - 1 - i, on) } else { set(&dark, &fixed, QR_SIZE - 15 + i, 8, on) }
	}
	set(&dark, &fixed, QR_SIZE - 8, 8, true)

	// Data runs up and down in pairs of columns from the right, around everything fixed.
	bit := 0
	up := true
	for right := QR_SIZE - 1; right > 0; right -= 2 {
		if right == 6 { right -= 1 }
		for i in 0 ..< QR_SIZE {
			row := QR_SIZE - 1 - i if up else i
			for column in ([2]int{right, right - 1}) {
				if fixed[row][column] { continue }
				on := bit < len(words) * 8 && words[bit / 8] >> uint(7 - bit % 8) & 1 != 0
				dark[row][column] = on != ((row + column) % 2 == 0)
				bit += 1
			}
		}
		up = !up
	}
	return dark, true
}

// Reed-Solomon over GF(256).
@(private="file")
add_check :: proc(words: ^[DATA + CHECK]u8) {
	multiply :: proc(a, b: u8) -> (product: u8) {
		a := a
		for i in uint(0) ..< 8 {
			if b >> i & 1 != 0 { product ~= a }
			a = a << 1 ~ (0x1D if a & 0x80 != 0 else 0)
		}
		return
	}
	divisor: [CHECK]u8
	divisor[CHECK - 1] = 1
	root := u8(1)
	for _ in 0 ..< CHECK {
		for i in 0 ..< CHECK { divisor[i] = multiply(divisor[i], root) ~ (divisor[i + 1] if i + 1 < CHECK else 0) }
		root = multiply(root, 2)
	}
	rest: [CHECK]u8
	for word in words[:DATA] {
		factor := word ~ rest[0]
		copy(rest[:], rest[1:])
		rest[CHECK - 1] = 0
		for &r, i in rest { r ~= multiply(divisor[i], factor) }
	}
	copy(words[DATA:], rest[:])
}
