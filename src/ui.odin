package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"
import "core:unicode/utf8"
import rl "vendor:raylib"
import "vendor:raylib/rlgl"
import tt "vendor:stb/truetype"

import "audio"

// ---- Theme ----

// Only colours and f32 numbers, or arrays of colours; see blend.
Theme :: struct {
	bg, bar, side, dock: rl.Color, // the display, the window around the modules, and the modules
	spot:       rl.Color, // the light on the top of the display
	well:       rl.Color, // recessed control background
	field:      rl.Color, // raised value background
	card:       rl.Color, // floating surface
	line:       rl.Color,
	border:     rl.Color,
	grid, grid_major: rl.Color, // see-through, to show on the lit part of the display as well
	zero:       rl.Color,
	text, muted, faint: rl.Color,
	accent:     rl.Color,
	accent_fill, accent_ink: rl.Color, // solid accent control and the text on it
	result:     rl.Color, // the equalized curve
	original:   rl.Color, // the measurement before EQ
	tone:       rl.Color,
	good, warn, danger: rl.Color,
	bands:      [7]rl.Color,
	// Raised controls are lit from above: how much lighter their top and darker their
	// bottom is than their fill, the edge at both ends, and the strength of their shadow.
	lift, drop: f32,
	edge:       [2]rl.Color,
	shadow:     f32,
	seam, shine: f32, // around a key: the dark seam, and the light on the panel above it
	cap:        rl.Color, // handles, which have to stand out more than buttons
	knob:       rl.Color,
	tint, ember: f32, // how much colour is in the fill of a control that is on, and in the rim of a lit key
	float:      f32, // the strength of the shadow under floating surfaces
	halo:       f32, // the strength of the light around a lit line, which only shows on a dark display
}

@(private="file", rodata)
DARK := Theme{
	bg = {14, 15, 16, 255}, bar = {17, 18, 19, 255}, side = {33, 34, 36, 255}, dock = {45, 46, 49, 255}, spot = {58, 61, 67, 255},
	well = {13, 14, 15, 255}, field = {64, 66, 70, 255}, card = {42, 44, 47, 255},
	line = {50, 52, 56, 255}, border = {74, 77, 82, 255},
	grid = {255, 255, 255, 20}, grid_major = {255, 255, 255, 38}, zero = {108, 110, 114, 255},
	text = {236, 238, 240, 255}, muted = {184, 187, 192, 255}, faint = {134, 138, 144, 255},
	accent = {110, 231, 192, 255}, accent_fill = {255, 233, 150, 255}, accent_ink = {38, 32, 20, 255},
	result = {255, 219, 131, 255}, original = {185, 169, 226, 255}, tone = {128, 184, 255, 255},
	good = {98, 214, 174, 255}, warn = {240, 204, 92, 255}, danger = {255, 118, 110, 255},
	bands = {
		{121, 209, 164, 255}, {240, 172, 117, 255}, {188, 160, 250, 255}, {98, 207, 200, 255},
		{239, 152, 115, 255}, {163, 183, 252, 255}, {228, 127, 158, 255},
	},
	lift = 0.1, drop = 0.14, edge = {{255, 255, 255, 46}, {0, 0, 0, 90}}, shadow = 0.45, seam = 0.75, shine = 0.13, cap = {84, 87, 92, 255}, knob = {26, 27, 29, 255},
	tint = 0.26, ember = 0.55, float = 0.5, halo = 0.045,
}

@(private="file", rodata)
LIGHT := Theme{
	bg = {246, 247, 247, 255}, bar = {218, 221, 224, 255}, side = {238, 240, 241, 255}, dock = {238, 240, 241, 255}, spot = {255, 255, 255, 255},
	well = {247, 249, 250, 255}, field = {255, 255, 255, 255}, card = {239, 242, 244, 255},
	line = {205, 211, 216, 255}, border = {197, 203, 210, 255},
	grid = {20, 40, 60, 24}, grid_major = {20, 40, 60, 46}, zero = {152, 155, 161, 255},
	text = {33, 41, 50, 255}, muted = {83, 96, 110, 255}, faint = {114, 125, 135, 255},
	accent = {16, 104, 82, 255}, accent_fill = {135, 97, 23, 255}, accent_ink = {255, 255, 255, 255},
	result = {134, 85, 10, 255}, original = {106, 80, 159, 255}, tone = {32, 94, 160, 255},
	good = {30, 134, 100, 255}, warn = {150, 115, 26, 255}, danger = {186, 48, 48, 255},
	bands = {
		{29, 108, 76, 255}, {142, 77, 31, 255}, {111, 76, 169, 255}, {20, 105, 107, 255},
		{155, 68, 32, 255}, {70, 90, 162, 255}, {162, 55, 93, 255},
	},
	lift = 0.12, drop = 0.07, edge = {{120, 132, 146, 80}, {90, 102, 116, 150}}, shadow = 0.1, seam = 0.16, shine = 0.9, cap = {255, 255, 255, 255}, knob = {255, 255, 255, 255},
	tint = 0.1, ember = 0.2, float = 0.13, halo = 0,
}

theme: Theme

// At the start; after that, `theme` follows `app.light` by itself.
set_theme :: proc(light: bool) {
	app.light = light
	theme = LIGHT if light else DARK
}

@(private="file")
blend :: proc(a, b: Theme, t: f32) -> (mixed: Theme) {
	a, b := a, b
	at :: proc($T: typeid, theme: ^Theme, offset: uintptr) -> ^T { return (^T)(uintptr(theme) + offset) }
	for field in reflect.struct_fields_zipped(Theme) {
		if field.type.id == f32 {
			at(f32, &mixed, field.offset)^ = math.lerp(at(f32, &a, field.offset)^, at(f32, &b, field.offset)^, t)
			continue
		}
		for i in 0 ..< field.type.size / size_of(rl.Color) {
			offset := field.offset + uintptr(i * size_of(rl.Color))
			at(rl.Color, &mixed, offset)^ = rl.ColorLerp(at(rl.Color, &a, offset)^, at(rl.Color, &b, offset)^, t)
		}
	}
	return
}

cycle_theme :: proc() { app.light = !app.light }

// Smallest window, in logical pixels, in which no controls overlap.
MIN_WIDTH  :: 1280
MIN_HEIGHT :: 700

Font_Size :: enum { Unit, Small, Label, Body, Title, Logo }
// Line heights: raylib sizes a font by its ascent plus descent, not by its em.
FONT_PX := [Font_Size]f32{.Unit = 13, .Small = 15, .Label = 14.5, .Body = 17.5, .Title = 21, .Logo = 26}
@(private="file", rodata)
TRACKING := [Font_Size]f32{.Unit = -0.2, .Small = -0.4, .Label = -0.2, .Body = -0.5, .Title = -0.5, .Logo = -0.8}

FONT_MEDIUM   := #load("assets/InstrumentSans-Medium.ttf")
FONT_SEMIBOLD := #load("assets/InstrumentSans-SemiBold.ttf")
@(private="file") FONT_ICONS    := #load("assets/Lucide-subset.ttf")

// Codepoints in the Lucide icon font.
Icon :: enum rune {
	Speaker = 0xe166, Capture = 0xe118, Chevron_Down = 0xe06d,
	Save = 0xe14d, Refresh = 0xe145, Moon = 0xe11e, Sun = 0xe178, Power = 0xe140, Settings = 0xe154,
	Minus = 0xe11c, Square = 0xe167, Copy = 0xe09e, Close = 0xe1b2, Undo = 0xe2a1, Redo = 0xe2a0,
	Trash = 0xe18e, Eye = 0xe0ba, Eye_Off = 0xe0bb, Curves = 0xe60d, List = 0xe106, Plus = 0xe13d,
	Link = 0xe102, File_In = 0xe318, File_Up = 0xe32a, Waveform = 0xe55b, Sliders = 0xe29a,
	Ear = 0xe382, Play = 0xe13c, Pause = 0xe12e, Flag = 0xe0d1, Reset = 0xe148,
	Arrow_Right = 0xe049, Check = 0xe06c, Search = 0xe151,
}
ICON_PX :: 16

Align :: enum { Left, Center, Right }

// ---- Immediate-mode state ----

// Identifies a widget across frames. `index` separates rows of a list.
Id :: struct { name: string, index: int }

Eased_Key :: struct { id: Id, what: enum { State, Hover } }

// A value on its way to where its control wants it; see ease.
Eased :: struct { at: [2]f32, frame: int }

Menu :: struct {
	owner:  Id,
	anchor: rl.Rectangle,
	items:  []string, // valid for the current frame only
	right_aligned: bool,
	selected: int, // the item in use now, or -1
	divider:  int, // the item with a line above it, or 0
	bins:     int, // the first of the items that can be deleted, or 0
}

UI :: struct {
	fonts:         [Font_Size]rl.Font,
	icons:         rl.Font,
	font_scale:    f32,
	borrowed:      [dynamic]rune, // characters shown so far that the app's own fonts lack
	fonts_stale:   bool, // `borrowed` grew; it takes effect with the next frame
	width, height: f32, // of the window, in logical pixels

	blocked:       bool, // input swallowed while a dialog is shown
	narrow:        bool, // in a row with little room above and below its controls, see NARROW
	active:        Id,   // widget that captured the mouse
	press_pos:     rl.Vector2,
	press_value:   f64,
	dragged:       bool,

	edit:          Id, // number field in text entry
	edit_buffer:   [24]u8,
	edit_len:      int,
	edit_fresh:    bool, // the first keystroke replaces the old value
	edit_seen:     bool,

	menu:          Menu,
	menu_open:     bool,
	menu_scroll:   f32,
	menu_seen:     bool,
	menu_result:   int,
	menu_binned:   bool, // its bin was clicked, not the item itself
	menu_result_of: Id,

	frozen:        bool, // drags change nothing, and set `refused` instead
	refused:       bool,

	// How far each of these has opened, from 0 to 1; see glide.
	shown:         struct { tone, meters, list, scrim, dialog, card, menu, tip, message, light: f32 },
	eased:         map[Eased_Key]Eased,
	frame:         int,
	still:         bool, // no motion: everything opens at once
	dialog:        Dialog, // the one on screen, also while it closes
	emerging:      bool,
	fader:         rl.Shader,

	tip:           string, // tooltip text for the current frame
	tip_at:        rl.Rectangle, // the control it belongs to
	pointed:       rl.Rectangle, // the last area that `hovered` found under the pointer
	message_drawn: string, // owned; the note in the status bar
	tip_drawn:     struct { text: string, at: rl.Rectangle }, // owned copy of the last one shown, for its way out
	tip_since:     f64, // when the pointer came to rest on something with a tooltip
	tip_seen:      f64, // when there was last a tooltip
	cursor:        rl.MouseCursor,
}

