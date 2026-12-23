package main

import "core:math"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

// The icons of other programs, read from their files once and kept.

foreign import user32 "system:User32.lib"
foreign import gdi32 "system:Gdi32.lib"

@(private="file", default_calling_convention="system")
foreign user32 {
	PrivateExtractIconsW :: proc(file: win.LPCWSTR, index, width, height: i32, icons: ^win.HICON, ids: ^u32, count, flags: u32) -> u32 ---
	DrawIconEx           :: proc(dc: win.HDC, x, y: i32, icon: win.HICON, width, height: i32, step: u32, brush: win.HBRUSH, flags: u32) -> win.BOOL ---
}

@(private="file", default_calling_convention="system")
foreign gdi32 {
	GdiFlush :: proc() -> win.BOOL ---
}

@(private="file") App_Icon :: struct { texture: rl.Texture2D, pixels: i32 } // without a texture when the program has none
@(private="file") app_icons: map[string]App_Icon // by path, owned

// Draws `other` when the program has no icon or Windows does not tell its file.
draw_app_icon :: proc(path: string, r: rl.Rectangle, other: Icon, tint := rl.WHITE) {
	pixels := i32(math.round(r.width * ui.font_scale)) // read at the size it is drawn, which Windows does best
	found, known := app_icons[path]
	if path != "" && (!known || found.pixels != pixels) {
		if found.texture.id != 0 { rl.UnloadTexture(found.texture) }
		found = {load_app_icon(path, pixels), pixels}
		app_icons[path if known else strings.clone(path)] = found
	}
	if found.texture.id == 0 { icon({r.x + r.width / 2, r.y + r.height / 2}, other, theme.muted); return }
	size := f32(pixels)
	rl.DrawTexturePro(found.texture, {0, 0, size, size}, {snap(r.x), snap(r.y), size / ui.font_scale, size / ui.font_scale}, {}, 0, tint)
}

@(private="file")
load_app_icon :: proc(path: string, size: i32) -> (texture: rl.Texture2D) {
	handle: win.HICON
	if count := PrivateExtractIconsW(win.utf8_to_wstring(path), 0, size, size, &handle, nil, 1, 0); count != 1 || handle == nil { return }
	defer win.DestroyIcon(handle)

	info := win.BITMAPINFO{bmiHeader = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = size, biHeight = -size, biPlanes = 1, biBitCount = 32}} // from the top down
	dc := win.CreateCompatibleDC(nil)
	if dc == nil { return }
	defer win.DeleteDC(dc)
	bits: win.PVOID
	bitmap := win.CreateDIBSection(dc, &info, win.DIB_RGB_COLORS, &bits, nil, 0)
	if bitmap == nil { return }
	defer win.DeleteObject(win.HGDIOBJ(bitmap))
	before := win.SelectObject(dc, win.HGDIOBJ(bitmap))
	defer win.SelectObject(dc, before)

	// Old icons have a mask and new ones an alpha channel. Drawn on black and on white, both show
	// how much of the background they let through.
	drawn := ([^][4]u8)(bits)[:size * size] // blue, green, red
	on_black := make([][4]u8, len(drawn), context.temp_allocator)
	if !DrawIconEx(dc, 0, 0, handle, size, size, 0, nil, DI_NORMAL) { return }
	GdiFlush()
	copy(on_black, drawn)
	slice.fill(drawn, [4]u8{255, 255, 255, 255})
	if !DrawIconEx(dc, 0, 0, handle, size, size, 0, nil, DI_NORMAL) { return }
	GdiFlush()
	image := make([]rl.Color, len(drawn), context.temp_allocator)
	for &pixel, i in image { pixel = icon_pixel(on_black[i], drawn[i]) }
	return rl.LoadTextureFromImage({data = raw_data(image), width = size, height = size, mipmaps = 1, format = .UNCOMPRESSED_R8G8B8A8})
}

@(private="file") DI_NORMAL :: 3

// The colour and alpha of what gave these results on black and on white.
@(private="file")
icon_pixel :: proc(black, white: [4]u8) -> rl.Color {
	alpha := 255 - clamp(int(white[1]) - int(black[1]), 0, 255)
	if alpha == 0 { return {} }
	part :: proc(v: u8, alpha: int) -> u8 { return u8(min(int(v) * 255 / alpha, 255)) }
	return {part(black[2], alpha), part(black[1], alpha), part(black[0], alpha), u8(alpha)}
}