ui: UI

ui_begin :: proc() {
	// raylib reports the window size and the mouse in logical pixels and scales
	// drawing to the display itself. Only the fonts have to be rasterized at the
	// physical size.
	scale := max(rl.GetWindowScaleDPI().x, 1)
	if scale != ui.font_scale || ui.fonts_stale { load_fonts(scale) }
	ui.frame += 1
	ui.still = ui.width == 0 || !motion_wanted() // what is open at the start does not slide in
	ui.width, ui.height = f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
	if day := &ui.shown.light; day^ != (1 if app.light else 0) {
		glide(day, app.light)
		theme = blend(DARK, LIGHT, day^)
		// Text blended half-way would vanish against its background.
		nearer := LIGHT if day^ > 0.5 else DARK
		theme.text, theme.muted, theme.faint = nearer.text, nearer.muted, nearer.faint
	}
	ui.cursor = .DEFAULT
	ui.edit_seen = false
	ui.menu_seen = false
	ui.tip = ""
	if !rl.IsMouseButtonDown(.LEFT) && !rl.IsMouseButtonReleased(.LEFT) { ui.active = {} }
}

ui_end :: proc() {
	menu_draw()
	draw_tooltip()
	if !ui.menu_seen { ui.menu_open, ui.shown.menu = false, 0 }
	if !ui.edit_seen { ui.edit = {} }
	rl.SetMouseCursor(ui.cursor)
}

// Whether Windows has "Animation effects" on.
@(private="file")
motion_wanted :: proc() -> bool {
	SPI_GETCLIENTAREAANIMATION :: 0x1042
	on: win.BOOL = true
	win.SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &on, 0)
	return bool(on)
}

// Moves `t` toward 1 while `open` and toward 0 otherwise, quickly at first and then slower.
// It can turn around at any point.
glide :: proc(t: ^f32, open: bool) { approach(t, 1 if open else 0, 0.004) }

// The part of the remaining way that everything in motion covers in this frame.
glide_share :: proc() -> f32 {
	SECONDS :: 0.05 // to cover two thirds of the way
	return 1 - math.exp(-min(rl.GetFrameTime(), 1.0 / 30) / SECONDS)
}

@(private="file")
approach :: proc(at: ^f32, goal, near: f32) {
	at^ += (goal - at^) * glide_share()
	if ui.still || abs(goal - at^) < near { at^ = goal }
}

// Follows `goal` for a control that keeps no state of its own. One that was not on screen
// in the last frame starts at its goal. Asking again in the same frame changes nothing.
// With `jump` it is at its goal at once.
ease :: proc(key: Eased_Key, goal: [2]f32, near: f32, jump := false) -> [2]f32 {
	e, known := ui.eased[key]
	if known && e.frame == ui.frame && !jump { return e.at }
	if !known || jump || e.frame != ui.frame - 1 { e.at = goal }
	for &v, i in e.at { approach(&v, goal[i], near) }
	e.frame = ui.frame
	ui.eased[key] = e
	return e.at
}

// How far a control has lit up, from 0 to 1.
lit_up :: proc(id: Id, on: bool) -> f32 { return ease({id, .State}, {1 if on else 0, 0}, 0.004).x }

// The same for the light on a control under the pointer.
warmth :: proc(id: Id, hot: bool) -> f32 { return ease({id, .Hover}, {1 if hot else 0, 0}, 0.004).x }

// Fades everything drawn in the rest of the scope by `t`, and scales it about `centre`
// from `from` to its full size. Inside another one it does nothing.
@(deferred_out=emerge_end)
emerge :: proc(t: f32, centre := rl.Vector2{}, from: f32 = 1) -> (active: bool) {
	FADER :: `#version 330
in vec2 fragTexCoord;
in vec4 fragColor;
out vec4 finalColor;
uniform sampler2D texture0;
uniform float opacity;
void main() { finalColor = texture(texture0, fragTexCoord) * fragColor * vec4(1.0, 1.0, 1.0, opacity); }`
	if t >= 1 || ui.emerging { return false }
	if ui.fader.id == 0 { ui.fader = rl.LoadShaderFromMemory(nil, FADER) }
	ui.emerging = true
	rl.BeginShaderMode(ui.fader) // first, because it draws what came before
	opacity := t
	rl.SetShaderValue(ui.fader, rl.GetShaderLocation(ui.fader, "opacity"), &opacity, .FLOAT)
	scale := from + (1 - from) * t
	rlgl.PushMatrix()
	rlgl.Translatef(centre.x * (1 - scale), centre.y * (1 - scale), 0)
	rlgl.Scalef(scale, scale, 1)
	return true
}

@(private="file")
emerge_end :: proc(active: bool) {
	if !active { return }
	ui.emerging = false
	rlgl.PopMatrix()
	rl.EndShaderMode()
}

ui_typing :: proc() -> bool { return ui.edit != {} }

@(private="file")
load_fonts :: proc(scale: f32) {
	codepoints: [dynamic]rune
	defer delete(codepoints)
	for r in rune(32) ..< rune(127) { append(&codepoints, r) }
	for r in rune(160) ..< rune(384) { append(&codepoints, r) }
	for r in "−→…–—’" { append(&codepoints, r) }

	if ui.font_scale != 0 {
		for font in ui.fonts { rl.UnloadFont(font) }
		rl.UnloadFont(ui.icons)
	}
	lenders := open_lenders()
	defer for lender in lenders { delete(lender.data) }
	for size in Font_Size {
		data := FONT_MEDIUM if size == .Unit || size == .Small else FONT_SEMIBOLD
		ui.fonts[size] = load_font(data, FONT_PX[size] * scale, TRACKING[size] * scale, codepoints[:], lenders)
	}
	icons: [dynamic]rune
	defer delete(icons)
	for i in Icon { append(&icons, rune(i)) }
	ui.icons = load_font(FONT_ICONS, ICON_PX * scale, 0, icons[:], {})
	ui.font_scale, ui.fonts_stale = scale, false
}

// A Windows font and the characters taken from it.
@(private="file")
Lender :: struct {
	data:       []u8, // the file; the caller deletes it
	outline:    tt.fontinfo,
	codepoints: []rune,
}

// Finds a Windows font for each of `ui.borrowed`. Those that no font has stay "?".
@(private="file")
open_lenders :: proc() -> []Lender {
	FILES :: [?]string{"seguisb.ttf", "msyh.ttc", "YuGothM.ttc", "malgun.ttf", "LeelawUI.ttf", "Nirmala.ttc", "seguisym.ttf", "seguiemj.ttf"}
	lenders := make([dynamic]Lender, context.temp_allocator)
	wanted := slice.clone_to_dynamic(ui.borrowed[:], context.temp_allocator)
	for file in FILES {
		if len(wanted) == 0 { break }
		path := fmt.tprintf("%s\\Fonts\\%s", os.get_env("WINDIR", context.temp_allocator), file)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil { continue }
		lender := Lender{data = data}
		found := make([dynamic]rune, context.temp_allocator)
		if tt.InitFont(&lender.outline, raw_data(data), tt.GetFontOffsetForIndex(raw_data(data), 0)) {
			#reverse for r, i in wanted {
				if tt.FindGlyphIndex(&lender.outline, r) != 0 { append(&found, r); unordered_remove(&wanted, i) }
			}
		}
		if len(found) == 0 { delete(data); continue }
		lender.codepoints = found[:]
		append(&lenders, lender)
	}
	return lenders[:]
}

// Like rl.LoadFontFromMemory, but with the characters of `lenders` added and with
// widths rounded to whole pixels, `tracking` included. raylib cuts them down instead,
// which at small sizes all but removes the spaces.
@(private="file")
load_font :: proc(data: []u8, size, tracking: f32, codepoints: []rune, lenders: []Lender) -> rl.Font {
	PADDING :: 4 // around each character in the texture, as in raylib
	font := rl.Font{baseSize = i32(math.round(size)), glyphPadding = PADDING}
	own_count: i32
	own := rl.LoadFontData(raw_data(data), i32(len(data)), font.baseSize, raw_data(codepoints), i32(len(codepoints)), .DEFAULT, &own_count)
	count := int(own_count)
	for lender in lenders { count += len(lender.codepoints) }
	glyphs := make([]rl.GlyphInfo, count, rl.MemAllocator()) // UnloadFont frees them
	copy(glyphs, own[:own_count])
	rl.MemFree(own)

	outline: tt.fontinfo
	assert(bool(tt.InitFont(&outline, raw_data(data), 0)))
	px := tt.ScaleForPixelHeight(&outline, f32(font.baseSize))
	width_of :: proc(outline: ^tt.fontinfo, r: rune, px, tracking: f32) -> i32 {
		advance, bearing: i32
		tt.GetCodepointHMetrics(outline, r, &advance, &bearing)
		return max(i32(math.round(f32(advance) * px + (tracking if r != ' ' else 0))), 1)
	}
	for &glyph in glyphs[:own_count] { glyph.advanceX = width_of(&outline, glyph.value, px, tracking) }

	ascent, descent, gap: i32
	tt.GetFontVMetrics(&outline, &ascent, &descent, &gap)
	baseline := i32(f32(ascent) * px)
	em := px / tt.ScaleForMappingEmToPixels(&outline, 1) // the size of the letters themselves, in pixels
	next := int(own_count)
	for &lender in lenders {
		lent_px := tt.ScaleForMappingEmToPixels(&lender.outline, em)
		for r in lender.codepoints {
			x0, y0, x1, y1: i32
			tt.GetCodepointBitmapBox(&lender.outline, r, lent_px, lent_px, &x0, &y0, &x1, &y1)
			w, h := max(x1 - x0, 1), max(y1 - y0, 1)
			pixels := make([]u8, w * h, rl.MemAllocator())
			tt.MakeCodepointBitmap(&lender.outline, raw_data(pixels), w, h, w, lent_px, lent_px, r)
			glyphs[next] = {
				value    = r,
				offsetX  = x0,
				offsetY  = y0 + baseline,
				advanceX = width_of(&lender.outline, r, lent_px, tracking),
				image    = {data = raw_data(pixels), width = w, height = h, mipmaps = 1, format = .UNCOMPRESSED_GRAYSCALE},
			}
			next += 1
		}
	}

	font.glyphs, font.glyphCount = raw_data(glyphs), i32(count)
	atlas := rl.GenImageFontAtlas(font.glyphs, &font.recs, font.glyphCount, font.baseSize, PADDING, 0)
	font.texture = rl.LoadTextureFromImage(atlas)
	rl.UnloadImage(atlas)
	rl.SetTextureFilter(font.texture, .BILINEAR)
	return font
}

// ---- Drawing helpers ----

// The size a font was rasterized at, in logical pixels; drawn at any other it would blur.
@(private="file")
font_px :: proc(size: Font_Size) -> f32 { return f32(ui.fonts[size].baseSize) / ui.font_scale }

// `s` for raylib. Notes characters that have to be borrowed from a Windows font.
@(private="file")
drawable :: proc(s: string, size: Font_Size) -> cstring {
	font := ui.fonts[size]
	for r in s {
		if r < 127 || font.glyphs[rl.GetGlyphIndex(font, r)].value == r || slice.contains(ui.borrowed[:], r) { continue }
		append(&ui.borrowed, r)
		ui.fonts_stale = true
	}
	return strings.clone_to_cstring(s, context.temp_allocator)
}

text_width :: proc(s: string, size := Font_Size.Body) -> f32 {
	return rl.MeasureTextEx(ui.fonts[size], drawable(s, size), font_px(size), 0).x
}

snap :: proc(v: f32) -> f32 { return math.round(v * ui.font_scale) / ui.font_scale }

// Draws text centred vertically in `r`.
text :: proc(r: rl.Rectangle, s: string, color := rl.Color{}, size := Font_Size.Body, align := Align.Left) {
	c := drawable(s, size)
	tint := color if (color != {}) else theme.text
	extent := rl.MeasureTextEx(ui.fonts[size], c, font_px(size), 0)
	x := r.x
	switch align {
	case .Left:
	case .Center: x += (r.width - extent.x) / 2
	case .Right:  x += r.width - extent.x
	}
	rl.DrawTextEx(ui.fonts[size], c, {snap(x), snap(r.y + (r.height - extent.y) / 2)}, font_px(size), 0, tint)
}

text_fitted :: proc(r: rl.Rectangle, s: string, color := rl.Color{}, size := Font_Size.Body, align := Align.Left) {
	if text_width(s, size) <= r.width { text(r, s, color, size, align); return }
	end := len(s)
	for end > 0 {
		end -= 1
		for end > 0 && s[end] & 0xC0 == 0x80 { end -= 1 } // stay on a UTF-8 boundary
		short := fmt.tprintf("%s…", strings.trim_right_space(s[:end]))
		if text_width(short, size) <= r.width { text(r, short, color, size, align); return }
	}
}

// Breaks `s` between words into rows as high as `r`, the first one in `r`.
text_wrapped :: proc(r: rl.Rectangle, s: string, color := rl.Color{}, size := Font_Size.Body) {
	row, start, end := r, 0, 0 // s[start:end] fits
	for i in 0 ..= len(s) {
		if i < len(s) && s[i] != ' ' { continue }
		if end > start && text_width(s[start:i], size) > r.width {
			text(row, s[start:end], color, size)
			row.y += r.height
			start = end + 1
		}
		end = i
	}
	text(row, s[start:end], color, size)
}

// Draws "12.3 dB" with the unit smaller and fainter than the number.
quantity :: proc(r: rl.Rectangle, s: string, color := rl.Color{}, align := Align.Center) {
	split := strings.last_index_byte(s, ' ')
	if split < 0 { text(r, s, color, .Body, align); return }
	number, unit := s[:split], s[split + 1:]
	GAP :: 3
	number_width, unit_width := text_width(number), text_width(unit, .Unit)
	x := r.x
	switch align {
	case .Left:
	case .Center: x += (r.width - number_width - GAP - unit_width) / 2
	case .Right:  x += r.width - number_width - GAP - unit_width
	}
	text({x, r.y, number_width, r.height}, number, color)
	text({x + number_width + GAP, r.y + 1, unit_width, r.height}, unit, theme.faint, .Unit)
}

icon :: proc(centre: rl.Vector2, i: Icon, color: rl.Color, size: f32 = ICON_PX) {
	position := rl.Vector2{snap(centre.x - size / 2), snap(centre.y - size / 2)}
	rl.DrawTextCodepoint(ui.icons, rune(i), position, size, color)
}

// Edges on whole screen pixels, so that a fill and its border meet exactly at any scaling.
on_pixels :: proc(r: rl.Rectangle) -> rl.Rectangle {
	x, y := snap(r.x), snap(r.y)
	return {x, y, snap(r.x + r.width) - x, snap(r.y + r.height) - y}
}

rounded :: proc(r: rl.Rectangle, color: rl.Color, radius: f32 = 6) {
	area := on_pixels(r)
	rl.DrawRectangleRounded(area, clamp(2 * radius / min(area.width, area.height), 0, 1), 8, color)
}

// A border inside the edge of a fill with the same radius. raylib's own rounded lines
// leave a pixel of the fill outside them.
outline :: proc(r: rl.Rectangle, color: rl.Color, radius: f32 = 6, thickness: f32 = 1) {
	area := on_pixels(r)
	t := max(snap(thickness), 1 / ui.font_scale)
	curve := min(radius, area.width / 2, area.height / 2)
	right, bottom := area.x + area.width, area.y + area.height
	rl.DrawRectangleRec({area.x + curve, area.y, area.width - 2 * curve, t}, color)
	rl.DrawRectangleRec({area.x + curve, bottom - t, area.width - 2 * curve, t}, color)
	rl.DrawRectangleRec({area.x, area.y + curve, t, area.height - 2 * curve}, color)
	rl.DrawRectangleRec({right - t, area.y + curve, t, area.height - 2 * curve}, color)
	corners := [4]rl.Vector2{{right - curve, bottom - curve}, {area.x + curve, bottom - curve}, {area.x + curve, area.y + curve}, {right - curve, area.y + curve}}
	for centre, i in corners { rl.DrawRing(centre, max(curve - t, 0), curve, f32(i) * 90, f32(i + 1) * 90, 8, color) }
}

// The outline of a rounded rectangle, or of a circle, clockwise.
@(private="file")
perimeter :: proc(r: rl.Rectangle, radius: f32) -> (points: [44]rl.Vector2) {
	curve := min(radius, r.width / 2, r.height / 2)
	right, bottom := r.x + r.width - curve, r.y + r.height - curve
	centres := [4]rl.Vector2{{right, bottom}, {r.x + curve, bottom}, {r.x + curve, r.y + curve}, {right, r.y + curve}}
	outwards := directions()
	for &p, i in points { p = centres[i / (len(points) / 4)] + outwards[i] * curve }
	return
}

// Which way is out of the shape at each point of a perimeter. Worked out once.
@(private="file")
directions :: proc() -> ^[44]rl.Vector2 {
	@(static) table: [44]rl.Vector2
	if table[0] == {} {
		STEPS :: len(table) / 4
		for &d, i in table {
			angle := (f32(i / STEPS) + f32(i % STEPS) / (STEPS - 1)) * math.PI / 2
			d = {math.cos(angle), math.sin(angle)}
		}
	}
	return &table
}

@(private="file")
vertex :: proc(p: rl.Vector2, r: rl.Rectangle, colors: [2]rl.Color) {
	c := rl.ColorLerp(colors[0], colors[1], clamp((p.y - r.y) / r.height, 0, 1))
	rlgl.Color4ub(c.r, c.g, c.b, c.a)
	rlgl.Vertex2f(p.x, p.y)
}

// A rounded fill that turns from the first colour at the top into the second at the bottom.
@(private="file")
gradient :: proc(area: rl.Rectangle, outer: []rl.Vector2, face: [2]rl.Color) {
	centre := rl.Vector2{area.x + area.width / 2, area.y + area.height / 2}
	rlgl.SetTexture(rlgl.GetTextureIdDefault())
	rlgl.Begin(rlgl.TRIANGLES) // each counter-clockwise, or it would be culled
	for a, i in outer { vertex(centre, area, face); vertex(outer[(i + 1) % len(outer)], area, face); vertex(a, area, face) }
	rlgl.End()
	rlgl.SetTexture(0)
}

// Shows which part of a list is in view, and moves it by dragging or a click beside the thumb.
// `overflow` is how much of the list is out of view; it must not be 0.
scroll_bar :: proc(id: Id, x, y, height, overflow: f32, scroll: ^f32, in_menu := false) {
	length := max(height * height / (height + overflow), 24)
	travel := max(height - length, 1)
	mouse, area := rl.GetMousePosition(), scroll_bar_area(x, y, height)
	// An open menu keeps everything else from being hovered.
	hot := rl.CheckCollisionPointRec(mouse, area) && ui.active == {} if in_menu else hovered(area)
	if hot && rl.IsMouseButtonPressed(.LEFT) {
		thumb := y + travel * scroll^ / overflow
		if mouse.y < thumb || mouse.y > thumb + length { scroll^ = clamp((mouse.y - y - length / 2) / travel, 0, 1) * overflow }
		ui.active, ui.press_pos, ui.press_value = id, mouse, f64(scroll^)
	}
	held := ui.active == id
	if held { scroll^ = clamp(f32(ui.press_value) + (mouse.y - ui.press_pos.y) * overflow / travel, 0, overflow) }
	warm := warmth(id, hot || held)
	width := 3 + 2 * warm
	rounded({x + (3 - width) / 2, y + travel * scroll^ / overflow, width, length}, fade(theme.muted, 0.5 + 0.4 * warm), width / 2)
}

// Wider than the bar, which would be hard to hit.
@(private="file")
scroll_bar_area :: proc(x, y, height: f32) -> rl.Rectangle { return {x - 3, y, 12, height} }

// The gap between the modules of the window.
GAP :: 8
MODULE_RADIUS :: 10
HEAD :: 31 // the height of a module's title strip

// A panel of the window, which holds the controls that belong together.
module :: proc(r: rl.Rectangle, fill: rl.Color) { raised(r, fill, MODULE_RADIUS) }

// The darker strip at the top of a module, which holds its titles.
module_head :: proc(r: rl.Rectangle, height: f32 = HEAD, radius: f32 = MODULE_RADIUS) {
	area := inset(on_pixels(r), 1, 1) // inside its edge
	strip := rl.Rectangle{area.x, area.y, area.width, height - 1}
	bottom := strip.y + strip.height
	outer := perimeter(area, radius - 1)
	for &p in outer { p.y = min(p.y, bottom) }
	shade := fade(rl.BLACK, theme.shadow * 0.5)
	gradient(strip, outer[:], {shade, shade})
	rl.DrawRectangleRec({strip.x, bottom, strip.width, 1}, theme.border)
}

// Fades what lies in `r` into the module it was drawn on, more toward the bottom, or toward
// the top with `up`.
fade_out :: proc(r, on: rl.Rectangle, fill: rl.Color, amount: f32, up := false) {
	at :: proc(y: f32, on: rl.Rectangle, fill: rl.Color) -> rl.Color { // the colour `raised` gives it there
		return rl.ColorLerp(rl.ColorLerp(fill, rl.WHITE, theme.lift), rl.ColorLerp(fill, rl.BLACK, theme.drop), (y - on.y) / on.height)
	}
	top, bottom := fade(at(r.y, on, fill), amount if up else 0), fade(at(r.y + r.height, on, fill), 0 if up else amount)
	rl.DrawRectangleGradientEx(r, top, bottom, bottom, top)
}

// The dark screen behind the graph, lit from above.
display :: proc(r: rl.Rectangle) {
	area := on_pixels(r)
	rounded(area, theme.bg, MODULE_RADIUS)
	lit_part := rl.Rectangle{area.x, area.y, area.width, min(area.height, 150)}
	outer := perimeter(lit_part, MODULE_RADIUS)
	gradient(lit_part, outer[:], {theme.spot, theme.bg})
	outline(area, theme.border, MODULE_RADIUS)
}

// The light that a lit key throws on its panel.
glow :: proc(r: rl.Rectangle, radius: f32, color: rl.Color) {
	feather(on_pixels(r), radius, 12, fade(color, 0.4))
}

// Fades from the edge of `r` over `reach`: outwards, or inwards when it is negative, by no
// more than the radius. Light `from_above` fades towards the sides, and leaves out the lower half.
@(private="file")
feather :: proc(r: rl.Rectangle, radius, reach: f32, color: rl.Color, from_above := false) {
	BANDS, CORNER :: 4, 11 // points to a corner of a perimeter
	strength :: proc(color: rl.Color, band: int) -> rl.Color {
		left := 1 - f32(band) / BANDS
		return {color.r, color.g, color.b, u8(f32(color.a) * left * left)}
	}
	point :: proc(edge, outwards: rl.Vector2, away: f32, c: rl.Color, from_above: bool) {
		alpha := f32(c.a) * (max(-outwards.y, 0) if from_above else 1)
		rlgl.Color4ub(c.r, c.g, c.b, u8(alpha))
		p := edge + outwards * away
		rlgl.Vertex2f(p.x, p.y)
	}
	rlgl.SetTexture(rlgl.GetTextureIdDefault())
	rlgl.Begin(rlgl.QUADS)
	edge, outwards := perimeter(r, radius), directions()
	for band in 0 ..< BANDS {
		near, far := reach * f32(band) / BANDS, reach * f32(band + 1) / BANDS
		near_color, far_color := strength(color, band), strength(color, band + 1)
		if reach < 0 { near, far, near_color, far_color = far, near, far_color, near_color } // `far` is the outer ring
		for i := 0; i < len(edge); {
			// Every other point of a corner is enough for a soft edge.
			corner_end := i % CORNER == CORNER - 1
			next := (i + (1 if corner_end else 2)) % len(edge)
			point(edge[i], outwards[i], far, far_color, from_above)
			point(edge[i], outwards[i], near, near_color, from_above)
			point(edge[next], outwards[next], near, near_color, from_above)
			point(edge[next], outwards[next], far, far_color, from_above)
			i += 1 if corner_end else 2
		}
	}
	rlgl.End()
	rlgl.SetTexture(0)
}

// A soft shadow of `r`, which falls `drop` lower.
@(private="file")
cast_shadow :: proc(r: rl.Rectangle, radius, drop, reach, strength: f32) {
	area := on_pixels({r.x, r.y + drop, r.width, r.height})
	color := fade(rl.BLACK, strength)
	rounded(area, color, radius)
	feather(area, radius, reach, color)
}

// How far light and shadow reach in a narrow row. Further, they would smudge the edge of its module.
@(private="file") NARROW :: 3

// The light that the top edge of `area` catches on the panel above it.
@(private="file")
shine_above :: proc(area: rl.Rectangle, radius, reach, strength: f32) {
	feather({area.x, area.y - 1, area.width, area.height}, radius, min(reach, NARROW) if ui.narrow else reach, fade(rl.WHITE, strength), from_above = true)
}

// What a key does to the panel it sits in: light above it, a shadow below, a seam around it.
@(private="file")
seat :: proc(r: rl.Rectangle, radius: f32, down := false) {
	area := on_pixels(r)
	if !down { shine_above(area, radius, 9, theme.shine) }
	if ui.narrow { cast_shadow(r, radius, 1, NARROW, theme.shadow) } else { cast_shadow(r, radius, 2 if down else 4, 5 if down else 9, theme.shadow) }
	rounded(inset(area, -1.5, -1.5), fade(rl.BLACK, theme.seam), radius + 1.5)
}

// A raised control that is pressed, as opposed to a handle or a panel.
key :: proc(r: rl.Rectangle, fill: rl.Color, radius: f32, down := false) {
	seat(r, radius, down)
	raised(r, fill, radius, down)
}

// A key with a lamp behind it, hottest at its edge.
lamp_key :: proc(r: rl.Rectangle, radius: f32, down := false) {
	key(r, theme.accent_fill, radius, down)
	feather(on_pixels(r), radius, -6, rl.ColorLerp(theme.accent_fill, {255, 110, 0, 255}, theme.ember))
}

// A control that stands out from its panel, or is pushed into it while `down`. One that
// fills a frame casts no shadow, which would fall outside the frame.
raised :: proc(r: rl.Rectangle, fill: rl.Color, radius: f32, down := false, framed := false) {
	area := on_pixels(r)
	face, edge := [2]rl.Color{rl.ColorLerp(fill, rl.WHITE, theme.lift), rl.ColorLerp(fill, rl.BLACK, theme.drop)}, theme.edge
	if down {
		face = {rl.ColorLerp(fill, rl.BLACK, theme.drop * 1.4), rl.ColorLerp(fill, rl.BLACK, theme.drop * 0.5)}
		edge = edge.yx
	} else if !framed {
		rounded({area.x - 0.5, area.y + 1, area.width + 1, area.height + 1.5}, fade(rl.BLACK, theme.shadow), radius + 0.5)
	}
	t := 1 / ui.font_scale * math.round(ui.font_scale)
	outer, inner := perimeter(area, radius), perimeter(inset(area, t, t), radius - t)
	gradient(area, outer[:], face)
	rlgl.SetTexture(rlgl.GetTextureIdDefault())
	rlgl.Begin(rlgl.TRIANGLES)
	for a, i in outer { // after the whole face, whose slanted pieces would cover some of it
		next := (i + 1) % len(outer)
		vertex(a, area, edge); vertex(inner[i], area, edge); vertex(outer[next], area, edge)
		vertex(outer[next], area, edge); vertex(inner[i], area, edge); vertex(inner[next], area, edge)
	}
	rlgl.End()
	rlgl.SetTexture(0)
}

// A recess in the panel that holds a value or a choice.
sunken :: proc(r: rl.Rectangle, radius: f32, warm: f32 = 0) {
	area := on_pixels(r)
	shine_above(area, radius, min(area.height / 3, 7), theme.shine * 0.7)
	cast_shadow(r, radius, 1, min(area.height / 4, 4), theme.shadow * 0.6)
	raised(r, lit(theme.well, warm), radius, down = true)
	feather(area, radius, -min(radius, 5), fade(rl.BLACK, theme.shadow * 0.7)) // from its walls
}

// The fill of a control that is on, faint enough for a label in `tint` to stay readable.
tinted :: proc(tint: rl.Color) -> rl.Color { return rl.ColorLerp(theme.well, tint, theme.tint) }

// A small light, which glows while on.
lamp :: proc(centre: rl.Vector2, color: rl.Color, on: bool) {
	if on {
		rl.DrawCircleV(centre, 7.5, fade(color, 0.12))
		rl.DrawCircleV(centre, 5.5, fade(color, 0.22))
	}
	rl.DrawCircleV(centre, 3.2, color)
}

raised_disc :: proc(centre: rl.Vector2, radius: f32, fill: rl.Color, down := false) {
	raised({centre.x - radius, centre.y - radius, 2 * radius, 2 * radius}, fill, radius, down)
}

// A round handle with a dot in the colour of what it sets.
grip :: proc(centre: rl.Vector2, radius: f32, tint: rl.Color, warm: f32, down: bool) {
	cast_shadow({centre.x - radius, centre.y - radius, 2 * radius, 2 * radius}, radius, 2, 5, theme.shadow)
	raised_disc(centre, radius, lit(theme.cap, warm), down)
	rl.DrawCircleV(centre, max(radius * 0.28, 1.8), tint)
}

// `fill` as it looks under the pointer; see warmth.
lit :: proc(fill: rl.Color, warm: f32) -> rl.Color { return rl.ColorLerp(fill, theme.text, 0.08 * warm) }

// The handle of a slider, with a line at the exact value.
handle :: proc(at: f32, r: rl.Rectangle, tint: rl.Color, id: Id, hot: bool) {
	WIDTH :: 11
	x := snap(at)
	cap := rl.Rectangle{x - WIDTH / 2.0, r.y - 2, WIDTH, r.height + 4}
	warm := warmth(id, hot)
	if warm > 0 { rounded(inset(cap, -3, -3), fade(tint, 0.25 * warm), 6) }
	cast_shadow(cap, 3.5, 2, 6, theme.shadow)
	raised(cap, lit(theme.cap, warm), 3.5, ui.active == id)
	rounded({x - 1, cap.y + 4, 2, cap.height - 8}, tint, 1)
	for side in ([2]f32{-4, 3}) { rl.DrawRectangleRec({snap(x + side), cap.y + 7, 1, cap.height - 14}, fade(theme.text, 0.3)) } // ridges to hold it by
}

rule :: proc(x, y0, y1: f32) { rl.DrawRectangleRec({snap(x), y0, 1, y1 - y0}, theme.border) }

dotted :: proc(a, b: rl.Vector2, color: rl.Color) {
	length := rl.Vector2Distance(a, b)
	if length < 1 { return }
	step := (b - a) / length
	for at := f32(0); at < length; at += 5 { rl.DrawLineEx(a + step * at, a + step * min(at + 1.6, length), 1.2, color) }
}

fade :: proc(c: rl.Color, alpha: f32) -> rl.Color { return rl.Fade(c, alpha) }

inset :: proc(r: rl.Rectangle, x, y: f32) -> rl.Rectangle {
	return {r.x + x, r.y + y, r.width - 2 * x, r.height - 2 * y}
}

// ---- Interaction ----

hovered :: proc(r: rl.Rectangle) -> bool {
	if ui.blocked || ui.menu_open || ui.active != {} { return false }
	if !rl.CheckCollisionPointRec(rl.GetMousePosition(), r) { return false }
	ui.pointed = r
	return true
}

// True on release inside the widget that was pressed.
clicked :: proc(id: Id, r: rl.Rectangle) -> bool {
	if hovered(r) {
		ui.cursor = .POINTING_HAND
		if rl.IsMouseButtonPressed(.LEFT) { ui.active = id }
	}
	return ui.active == id && rl.IsMouseButtonReleased(.LEFT) && rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
}

// The background of a borderless control under the pointer or with its menu open, stronger
// while pressed. Drawn before the control's content.
highlight :: proc(id: Id, r: rl.Rectangle, radius: f32 = 6) -> (hot: bool) {
	down := ui.active == id
	hot = hovered(r) || down
	warm := warmth(id, hot || (ui.menu_open && ui.menu.owner == id))
	if warm > 0 { rounded(r, fade(theme.muted, 0.22 if down else 0.12 * warm), radius) }
	return
}

// Lightens or, while pressed, darkens a control that has its own fill.
tint_fill :: proc(id: Id, r: rl.Rectangle, radius: f32) {
	warm := warmth(id, hovered(r) || ui.active == id)
	if ui.active == id { rounded(r, fade(rl.BLACK, 0.12), radius) } else if warm > 0 { rounded(r, fade(rl.WHITE, 0.14 * warm), radius) }
}

// A round button. Only the circle itself reacts, not the corners around it.
// `glows` is for what keeps running while on.
round_button :: proc(id: Id, centre: rl.Vector2, radius: f32, on: bool, tint: rl.Color, tip: string, glows := false) -> (pressed: bool) {
	r := rl.Rectangle{centre.x - radius, centre.y - radius, 2 * radius, 2 * radius}
	inside := rl.CheckCollisionPointCircle(rl.GetMousePosition(), centre, radius)
	hot := (inside && hovered(r)) || ui.active == id
	if inside || ui.active == id { pressed = clicked(id, r) && inside }
	if hot { tooltip(tip) }
	t := lit_up(id, on)
	if glows { for spread in ([2]f32{5, 3}) { rl.DrawCircleV(centre, radius + spread, fade(tint, 0.12 * t)) } }
	key(r, lit(rl.ColorLerp(theme.field, tinted(tint), t), warmth(id, hot)), radius, ui.active == id)
	if t > 0 { outline(r, fade(tint, 0.55 * t), radius) }
	return
}

// Explains the control whose area was the last to pass `hovered`.
tooltip :: proc(s: string) { ui.tip, ui.tip_at = s, ui.pointed }

// A tip for a whole group. Called before its controls, so that their own tips replace it.
explain :: proc(area: rl.Rectangle, s: string) { if hovered(area) { tooltip(s) } }

@(private="file")
draw_tooltip :: proc() {
	DELAY :: 0.45
	GRACE :: 0.3 // moving on to the next control this soon needs no new delay
	showing := false
	if ui.tip != "" && !ui_typing() {
		now := rl.GetTime()
		if now - ui.tip_seen > GRACE { ui.tip_since = now }
		ui.tip_seen = now
		if rl.IsMouseButtonDown(.LEFT) { ui.tip_since = now + 1 } // out of the way of a click or drag
		showing = now - ui.tip_since >= DELAY
	}
	last := &ui.tip_drawn
	if showing {
		if last.text != ui.tip { set_string(&last.text, ui.tip) }
		last.at = ui.tip_at
	}
	glide(&ui.shown.tip, showing)
	if ui.shown.tip == 0 { return }
	w := min(math.ceil(text_width(last.text, .Small)) + 16, ui.width - 8) // rounding must not cut the text short
	// Beside its control, never on it.
	GAP, HEIGHT :: 7, 26
	at := last.at
	r := rl.Rectangle{at.x + (at.width - w) / 2, at.y + at.height + GAP, w, HEIGHT}
	r.x = snap(clamp(r.x, 4, ui.width - 4 - w))
	if r.y + r.height > ui.height - 4 { r.y = at.y - GAP - HEIGHT }
	emerge(ui.shown.tip)
	shadow(r, 6)
	raised(r, theme.card, 6)
	outline(r, theme.border, 6)
	text_fitted(inset(r, 8, 0), last.text, theme.text, .Small)
}

// A push button; `on` lights it in `tint`.
button :: proc(id: Id, r: rl.Rectangle, label: string, on := false, tint := rl.Color{}) -> bool {
	hot := hovered(r) || ui.active == id
	result := clicked(id, r)
	color := tint if (tint != {}) else theme.accent
	t := lit_up(id, on)
	key(r, lit(rl.ColorLerp(theme.field, tinted(color), t), warmth(id, hot)), 7, ui.active == id)
	if t > 0 { outline(r, fade(color, 0.55 * t), 7) }
	text_fitted(inset(r, 6, 0), label, rl.ColorLerp(theme.text, color, t), .Body, .Center)
	return result
}

// The single main action of a dialog.
primary_button :: proc(id: Id, r: rl.Rectangle, label: string, enabled := true) -> bool {
	if !enabled {
		raised(r, theme.card, 7)
		text(r, label, theme.faint, .Body, .Center)
		return false
	}
	result := clicked(id, r)
	lamp_key(r, 7, ui.active == id)
	tint_fill(id, r, 7)
	text(r, label, theme.accent_ink, .Body, .Center)
	return result
}

// The key under an icon that shows or hides something, while it is on.
lit_key :: proc(id: Id, r: rl.Rectangle, on: bool) {
	t := lit_up(id, on)
	if t == 0 { return }
	emerge(t)
	raised(r, tinted(theme.accent), FRAME_RADIUS, framed = true) // as high as a well of the same height, without a seat
}

// A borderless icon centred in `r`.
icon_button :: proc(id: Id, r: rl.Rectangle, i: Icon, tip := "", color := rl.Color{}, enabled := true, size: f32 = ICON_PX) -> bool {
	hot := hovered(r) || ui.active == id
	if hot && tip != "" { tooltip(tip) }
	centre := rl.Vector2{r.x + r.width / 2, r.y + r.height / 2}
	if !enabled { icon(centre, i, fade(theme.faint, 0.45), size); return false }
	result := clicked(id, r)
	highlight(id, r)
	tint := color if (color != {}) else rl.ColorLerp(theme.muted, theme.text, warmth(id, hot))
	icon(centre, i, tint, size)
	return result
}

sliding_switch :: proc(id: Id, track: rl.Rectangle, on, hot: bool) {
	t, warm, round := lit_up(id, on), warmth(id, hot), track.height / 2
	if warm > 0 { rounded(inset(track, -3, -3), fade(rl.ColorLerp(theme.muted, theme.accent, t), 0.25 * warm), round + 3) }
	if t < 1 { sunken(track, round) }
	if t > 0 { raised(track, rl.ColorLerp(theme.well, theme.accent, t), round, down = true) }
	raised_disc({track.x + round + (track.width - track.height) * t, track.y + round}, round * 0.75, rl.ColorLerp(theme.muted, theme.well, t))
}

toggle :: proc(id: Id, r: rl.Rectangle, value: ^bool, label: string) -> bool {
	hot := hovered(r) || ui.active == id
	changed := clicked(id, r)
	if changed { value^ = !value^ }
	W, H :: 30, 16
	sliding_switch(id, {r.x + r.width - W, r.y + (r.height - H) / 2, W, H}, value^, hot)
	text({r.x, r.y, r.width - W - 8, r.height}, label, theme.text)
	return changed
}

// A small switch before its label. Only these two react, not the rest of `r`.
SMALL_SWITCH :: 25 // with the gap after it
small_switch :: proc(id: Id, r: rl.Rectangle, value: ^bool, label, tip: string) -> bool {
	r := r
	r.width = min(r.width, SMALL_SWITCH + text_width(label))
	hot := hovered(r) || ui.active == id
	if hot { tooltip(tip) }
	changed := clicked(id, r)
	if changed { value^ = !value^ }
	sliding_switch(id, {r.x, r.y + (r.height - 12) / 2, 20, 12}, value^, hot)
	text({r.x + SMALL_SWITCH, r.y, r.width, r.height}, label)
	return changed
}

// ---- Segmented switch ----

FRAME_RADIUS :: 8

cell_id :: proc(id: Id, i: int) -> Id { return {id.name, id.index * 10 + i} }

// The back and highlights of a switch whose cells fill the frame `r`; the caller draws the
// contents. Every highlight is rounded. The one under the pointer continues behind the
// selected cell beside it, so that no gap shows between their corners.
// `selected` can lie outside the cells, for none. Returns the cells pressed and under the
// pointer, or -1.
switch_cells :: proc(id: Id, r: rl.Rectangle, cells: []rl.Rectangle, selected: int, tint: rl.Color) -> (pressed, hot: int) {
	pressed, hot = -1, -1
	chosen := selected >= 0 && selected < len(cells)
	sunken(r, FRAME_RADIUS)
	for cell, i in cells {
		if hovered(cell) || ui.active == cell_id(id, i) { hot = i }
		if clicked(cell_id(id, i), cell) { pressed = i }
	}
	for cell, i in cells {
		warm := warmth(cell_id(id, i), i == hot)
		if warm == 0 { continue }
		area := cell
		if chosen && i == selected - 1 { area.width += 2 * FRAME_RADIUS }
		if chosen && i == selected + 1 { area.x -= 2 * FRAME_RADIUS; area.width += 2 * FRAME_RADIUS }
		rounded(area, fade(theme.muted, 0.22 if ui.active == cell_id(id, i) else 0.12 * warm), FRAME_RADIUS)
	}
	if chosen {
		// Relative to the switch, so that it only slides to another choice and not with the layout.
		cell := cells[selected]
		at := ease({id, .State}, {cell.x - r.x, cell.width}, 0.3)
		cell.x, cell.width = r.x + at.x, at.y
		// Opaque, to hide what continues behind it.
		raised(cell, lit(tinted(tint), warmth(cell_id(id, selected), hot == selected)), FRAME_RADIUS, framed = true)
	}
	return
}

// Splits a frame into `count` equal cells.
even_cells :: proc(r: rl.Rectangle, count: int) -> []rl.Rectangle {
	cells := make([]rl.Rectangle, count, context.temp_allocator)
	width := r.width / f32(count)
	for &cell, i in cells { cell = {r.x + f32(i) * width, r.y, width, r.height} }
	return cells
}

segmented :: proc(id: Id, r: rl.Rectangle, selected: ^int, labels: []string, tint := rl.Color{}, enabled := true) -> (changed: bool) {
	color := tint if (tint != {}) else theme.accent
	total: f32
	for label in labels { total += text_width(label) }
	pad := (r.width - total) / f32(len(labels))
	cells := make([]rl.Rectangle, len(labels), context.temp_allocator)
	left, end := r.x, r.x
	for label, i in labels {
		end += text_width(label) + pad
		right := r.x + r.width if i == len(labels) - 1 else snap(end)
		cells[i] = {left, r.y, right - left, r.height}
		left = right
	}
	if enabled {
		pressed, hot := switch_cells(id, r, cells, selected^, color)
		if pressed >= 0 && pressed != selected^ { selected^ = pressed; changed = true }
		for label, i in labels { text(cells[i], label, color if i == selected^ else rl.ColorLerp(theme.muted, theme.text, warmth(cell_id(id, i), i == hot)), .Body, .Center) }
	} else {
		sunken(r, FRAME_RADIUS)
		for label, i in labels { text(cells[i], label, fade(theme.faint, 0.6), .Body, .Center) }
	}
	return
}

// ---- Dragging ----

Axis :: enum { Vertical, Horizontal }

// Moves `value` by `per_pixel` along the axis. A press alone never changes it,
// so a stray click cannot make the volume jump.
drag :: proc(id: Id, hit: rl.Rectangle, value: ^f64, lo, hi, per_pixel: f64, axis := Axis.Vertical) -> (changed: bool) {
	mouse := rl.GetMousePosition()
	if hovered(hit) {
		ui.cursor = .RESIZE_NS if axis == .Vertical else .RESIZE_EW
		if rl.IsMouseButtonPressed(.LEFT) {
			ui.active = id
			ui.press_pos = mouse
			ui.press_value = value^
		}
	}
	if ui.active != id { return false }
	ui.cursor = .RESIZE_NS if axis == .Vertical else .RESIZE_EW
	travel := f64(ui.press_pos.y - mouse.y) if axis == .Vertical else f64(mouse.x - ui.press_pos.x)
	if travel == 0 && value^ == ui.press_value { return false }
	if rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT) { travel *= 0.1 }
	next := clamp(ui.press_value + travel * per_pixel, lo, hi)
	changed = next != value^
	if ui.frozen && changed { ui.refused = true; return false }
	value^ = next
	return
}

// A level slider drawn as a rising wedge of bars.
wedge :: proc(id: Id, r: rl.Rectangle, value: ^f64, lo, hi: f64, tint: rl.Color) -> bool {
	changed := drag(id, inset(r, -6, -4), value, lo, hi, (hi - lo) / f64(r.width), .Horizontal)
	t := f32(clamp((value^ - lo) / (hi - lo), 0, 1))
	// Whole screen pixels, so that every bar and gap is as wide as the next.
	pitch, bar, left, bottom := snap(3), snap(1.6), snap(r.x), snap(r.y + r.height)
	for x := f32(0); x < r.width; x += pitch {
		h := snap(3 + (r.height - 3) * x / r.width)
		rl.DrawRectangleRec({left + x, bottom - h, bar, h}, tint if x <= t * r.width else theme.border)
	}
	handle(r.x + t * r.width, r, tint, id, hovered(inset(r, -6, -4)) || ui.active == id)
	return changed
}

// A slider over a ruler.
ruler :: proc(id: Id, r: rl.Rectangle, value: ^f64, lo, hi: f64, tint: rl.Color, enabled := true) -> (changed: bool) {
	if enabled { changed = drag(id, inset(r, -6, -4), value, lo, hi, (hi - lo) / f64(r.width), .Horizontal) }
	mid, line := snap(r.y + r.height / 2), snap(1)
	color := fade(theme.muted, 0.7 if enabled else 0.35)
	rl.DrawRectangleRec({r.x, mid, r.width, line}, color)
	STEPS :: 36
	every := 1 if r.width / STEPS >= 3 else 3 // marks any closer would run together
	for i := 0; i <= STEPS; i += every {
		h := f32(10) if i % 12 == 0 else (6 if i % 6 == 0 else 4)
		rl.DrawRectangleRec({snap(r.x + r.width * f32(i) / STEPS), mid - h / 2, line, h}, color)
	}
	x := r.x + r.width * f32(clamp((value^ - lo) / (hi - lo), 0, 1))
	if enabled {
		handle(x, inset(r, 0, 1), tint, id, hovered(inset(r, -6, -4)) || ui.active == id)
	} else { // only a pointer, because there is nothing to hold
		rounded({snap(x) - 1, r.y + 1, 2, r.height - 2}, theme.muted, 1)
	}
	return
}

// ---- Number field: drag to adjust, click to type ----

Number_Format :: enum { Hertz, Decibels, Plain, Percent, Count, Signed_DB, Octave_Slope, Limit_DB, Milliseconds, Loudness }

format_number :: proc(v: f64, format: Number_Format) -> string {
	switch format {
	case .Hertz:
		return fmt.tprintf("%.2f kHz", v / 1000) if v >= 1000 else fmt.tprintf("%.0f Hz", v)
	case .Decibels:
		shown := math.round(v * 10) / 10
		if shown == 0 { return "0.0 dB" }
		return fmt.tprintf("%s%.1f dB", "+" if shown > 0 else "−", abs(shown))
	case .Signed_DB:
		shown := math.round(v * 100) / 100
		if shown == 0 { return "0.00 dB" }
		return fmt.tprintf("%s%.2f dB", "+" if shown > 0 else "−", abs(shown))
	case .Plain:
		return fmt.tprintf("%.2f", v)
	case .Count:
		return fmt.tprintf("%.0f", v)
	case .Percent:
		return fmt.tprintf("%.0f %%", v)
	case .Milliseconds:
		return fmt.tprintf("%.2f ms", v)
	case .Loudness: // always below 0
		return fmt.tprintf("−%.0f LUFS", abs(v))
	case .Limit_DB: // both ways
		return fmt.tprintf("±%.1f dB", v)
	case .Octave_Slope:
		shown := math.round(v * 100) / 100
		if shown == 0 { return "0.00 dB/oct" }
		return fmt.tprintf("%s%.2f dB/oct", "+" if shown > 0 else "−", abs(shown))
	}
	return ""
}

// Right-aligned numbers end NUMBER_PAD before the edge, clear of the rounded corner.
NUMBER_PAD :: 6

// `boxed` fields keep a background; the others show one under the pointer only.
number_field :: proc(id: Id, r: rl.Rectangle, value: ^f64, lo, hi: f64, format: Number_Format, color := rl.Color{}, enabled := true, boxed := true, align := Align.Center) -> (changed: bool) {
	inner := inset(r, NUMBER_PAD, 0) if align != .Center else r
	if !enabled {
		quantity(inner, format_number(value^, format), theme.muted, align)
		return false
	}
	if ui.edit == id {
		ui.edit_seen = true
		rounded(r, theme.field)
		outline(r, theme.accent, 6, 1.5)
		return edit_text(r, inner, align, value, lo, hi)
	}

	hot := hovered(r)
	if hot {
		ui.cursor = .RESIZE_NS
		if rl.IsMouseButtonPressed(.LEFT) {
			ui.active = id
			ui.press_pos = rl.GetMousePosition()
			ui.press_value = value^
			ui.dragged = false
		}
	}
	if ui.active == id {
		ui.cursor = .RESIZE_NS
		travel := f64(ui.press_pos.y - rl.GetMousePosition().y)
		if abs(travel) >= 3 { ui.dragged = true }
		if ui.dragged {
			if rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT) { travel *= 0.1 }
			next := ui.press_value + travel * 0.1
			if format == .Hertz { next = ui.press_value * math.exp(travel * 0.01) }
			next = clamp(next, lo, hi)
			changed = next != value^
			if ui.frozen && changed { ui.refused, changed = true, false } else { value^ = next }
		} else if rl.IsMouseButtonReleased(.LEFT) {
			ui.edit = id
			ui.edit_seen = true
			ui.edit_fresh = true
			initial := fmt.bprintf(ui.edit_buffer[:], "%.0f" if format == .Hertz || format == .Count || format == .Percent else "%.2f", value^)
			ui.edit_len = len(initial)
		}
	}
	if boxed { sunken(r, 6, warmth(id, hot || ui.active == id)) } else { highlight(id, r) }
	quantity(inner, format_number(value^, format), color, align)
	return
}

// ---- Knob ----

Knob_Scale :: enum { Linear, Logarithmic }

// `origin` is the value the lit arc grows from.
knob :: proc(id: Id, centre: rl.Vector2, radius: f32, value: ^f64, lo, hi, origin: f64, scale: Knob_Scale, tint: rl.Color) -> (changed: bool) {
	position :: proc(v, lo, hi: f64, scale: Knob_Scale) -> f64 {
		return math.ln(v / lo) / math.ln(hi / lo) if scale == .Logarithmic else (v - lo) / (hi - lo)
	}
	t := position(value^, lo, hi, scale)
	hit := rl.Rectangle{centre.x - radius - 4, centre.y - radius - 4, 2 * radius + 8, 2 * radius + 8}
	hot := hovered(hit) || ui.active == id
	if drag(id, hit, &t, 0, 1, 0.005) {
		value^ = lo * math.pow(hi / lo, t) if scale == .Logarithmic else lo + t * (hi - lo)
		changed = true
	}
	START, SPAN :: 135.0, 270.0 // degrees clockwise from three o'clock
	at :: proc(centre: rl.Vector2, degrees, distance: f32) -> rl.Vector2 {
		a := math.to_radians(degrees)
		return centre + {math.cos(a), math.sin(a)} * distance
	}
	arc :: proc(centre: rl.Vector2, radius, a, b: f32, color: rl.Color) {
		WIDTH :: 3
		// In steps of a few degrees; slivers on a short arc would look speckled.
		rl.DrawRing(centre, radius - WIDTH, radius, min(a, b), max(a, b), i32(abs(b - a) / 5) + 1, color)
		for end in ([2]f32{a, b}) { rl.DrawCircleV(at(centre, end, radius - WIDTH / 2.0), WIDTH / 2.0, color) }
	}
	angle := f32(START + SPAN * t)
	from  := f32(START + SPAN * position(origin, lo, hi, scale))
	seat({centre.x - radius, centre.y - radius, 2 * radius, 2 * radius}, radius)
	rl.DrawCircleV(centre, radius + 0.5, theme.well)
	arc(centre, radius, START, START + SPAN, theme.line)
	TICKS :: 10 // in the middle and at the ends longer
	for i in 0 ..= TICKS {
		degrees := START + SPAN * f32(i) / TICKS
		long := i % (TICKS / 2) == 0
		rl.DrawLineEx(at(centre, degrees, radius + 2.5), at(centre, degrees, radius + (5.5 if long else 4.5)), 1, theme.muted if long else theme.faint)
	}
	warm := warmth(id, hot)
	rl.DrawRing(centre, radius - 5, radius + 2, min(from, angle), max(from, angle), i32(abs(angle - from) / 5) + 1, fade(tint, 0.15 + 0.15 * warm))
	arc(centre, radius, from, angle, tint)
	cap := radius - 6
	raised_disc(centre, cap, lit(theme.knob, warm), ui.active == id)
	rl.DrawLineEx(at(centre, angle, cap * 0.4), at(centre, angle, cap - 2), 2, theme.text)
	return
}

Text_Input :: struct { buffer: [64]u8, length: int }

text_input_string :: proc(input: ^Text_Input) -> string { return string(input.buffer[:input.length]) }

// The one text field of a dialog, which has the keyboard while the dialog shows.
text_input :: proc(r: rl.Rectangle, input: ^Text_Input, hint: string) -> (changed: bool) {
	insert :: proc(input: ^Text_Input, r: rune) -> bool {
		encoded, size := utf8.encode_rune(r)
		if r < ' ' || input.length + size > len(input.buffer) { return false }
		copy(input.buffer[input.length:], encoded[:size])
		input.length += size
		return true
	}
	if !ui.blocked {
		for ch := rl.GetCharPressed(); ch != 0; ch = rl.GetCharPressed() { changed |= insert(input, ch) }
		control := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
		if control && rl.IsKeyPressed(.V) {
			for ch in string(rl.GetClipboardText()) { changed |= insert(input, ch) }
		}
		if (rl.IsKeyPressed(.BACKSPACE) || rl.IsKeyPressedRepeat(.BACKSPACE)) && input.length > 0 {
			_, size := utf8.decode_last_rune(input.buffer[:input.length])
			input.length = 0 if control else input.length - size
			changed = true
		}
	}
	sunken(r, 7)
	outline(r, theme.accent, 7, 1.5)
	icon({r.x + 18, r.y + r.height / 2}, .Search, theme.muted)
	content := text_input_string(input)
	inner := rl.Rectangle{r.x + 36, r.y, r.width - 46, r.height}
	if content == "" { text(inner, hint, theme.faint) } else { text(inner, content) }
	if int(rl.GetTime() * 2) % 2 == 0 {
		rl.DrawRectangleRec({inner.x + (text_width(content) if content != "" else 0) + 1, r.y + 8, 1.5, r.height - 16}, theme.accent)
	}
	return
}

@(private="file")
edit_text :: proc(r, inner: rl.Rectangle, align: Align, value: ^f64, lo, hi: f64) -> (changed: bool) {
	for ch := rl.GetCharPressed(); ch != 0; ch = rl.GetCharPressed() {
		if !strings.contains_rune("0123456789.,-+kK", ch) { continue }
		if ui.edit_fresh { ui.edit_len = 0; ui.edit_fresh = false }
		if ui.edit_len < len(ui.edit_buffer) {
			ui.edit_buffer[ui.edit_len] = '.' if ch == ',' else u8(ch)
			ui.edit_len += 1
		}
	}
	if rl.IsKeyPressed(.BACKSPACE) || rl.IsKeyPressedRepeat(.BACKSPACE) {
		ui.edit_len = 0 if ui.edit_fresh else max(ui.edit_len - 1, 0)
		ui.edit_fresh = false
	}

	content := string(ui.edit_buffer[:ui.edit_len])
	width := text_width(content)
	left := inner.x // where the number stands when it is not edited
	switch align {
	case .Left:
	case .Center: left += (inner.width - width) / 2
	case .Right:  left += inner.width - width
	}
	if ui.edit_fresh && ui.edit_len > 0 {
		rl.DrawRectangleRec({left - 2, r.y + 5, width + 4, r.height - 10}, fade(theme.accent, 0.3))
	} else if int(rl.GetTime() * 2) % 2 == 0 {
		rl.DrawRectangleRec({left + width + 1, r.y + 6, 1.5, r.height - 12}, theme.accent)
	}
	text(inner, content, theme.text, .Body, align)

	if rl.IsKeyPressed(.ESCAPE) { ui.edit = {}; return false }
	outside := rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(rl.GetMousePosition(), r)
	if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) || rl.IsKeyPressed(.TAB) || outside {
		ui.edit = {}
		if ui.edit_fresh { return false }
		scale := 1.0
		if strings.has_suffix(content, "k") || strings.has_suffix(content, "K") {
			content = content[:len(content) - 1]
			scale = 1000
		}
		// Unreadable input leaves the old value in place.
		if number, ok := strconv.parse_f64(content); ok {
			value^ = clamp(number * scale, lo, hi)
			return true
		}
	}
	return false
}

// ---- Drop-down menu ----

// Opens a menu below (or above) `r` when it is pressed; the caller draws the control.
// Returns the chosen item in the frame after it was clicked, otherwise -1.
menu :: proc(id: Id, r: rl.Rectangle, items: []string, right_align := false, selected := -1, divider := 0, bins := 0) -> (choice: int, opened, hot: bool) {
	choice = -1
	if ui.menu_result_of == id {
		choice = ui.menu_result
		ui.menu_result_of = {}
	}
	hot = hovered(r) || ui.active == id || (ui.menu_open && ui.menu.owner == id)
	if clicked(id, r) {
		ui.menu_open = true
		ui.menu_scroll = 0
		ui.shown.menu = 0
		opened = true
		ui.menu.owner = id
	}
	if (ui.menu_open || ui.shown.menu > 0) && ui.menu.owner == id { // also on its way out
		ui.menu_seen = true
		ui.menu.anchor = r
		ui.menu.items = items
		ui.menu.right_aligned = right_align
		ui.menu.selected = selected
		ui.menu.divider = divider
		ui.menu.bins = bins
	}
	return
}

// `lead` is the space before the text; the caller may draw there afterwards.
dropdown :: proc(id: Id, r: rl.Rectangle, current: string, items: []string, boxed := false, color := rl.Color{}, lead: f32 = 8, divider := 0, bins := 0) -> (choice: int, opened: bool) {
	selected := -1
	for item, i in items { if item == current { selected = i } }
	hot: bool
	choice, opened, hot = menu(id, r, items, selected = selected, divider = divider, bins = bins)
	warm := warmth(id, hot)
	if boxed {
		sunken(r, 7, warm)
	} else if warm > 0 {
		rounded(r, fade(theme.muted, 0.12 * warm))
	}
	area := rl.Rectangle{r.x + lead, r.y, r.width - lead - 24, r.height}
	text_fitted(area, current, color)
	if hot && !ui.menu_open && text_width(current) > area.width { tooltip(current) }
	icon({r.x + r.width - 13, r.y + r.height / 2}, .Chevron_Down, theme.muted, 14)
	return
}

@(private="file")
menu_draw :: proc() {
	if !ui.menu_seen { return }
	glide(&ui.shown.menu, ui.menu_open)
	if ui.shown.menu == 0 { return }
	ROW :: 32
	a := ui.menu.anchor
	width := a.width
	WIDEST :: 480 // file names can be longer than the window
	TICK :: 24 // room for the tick after the selected item
	BIN :: 28
	has_bin :: proc(i: int) -> bool { return ui.menu.bins > 0 && i >= ui.menu.bins }
	for item, i in ui.menu.items { width = max(width, min(text_width(item) + 32 + (TICK if i == ui.menu.selected else 0) + (BIN if has_bin(i) else 0), WIDEST)) }
	x := a.x + (a.width - width if ui.menu.right_aligned else 0)
	r := rl.Rectangle{clamp(x, 4, ui.width - width - 4), a.y + a.height + 4, width, f32(len(ui.menu.items)) * ROW + 8}
	below, above := ui.height - r.y - 4, a.y - 8
	overflow := max(r.height - max(below, above), 0)
	r.height -= overflow
	slide := 8 * (1 - ui.shown.menu) // away from its button
	if r.height > below { r.y = a.y - 4 - r.height + slide } else { r.y -= slide }
	emerge(ui.shown.menu)
	wheel := rl.GetMouseWheelMove() if ui.menu_open else 0
	ui.menu_scroll = clamp(ui.menu_scroll - wheel * ROW * 2, 0, overflow)
	shadow(r, 9)
	rounded(r, theme.card, 9)
	outline(r, theme.border, 9)
	mouse := rl.GetMousePosition()
	list := inset(r, 0, 4)
	SCROLL :: Id{"menu-scroll", 0}
	on_bar := overflow > 0 && (ui.active == SCROLL || rl.CheckCollisionPointRec(mouse, scroll_bar_area(r.x + r.width - 6, list.y, list.height)))
	rl.BeginScissorMode(i32(list.x), i32(list.y), i32(list.width), i32(list.height))
	for item, i in ui.menu.items {
		row := rl.Rectangle{r.x + 4, list.y + f32(i) * ROW - ui.menu_scroll, r.width - 8, ROW}
		if row.y + ROW < list.y || row.y > list.y + list.height { continue }
		hot := ui.menu_open && !on_bar && rl.CheckCollisionPointRec(mouse, row) && rl.CheckCollisionPointRec(mouse, list)
		if warm := warmth({"menu-row", i}, hot); warm > 0 { rounded(row, fade(theme.muted, 0.16 * warm), 5) } // not in the colour of the ticked item
		bin := rl.Rectangle{row.x + row.width - BIN - 6, row.y, BIN, ROW}
		on_bin := hot && has_bin(i) && rl.CheckCollisionPointRec(mouse, bin)
		if hot {
			ui.cursor = .POINTING_HAND
			if rl.IsMouseButtonPressed(.LEFT) {
				ui.menu_result, ui.menu_binned = i, on_bin
				ui.menu_result_of = ui.menu.owner
			}
		}
		if i > 0 && i == ui.menu.divider { rl.DrawRectangleRec({row.x + 12, snap(row.y), row.width - 24, 1}, theme.border) }
		label := inset(row, 12, 0)
		if has_bin(i) {
			icon({bin.x + BIN / 2, row.y + ROW / 2}, .Trash, rl.ColorLerp(theme.faint, theme.danger, warmth({"menu-bin", i}, on_bin)), 14)
			label.width -= BIN
		}
		if i == ui.menu.selected {
			icon({label.x + label.width - 6, row.y + ROW / 2}, .Check, theme.accent, 14)
			label.width -= TICK
			text_fitted(label, item, theme.accent)
		} else {
			text_fitted(label, item)
		}
	}
	if overflow > 0 {
		scroll_bar(SCROLL, r.x + r.width - 6, list.y, list.height, overflow, &ui.menu_scroll, in_menu = true)
	}
	rl.EndScissorMode()
	if (rl.IsMouseButtonPressed(.LEFT) && !on_bar) || rl.IsKeyPressed(.ESCAPE) { ui.menu_open = false }
}

shadow :: proc(r: rl.Rectangle, radius: f32) {
	cast_shadow(r, radius, 8, 24, theme.float)
}

// ---- Dialogs ----

// The open dialog, or the last one on its way out, which takes no input any more.
draw_dialog :: proc(w, h: f32) {
	open, shown := app.dialog != .None, &ui.shown
	if open && ui.dialog != app.dialog { ui.dialog, shown.dialog = app.dialog, 0 }
	glide(&shown.scrim, open)
	glide(&shown.dialog, open)
	if shown.scrim == 0 { ui.dialog = .None; return }
	rl.DrawRectangleRec({0, 0, w, h}, fade(theme.bg, (1 if ui.dialog == .Blind else 0.6) * shown.scrim)) // the meters behind the blind test would tell
	ui.blocked = !open
	defer ui.blocked = false
	emerge(shown.dialog, {w / 2, h / 2}, 0.95)
	switch ui.dialog {
	case .None:
	case .Auto_EQ:        draw_auto_eq_dialog(w, h)
	case .Crossfeed:      draw_crossfeed_dialog(w, h)
	case .Engine:         draw_engine_dialog(w, h)
	case .Settings:       draw_settings_dialog(w, h)
	case .Stereo_Import:  draw_stereo_import_dialog(w, h)
	case .Setup:          draw_setup_dialog(w, h)
	case .Shortcuts:      draw_shortcuts_dialog(w, h)
	case .Replace_WAV:    draw_replace_wav_dialog(w, h)
	case .Mixer:          draw_mixer_dialog(w, h)
	case .Hot_Keys:       draw_hot_keys_dialog(w, h)
	case .Phone:          draw_phone_dialog(w, h)
	case .Plugins:        draw_plugins_dialog(w, h)
	case .App_Presets:    draw_app_presets_dialog(w, h)
	case .Blind:          draw_blind_dialog(w, h)
	case .Headphones:     draw_headphones_dialog(w, h)
	case .Balance:        draw_balance_dialog(w, h)
	case .About:          draw_about_dialog(w, h)
	case .Restore:        draw_restore_dialog(w, h)
	case .Delete_Preset:  draw_delete_preset_dialog(w, h)
	}
}

dialog_frame :: proc(title: string, w, h, cw, ch: f32) -> rl.Rectangle {
	TITLE :: 41
	r := rl.Rectangle{(w - cw) / 2, (h - ch) / 2, cw, ch}
	shadow(r, 14)
	raised(r, theme.card, 14)
	module_head(r, TITLE, 14)
	outline(r, theme.border, 14)
	text({r.x + 20, r.y, r.width - 40, TITLE}, title, theme.text, .Title)
	return r
}

@(private="file")
draw_crossfeed_dialog :: proc(w, h: f32) {
	r := dialog_frame("Crossfeed", w, h, 500, 278)
	y := r.y + 50
	explain({r.x + 20, y, r.width - 40, 30}, "Lets each ear hear a little of the other side, as with speakers")
	toggle({"cf-on", 0}, {r.x + 20, y, r.width - 40, 30}, &app.monitor.crossfeed, "Enable crossfeed")
	y += 44
	presets := []string{"Jan Meier", "Chu Moy", "Custom"}
	selected := 2
	if abs(app.monitor.cutoff_hz - 650) < 1 && abs(app.monitor.feed_db + 9.5) < 0.1 { selected = 0 }
	if abs(app.monitor.cutoff_hz - 700) < 1 && abs(app.monitor.feed_db + 6) < 0.1 { selected = 1 }
	explain({r.x + 20, y, r.width - 40, 36}, "Two ready-made settings, or your own values below")
	if segmented({"cf-preset", 0}, {r.x + 20, y, r.width - 40, 36}, &selected, presets) {
		switch selected {
		case 0: app.monitor.cutoff_hz, app.monitor.feed_db = 650, -9.5
		case 1: app.monitor.cutoff_hz, app.monitor.feed_db = 700, -6
		}
	}
	y += 56
	explain({r.x + 20, y, 220, 54}, "Below this the two sides blend, above it they stay apart")
	text({r.x + 20, y, 200, 18}, "Cutoff", theme.muted, .Small)
	if number_field({"cf-cutoff", 0}, {r.x + 20, y + 20, 220, 34}, &app.monitor.cutoff_hz, 300, 2000, .Hertz) {}
	explain({r.x + 260, y, 220, 54}, "How loud the other side is beside the ear's own. Closer to 0 blends more")
	text({r.x + 260, y, 200, 18}, "Opposite / direct", theme.muted, .Small)
	if number_field({"cf-feed", 0}, {r.x + 260, y + 20, 220, 34}, &app.monitor.feed_db, -15, -1, .Decibels) {}
	if primary_button({"cf-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Done") { app.dialog = .None }
}

// The title of a group of settings, with a line to the end of the row.
section :: proc(r: rl.Rectangle, title: string) {
	text(r, title, theme.muted, .Small)
	left := r.x + text_width(title, .Small) + 12
	rl.DrawRectangleRec({left, snap(r.y + r.height / 2), r.x + r.width - left, 1}, theme.border)
}

// Everything about playback that is set once and then left alone.
@(private="file")
draw_settings_dialog :: proc(w, h: f32) {
	r := dialog_frame("Settings", w, h, 556, 650)
	x, y, width := r.x + 20, r.y + 48, r.width - 40
	section({x, y, width, 28}, "Devices")
	y += 32
	exclusive := app.output_config.exclusive
	if toggle({"exclusive", 0}, {x, y, width, 30}, &exclusive, "Exclusive mode") {
		config := app.output_config
		config.exclusive, config.factor = exclusive, 1
		configure_output(config)
	}
	y += 28
	text({x, y, width, 18}, "Bypasses the Windows mixer. Other apps cannot use the device.", theme.muted, .Small)
	y += 32
	explain({x, y, width, 32}, "A longer filter cuts off more sharply but delays the sound more")
	text({x, y, 140, 32}, "Upsampling filter")
	names := filter_labels()
	if choice, _ := dropdown({"filter", 0}, {x + 140, y, width - 140, 32}, names[int(app.output_config.filter)], names, boxed = true); choice >= 0 {
		config := app.output_config
		config.filter = audio.Filter_Length(choice)
		configure_output(config)
	}
	y += 46
	explain({x, y, width, 30}, "Sends apps to EQ while it runs, and back to your device afterwards")
	if toggle({"route", 0}, {x, y, width, 30}, &app.route, "Set the Windows output automatically") {
		if app.route { route_apply() } else { route_restore() }
	}
	y += 36
	background := !app.close_quits
	explain({x, y, width, 30}, "Closing the window only hides it. The icon beside the clock opens the mixer and EQ; to quit, right-click that icon or press Ctrl+Q")
	if toggle({"background", 0}, {x, y, width, 30}, &background, "Keep running when the window is closed") { app.close_quits = !background }
	y += 38
	section({x, y, width, 28}, "Sound")
	y += 32
	explain({x, y, width, 30}, "How far Dim turns the volume down")
	text({x, y, 200, 30}, "Dim by")
	number_field({"dim-level", 0}, {r.x + r.width - 20 - 88, y + 1, 88, 28}, &app.monitor.dim_db, -40, -3, .Decibels)
	y += 36
	explain({x, y, width, 30}, "Turns down only what is louder than this, for films and ads at night. Music is often around -10 LUFS, speech around -23")
	toggle({"night", 0}, {x, y, width, 30}, &app.monitor.night, "Night mode: limit the loudness (N)")
	if app.monitor.night { number_field({"night-limit", 0}, {x + width - 132, y + 1, 88, 28}, &app.monitor.night_lufs, -50, -10, .Loudness) } // after the switch, as below
	y += 36
	explain({x, y, width, 30}, "Below the volume shown here, adds the bass and treble that ears lose as it gets quieter. Kept for each output")
	if toggle({"fuller", 0}, {x, y, width, 30}, &app.monitor.fuller, "Fuller sound at low volume") && app.monitor.fuller { app.monitor.normal_db = app.volume_db }
	if app.monitor.fuller { number_field({"normal-volume", 0}, {x + width - 132, y + 1, 88, 28}, &app.monitor.normal_db, -80, 0, .Decibels) } // after the switch, which covers the row
	y += 36
	explain({x, y, width, 30}, "Fades the sound out over the last minute, then mutes it")
	text({x, y, 200, 30}, "Sleep timer")
	draw_sleep_menu({x + width - 132, y + 1, 132, 28})
	y += 36
	explain({x, y, width, 30}, "Holds a speaker back that is closer than the other: 1 ms for every 34 cm. Kept for each output")
	text({x, y, 200, 30}, "Delay, left and right")
	for &ms, side in app.monitor.delay_ms { number_field({"delay", side}, {x + width - f32(2 - side) * 94 + 6, y + 1, 88, 28}, &ms, 0, audio.MAX_DELAY_MS, .Milliseconds) }
	y += 36
	explain({x, y, width, 30}, "Turns the waveform of both channels upside down, at the same level")
	toggle({"invert", 0}, {x, y, width, 30}, &app.monitor.invert, "Invert polarity")
	y += 34
	section({x, y, width, 28}, "Export")
	y += 32
	headroom := !app.export_without_headroom
	explain({x, y, width, 30}, "On: saved presets are turned down as far as Auto and AHR do now. Off: only by your trim")
	if toggle({"export-headroom", 0}, {x, y, width, 30}, &headroom, "Include Auto and AHR in exported preamp") { app.export_without_headroom = !headroom }
	y = r.y + r.height - 52
	if button({"settings-crossfeed", 0}, {x, y, 97, 36}, "Crossfeed…") { app.dialog = .Crossfeed }
	if button({"settings-shortcuts", 0}, {x + 105, y, 97, 36}, "Shortcuts…") { app.dialog = .Shortcuts }
	if button({"settings-phone", 0}, {x + 210, y, 97, 36}, "Phone…") { app.dialog = .Phone }
	if button({"settings-about", 0}, {x + 315, y, 97, 36}, "About…", on = updates_available() != nil) { open_about() }
	if primary_button({"settings-close", 0}, {x + 420, y, 96, 36}, "Done") { app.dialog = .None }
}
