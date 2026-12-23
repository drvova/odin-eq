package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import rl "vendor:raylib"
import "vendor:raylib/rlgl"

import "audio"
import "dsp"

NODE_RADIUS :: 10
SELECTED_RADIUS :: 13
Q_ARROW_OFFSET :: 34 // pixels horizontally from the node

Graph :: struct {
	range_db:     f64,
	range_shown:  f64, // on its way to range_db
	drag_offset:  rl.Vector2,
	dragging:     bool,
	q_dragging:   bool,
	q_press_x:    f32,
	q_press_q:    f64,
	last_press:   f64,
	last_pos:     rl.Vector2,
	all_curves:   bool,
	strength:     f64, // percent, while the gain of a group is being scaled
	base_gains:   [dsp.MAX_BANDS]f64, // at 100 %
	card_moved:   bool, // the user put the band card somewhere else
	card_at:      rl.Vector2, // then its place, 0 to 1 across the free space
	card_corner:  int, // otherwise its place among those card_area tries
	card_band:    int, // the band that place was chosen for
	// The band card as last drawn, for its way out. `bands` is how many there were, because
	// the card of a deleted band has nothing left to show; 0 for none.
	card_drawn:   struct { at: rl.Rectangle, band, bands: int },
	card_grab:    rl.Vector2, // while dragging, the pointer within the card
	// Drag-select
	selecting:    bool,
	sel_start:    rl.Vector2,
	sel_now:      rl.Vector2,
}

graph_x :: proc(plot: rl.Rectangle, freq: f64) -> f32 {
	return plot.x + plot.width * f32(math.ln(freq / dsp.FREQ_MIN) / math.ln(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN))
}

graph_freq :: proc(plot: rl.Rectangle, x: f32) -> f64 {
	return dsp.FREQ_MIN * math.pow(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN, f64((x - plot.x) / plot.width))
}

graph_y :: proc(plot: rl.Rectangle, db: f64) -> f32 {
	return plot.y + plot.height * f32(0.5 - db / (2 * app.graph.range_shown))
}

graph_db :: proc(plot: rl.Rectangle, y: f32) -> f64 {
	return (0.5 - f64((y - plot.y) / plot.height)) * 2 * app.graph.range_shown
}

// The kind of sound the result line describes: .Mid (the same in both channels) or .Side
// (opposite in both) while editing one of those, otherwise .Both, which leaves them out.
result_channel :: proc() -> dsp.Channel {
	if app.selected >= 0 {
		if channel := app.eq.bands[app.selected].channel; channel == .Mid || channel == .Side { return channel }
	}
	return app.channel if app.channel == .Mid || app.channel == .Side else .Both
}

// What a program does to such sound on the left (0) or right (1). With different filters
// on left and right, some mid turns into side and back, which this leaves out.
result_db :: proc(p: ^dsp.Program, side: int, freq, sample_rate: f64) -> (db: f64) {
	lanes := result_lanes(side)
	for lane in lanes[:1 if lanes[1] == 0 else 2] {
		for c, slot in p.stages[lane][:p.slots] {
			if c.g == 0 { continue }
			share := heard_share(p, slot)
			db += dsp.coeffs_response_db(dsp.coeffs_share(c, share) if share < 1 else c, freq, sample_rate)
		}
	}
	return
}

// Whether the music is going through the present EQ, so that dynamic bands show what they do now.
@(private="file")
hearing :: proc() -> bool { return app.engine.running && !app.bypass && (!reference_heard() || app.compare.only_change) }

// How much of a filter works now: all of it, except for dynamic bands.
@(private="file")
heard_share :: proc(p: ^dsp.Program, slot: int) -> f64 {
	if slot >= dsp.MAX_BANDS || !p.dynamics[slot].on || p != &app.program || !hearing() { return 1 }
	_, share := audio.engine_dynamic(app.engine, slot)
	return share
}

// The program lanes that add up to the result; the second is 0 when there is only one.
@(private="file")
result_lanes :: proc(side: int) -> [2]int {
	#partial switch result_channel() {
	case .Mid:  return {side, 2}
	case .Side: return {side, 3}
	}
	return {side, 0}
}

@(private="file") MAX_POINTS :: 1024 // of a curve on the graph

// Levels of each filter along the graph. Computing them takes most of the time of a
// frame, so they are kept until the filter itself changes.
@(private="file")
Filter_Curves :: struct {
	count:       int, // points in use
	sample_rate: f64,
	coeffs:      [dsp.STAGE_COUNT]dsp.Coeffs, // what `db` was computed for, by slot
	db:          [dsp.STAGE_COUNT][MAX_POINTS]f32,
}

@(private="file") current_curves, reference_curves: Filter_Curves

@(private="file")
filter_curve :: proc(cache: ^Filter_Curves, slot: int, c: dsp.Coeffs, count: int, sample_rate: f64) -> []f32 {
	if cache.count != count || cache.sample_rate != sample_rate {
		cache.count, cache.sample_rate = count, sample_rate
		cache.coeffs = {}
	}
	curve := cache.db[slot][:count]
	if cache.coeffs[slot] != c {
		cache.coeffs[slot] = c
		for &db, i in curve {
			freq := dsp.FREQ_MIN * math.pow(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN, f64(i) / f64(count - 1))
			db = f32(dsp.coeffs_response_db(c, freq, sample_rate))
		}
	}
	return curve
}

// result_db at every point of the graph.
@(private="file")
result_curve :: proc(cache: ^Filter_Curves, p: ^dsp.Program, side: int, sample_rate: f64, out: []f64) {
	for &v in out { v = 0 }
	lanes := result_lanes(side)
	for lane in lanes[:1 if lanes[1] == 0 else 2] {
		for c, slot in p.stages[lane][:p.slots] {
			if c.g == 0 { continue }
			if share := heard_share(p, slot); share < 1 {
				now := dsp.coeffs_share(c, share)
				for &v, i in out { v += dsp.coeffs_response_db(now, dsp.FREQ_MIN * math.pow(f64(dsp.FREQ_MAX) / dsp.FREQ_MIN, f64(i) / f64(len(out) - 1)), sample_rate) }
				continue
			}
			for db, i in filter_curve(cache, slot, c, len(out), sample_rate) { out[i] += f64(db) }
		}
	}
}

// A curve as drawn. It glides to wherever its filters jump, but follows a drag exactly.
@(private="file")
Drawn_Curve :: struct {
	count, frame: int, // points in use, and when it was last drawn
	db:           [MAX_POINTS]f32,
}

@(private="file") drawn_results: [2]Drawn_Curve
@(private="file") drawn_bands: [dsp.STAGE_COUNT]Drawn_Curve // by slot

@(private="file")
glide_curve :: proc(d: ^Drawn_Curve, goal: []$T) -> []f32 {
	jump := ui.still || ui.active != {} || d.count != len(goal) || d.frame != ui.frame - 1
	d.count, d.frame = len(goal), ui.frame
	share := glide_share()
	for &db, i in d.db[:d.count] {
		left := f32(goal[i]) - db
		db = f32(goal[i]) if jump || abs(left) < 0.01 else db + left * share
	}
	return d.db[:d.count]
}

graph :: proc(plot: rl.Rectangle) {
	g := &app.graph
	g.range_shown += (g.range_db - g.range_shown) * f64(glide_share())
	if ui.still || abs(g.range_db - g.range_shown) < 0.02 { g.range_shown = g.range_db }
	card := card_area(plot)
	graph_input(plot, card)
	draw_grid(plot)
	rl.BeginScissorMode(i32(plot.x), i32(plot.y), i32(plot.width), i32(plot.height))
	draw_spectrum(plot)
	draw_curves(plot)
	draw_selection_overlay(plot)
	rl.EndScissorMode()
	draw_legend(plot)
	draw_crosshair(plot)
	draw_nodes(plot)
	draw_q_arrows(plot)
	card = card_area(plot)
	shown, last := &ui.shown.card, &app.graph.card_drawn
	glide(shown, card != {})
	if card == {} {
		if shown^ == 0 || last.bands == 0 || last.bands != app.eq.count { shown^ = 0 } else {
			emerge(shown^, {last.at.x + last.at.width / 2, last.at.y + last.at.height / 2}, 0.95)
			blocked := ui.blocked
			ui.blocked = true
			band_card(last.at, last.band)
			ui.blocked = blocked
		}
	} else {
		last^ = {card, app.selected, app.eq.count if group_size() <= 1 else 0}
		emerge(ui.shown.card, {card.x + card.width / 2, card.y + card.height / 2}, 0.95)
		if group_size() > 1 { group_card(card) } else { band_card(card, app.selected) }
		move_card(plot, card)
	}
	draw_tag(plot)
}

// Moves the card by any part of it that is not a control. Runs after the controls, which
// claim the press first.
@(private="file")
move_card :: proc(plot, r: rl.Rectangle) {
	MOVE :: Id{"card-move", 0}
	g := &app.graph
	mouse := rl.GetMousePosition()
	if g.card_moved && app.selected >= 0 && icon_button({"card-home", 0}, {r.x + r.width - 30, r.y + 32, 24, 24}, .Reset, "Put back in the middle", size = 14) {
		g.card_moved = false
	}
	if hovered(r) && ui.cursor == .DEFAULT && ui.edit == {} {
		ui.cursor = .RESIZE_ALL
		if rl.IsMouseButtonPressed(.LEFT) {
			ui.active = MOVE
			g.card_grab = mouse - {r.x, r.y}
		}
	}
	if ui.active != MOVE { return }
	ui.cursor = .RESIZE_ALL
	corner := mouse - g.card_grab
	if !g.card_moved && rl.Vector2Distance(corner, {r.x, r.y}) < 4 { return } // only a click
	g.card_moved = true
	free := rl.Vector2{plot.width - r.width, plot.height - r.height}
	g.card_at = rl.Vector2Clamp((corner - {plot.x, plot.y}) / free, {0, 0}, {1, 1})
}

shown :: proc(kind: Curve_Kind) -> bool { return kind not_in app.hidden }

// Whether the graph shows a side. The other one can be hidden while editing left or right.
@(private="file")
side_shown :: proc(side: int) -> bool {
	#partial switch app.channel {
	case .Left:  return side == 0 || shown(.Other_Channel)
	case .Right: return side == 1 || shown(.Other_Channel)
	}
	return true
}

group_size :: proc() -> (count: int) {
	for i in 0 ..< app.eq.count { if app.multi[i] { count += 1 } }
	return
}

// Empty without a selection. Finds the place that hides the least each time another band is
// selected, then stays there unless the band's node would be covered.
@(private="file")
card_area :: proc(plot: rl.Rectangle) -> rl.Rectangle {
	if app.selected < 0 { return {} }
	H, MARGIN :: 121, 13
	w: f32 = 254 if group_size() > 1 else 609
	r := rl.Rectangle{width = w, height = H}
	if app.graph.card_moved {
		r.x = plot.x + app.graph.card_at.x * (plot.width - w)
		r.y = plot.y + app.graph.card_at.y * (plot.height - H)
		return r
	}
	place :: proc(plot: rl.Rectangle, corner: int, w: f32) -> rl.Rectangle {
		@(static, rodata) columns := [3]f32{0.5, 0, 1}
		return {
			plot.x + MARGIN + columns[corner / 2] * (plot.width - w - 2 * MARGIN),
			plot.y + MARGIN if corner % 2 == 1 else plot.y + plot.height - H - MARGIN,
			w, H,
		}
	}
	covers :: proc(plot, r: rl.Rectangle, band: int) -> bool {
		return rl.CheckCollisionPointRec(node_pos(plot, app.eq.bands[band]), inset(r, -Q_ARROW_OFFSET - 10, -24))
	}
	g := &app.graph
	r = place(plot, g.card_corner, w)
	// Never while one of the card's own controls is in use.
	free := ui.active == {} || g.dragging
	if g.card_band == app.selected && !(free && covers(plot, r, app.selected)) { return r }
	g.card_band = app.selected

	POINTS :: 64
	line: [POINTS]rl.Vector2
	for &p, i in line {
		p.x = plot.x + plot.width * f32(i) / (POINTS - 1)
		_, level := level_at(1 if app.channel == .Right else 0, graph_freq(plot, p.x))
		p.y = graph_y(plot, level)
	}
	least := max(int)
	for corner in 0 ..< 6 {
		spot := place(plot, corner, w)
		hidden := 1000 if covers(plot, spot, app.selected) else 0
		for p in line { if rl.CheckCollisionPointRec(p, spot) { hidden += 1 } }
		for i in 0 ..< app.eq.count { if rl.CheckCollisionPointRec(node_pos(plot, app.eq.bands[i]), spot) { hidden += 30 if app.multi[i] else 3 } }
		if hidden < least { least, g.card_corner, r = hidden, corner, spot }
	}
	return r
}

// The main curve's level on the left (0) or right (1), before and after EQ and convolution.
level_at :: proc(side: int, freq: f64) -> (before, after: f64) {
	curve := app.right if side == 1 && app.right != nil else app.measurement
	if curve != nil && shown(.Measurement) { before = dsp.curve_at(curve, freq) }
	after = before + result_db(&app.program, side, freq, display_rate())
	if dsp.impulse_loaded(&app.impulse) { after += dsp.curve_at(app.impulse.curves[side], freq) }
	return
}

Q_TIP :: "Q: how narrow the band is, or how steep a shelf is"

// The selected band's editor, floating over the plot.
@(private="file")
band_card :: proc(r: rl.Rectangle, i: int) {
	b := &app.eq.bands[i]
	color := band_color(b^)
	shadow(r, 14)
	raised(r, theme.card, 14)
	outline(r, theme.border, 14)
	rl.DrawRectangleRec({r.x + r.width / 2 - 21, r.y, 42, 2}, color)

	text({r.x + 14, r.y + 11, 40, 28}, fmt.tprintf("%02d", i + 1), color, .Title, .Center)
	if icon_button({"card-power", i}, {r.x + 61, r.y + 11, 28, 28}, .Power, "Turn off" if b.enabled else "Turn on", theme.text if b.enabled else theme.faint) {
		b.enabled = !b.enabled
	}
	if icon_button({"inspect", 0}, {r.x + 102, r.y + 11, 28, 28}, .Ear, "Hear only this band's range (I)", color if app.inspect else theme.muted) {
		app.inspect = !app.inspect
	}

	types := rl.Rectangle{r.x + 13, r.y + 45, 183, 32}
	@(static, rodata) kinds := [6]dsp.Filter_Type{.High_Pass, .Low_Shelf, .Peak, .Notch, .High_Shelf, .Low_Pass}
	chosen := 0
	for type, j in kinds { if b.type == type { chosen = j } }
	cells := even_cells(types, len(kinds))
	picked, over := switch_cells({"card-type", 0}, types, cells, chosen, color)
	if picked >= 0 { band_set_type(b, kinds[picked]) }
	if over >= 0 { tooltip(TYPE_NAMES[kinds[over]]) }
	for type, j in kinds {
		cell, on := cells[j], b.type == type
		shape := inset(cell, 7, 8)
		if type == .Peak { shape.y += 5 }
		draw_filter_shape(shape, type, 10 if type == .Peak else 5, 1.2, color if on else theme.muted, 1.8)
	}
	@(static, rodata) channels := [5]dsp.Channel{.Both, .Left, .Right, .Mid, .Side}
	@(static, rodata) names := [5]string{"", "L", "R", "M", "S"}
	for channel, j in channels { if b.channel == channel { chosen = j } }
	row := rl.Rectangle{r.x + 13, r.y + 84, 183, 25}
	cells = even_cells(row, len(channels))
	pressed, hot := switch_cells({"card-channel", 0}, row, cells, chosen, color)
	if pressed >= 0 { b.channel = channels[pressed] }
	@(static, rodata) channel_tips := [5]string{"Both channels", "Left only", "Right only", "Mid: what both channels share", "Side: where the channels differ"}
	if hot >= 0 { tooltip(channel_tips[hot]) }
	for channel, j in channels {
		cell := cells[j]
		tint := color if b.channel == channel else rl.ColorLerp(theme.muted, theme.text, warmth(cell_id({"card-channel", 0}, j), hot == j))
		if channel == .Both { icon({cell.x + cell.width / 2, cell.y + cell.height / 2}, .Link, tint, 14) } else { text(cell, names[j], tint, .Label, .Center) }
	}
	rule(r.x + 209, r.y + 12, r.y + 109)

	@(static, rodata) tips := [3]string{"Where the band works", "How much the band boosts or cuts", Q_TIP}
	for label, j in ([3]string{"FREQ", "GAIN", "Q"}) {
		box := rl.Rectangle{r.x + 221 + f32(j) * 95.5, r.y + 84, 88, 25}
		centre := rl.Vector2{box.x + 44, r.y + 54}
		explain({box.x, r.y + 8, box.width, 101}, tips[j])
		if j == 1 && dsp.can_steepen(b.type) { slope_keys({box.x, r.y + 8, box.width, 101}, b, color); continue }
		text({box.x, r.y + 8, box.width, 20}, label, theme.muted, .Label, .Center)
		switch j {
		case 0:
			knob({"card-knob", j}, centre, 22, &b.freq, dsp.FREQ_MIN, dsp.FREQ_MAX, dsp.FREQ_MIN, .Logarithmic, color)
			number_field({"card-value", j}, box, &b.freq, dsp.FREQ_MIN, dsp.FREQ_MAX, .Hertz, color)
		case 1:
			if !dsp.has_gain(b.type) { text({box.x, r.y + 44, box.width, 20}, "None", theme.faint, .Small, .Center); continue }
			knob({"card-knob", j}, centre, 22, &b.gain, -dsp.GAIN_MAX, dsp.GAIN_MAX, 0, .Linear, color)
			number_field({"card-value", j}, box, &b.gain, -dsp.GAIN_MAX, dsp.GAIN_MAX, .Decibels, color)
		case 2:
			knob({"card-knob", j}, centre, 22, &b.q, dsp.Q_MIN, dsp.Q_MAX, dsp.Q_MIN, .Logarithmic, color)
			number_field({"card-value", j}, box, &b.q, dsp.Q_MIN, dsp.Q_MAX, .Plain, color)
		}
	}
	dynamic_column({r.x + 221 + 3 * 95.5, r.y + 8, 88, 101}, i)
	// Last, because it invalidates `b`.
	if icon_button({"card-delete", i}, {r.x + r.width - 30, r.y + 5, 24, 24}, .Trash, "Delete (Del)", size = 15) { remove_band(i) }
}

TYPE_NAMES := [dsp.Filter_Type]string{
	.Peak = "Peak", .Low_Shelf = "Low shelf", .High_Shelf = "High shelf",
	.High_Pass = "High-pass: removes what is below", .Low_Pass = "Low-pass: removes what is above", .Notch = "Notch: removes one frequency",
}

// The Q a new kind of filter starts with, unless it stays among those with a gain.
band_set_type :: proc(b: ^dsp.Band, type: dsp.Filter_Type) {
	if !dsp.has_gain(type) && type != b.type { b.q = 10 if type == .Notch else 0.71 }
	if dsp.has_gain(type) && !dsp.has_gain(b.type) { b.q = 1 }
	b.type = type
	b^ = dsp.band_clamped(b^) // drops what this kind does not have
}

// How steeply a high-pass or low-pass cuts, in the place of the gain.
@(private="file")
slope_keys :: proc(r: rl.Rectangle, b: ^dsp.Band, color: rl.Color) {
	text({r.x, r.y, r.width, 20}, "SLOPE", theme.muted, .Label, .Center)
	for steeper in 0 ..= dsp.MAX_STEEPER {
		key := rl.Rectangle{r.x + f32(steeper % 2) * 46, r.y + 32 + f32(steeper / 2) * 36, 42, 30}
		if hovered(key) { tooltip("dB per octave: how steeply it cuts") }
		if button({"card-slope", steeper}, key, fmt.tprint((steeper + 1) * 12), b.steeper == steeper, color) && !dsp.band_steepen(&app.eq, b, steeper) {
			note("At most %d bands can cut more than 12 dB per octave.", dsp.MAX_STEEP)
		}
	}
}

// Makes a band work only while the music is loud in its range, and shows how loud that is.
@(private="file")
dynamic_column :: proc(r: rl.Rectangle, i: int) {
	b := &app.eq.bands[i]
	color := band_color(b^)
	if !dsp.has_gain(b.type) { return }
	tip := "Dynamic: works only while the music is loud in the band's own range"
	if small_switch({"dynamic", i}, {r.x + 4, r.y, 60, 20}, &b.is_dynamic, "Dyn", tip) && b.is_dynamic && b.threshold == 0 { b.threshold = dsp.THRESHOLD_DEFAULT }
	if !b.is_dynamic {
		explain({r.x, r.y + 20, r.width, 81}, tip)
		text({r.x, r.y + 36, r.width, 20}, "Always on", theme.faint, .Small, .Center)
		return
	}
	explain({r.x, r.y + 20, r.width, 81}, "The level from which the band works, by 1 dB for every 2 dB above, up to its gain. The bar shows the music")
	level := dsp.THRESHOLD_MIN
	if hearing() && dsp.band_works(b^) { level, _ = audio.engine_dynamic(app.engine, b.slot) }
	bar := rl.Rectangle{r.x + 6, r.y + 24, 5, 44}
	at :: proc(bar: rl.Rectangle, db: f64) -> f32 { return bar.y + bar.height * f32(clamp(db / dsp.THRESHOLD_MIN, 0, 1)) }
	rounded(bar, theme.well, 2.5)
	y, limit := at(bar, level), at(bar, b.threshold)
	rl.DrawRectangleRec({bar.x + 1, y, 3, bar.y + bar.height - y}, theme.muted)
	if y < limit { rl.DrawRectangleRec({bar.x + 1, y, 3, limit - y}, color) }
	rl.DrawRectangleRec({bar.x - 2, limit - 0.75, bar.width + 4, 1.5}, theme.text)
	knob({"card-knob", 3}, {r.x + 48, r.y + 46}, 22, &b.threshold, dsp.THRESHOLD_MIN, 0, dsp.THRESHOLD_MIN, .Linear, color)
	number_field({"card-value", 3}, {r.x, r.y + 76, r.width, 25}, &b.threshold, dsp.THRESHOLD_MIN, 0, .Decibels, color)
}

// The same for several bands selected together: one strength for all of their gains.
@(private="file")
group_card :: proc(r: rl.Rectangle) {
	g := &app.graph
	shadow(r, 14)
	raised(r, theme.card, 14)
	outline(r, theme.border, 14)
	rl.DrawRectangleRec({r.x + r.width / 2 - 21, r.y, 42, 2}, theme.accent)
	text({r.x + 20, r.y + 11, 110, 28}, fmt.tprintf("%d bands", group_size()), theme.text, .Title)
	text({r.x + 20, r.y + 40, 120, 20}, "Drag one to move all", theme.muted, .Small)

	any_on := false
	for b, i in app.eq.bands[:app.eq.count] { any_on ||= app.multi[i] && b.enabled }
	if icon_button({"group-power", 0}, {r.x + 15, r.y + 79, 28, 28}, .Power, "Turn all off" if any_on else "Turn all on", theme.text if any_on else theme.faint) {
		for &b, i in app.eq.bands[:app.eq.count] { if app.multi[i] { b.enabled = !any_on } }
	}

	KNOB, FIELD :: Id{"group-knob", 0}, Id{"group-value", 0}
	if ui.active != KNOB && ui.active != FIELD && ui.edit != FIELD {
		g.strength = 100
		for b, i in app.eq.bands[:app.eq.count] { g.base_gains[i] = b.gain }
	}
	// The strongest band sets how far the group can go, so its shape is kept.
	largest: f64
	for i in 0 ..< app.eq.count { if app.multi[i] { largest = max(largest, abs(g.base_gains[i])) } }
	most := min(200, 100 * dsp.GAIN_MAX / max(largest, 0.01))
	box := rl.Rectangle{r.x + r.width - 108, r.y + 84, 88, 25}
	explain({box.x, r.y + 8, box.width, 101}, "Scales the gain of all selected bands together")
	text({box.x, r.y + 8, box.width, 20}, "STRENGTH", theme.muted, .Label, .Center)
	changed := knob(KNOB, {box.x + 44, r.y + 54}, 22, &g.strength, 0, most, 0, .Linear, theme.accent)
	changed |= number_field(FIELD, box, &g.strength, 0, most, .Percent, theme.accent)
	if changed {
		for &b, i in app.eq.bands[:app.eq.count] { if app.multi[i] { b.gain = g.base_gains[i] * g.strength / 100 } }
	}
	// Last, because it ends the selection.
	if icon_button({"group-trash", 0}, {r.x + 50, r.y + 79, 28, 28}, .Trash, "Delete all (Del)") { delete_selection() }
}

// Labels under the selected band's own readout fade so the two never collide.
@(private="file")
draw_grid :: proc(plot: rl.Rectangle) {
	selected: rl.Vector2 = {-1000, -1000}
	if app.selected >= 0 { selected = node_pos(plot, app.eq.bands[app.selected]) }

	bottom := plot.y + plot.height
	for decade in ([]f64{10, 100, 1000, 10_000}) {
		for m in 1 ..= 9 {
			f := decade * f64(m)
			if f < dsp.FREQ_MIN || f > dsp.FREQ_MAX { continue }
			x := graph_x(plot, f)
			rl.DrawRectangleRec({x, plot.y, 1, plot.height}, theme.grid_major if m == 1 else theme.grid)
			labelled := m <= 5 || f == 60
			if decade == 10_000 { labelled = m <= 2 }
			distance := abs(x - selected.x)
			if !labelled || distance < 38 { continue }
			label := fmt.tprintf("%.0fk", f / 1000) if f >= 1000 else fmt.tprintf("%.0f", f)
			text({x - 20, bottom + 11, 40, 20}, label, fade(theme.muted, 0.6 if distance < 56 else 1), .Small, .Center)
		}
	}
	for x := plot.x; x < plot.x + plot.width; x += 5 { rl.DrawRectangleRec({x, bottom, 1.4, 1.4}, theme.border) }

	step := app.graph.range_db / 4
	// During a zoom the lines of the new scale spread out or close in, and appear on the way.
	near := f32(clamp(1 - 2 * abs(app.graph.range_shown / app.graph.range_db - 1), 0, 1))
	for i in -4 ..= 4 {
		db := f64(i) * step
		y := graph_y(plot, db)
		if y < plot.y - 1 || y > bottom + 1 { continue }
		rl.DrawRectangleRec({plot.x - 5, y, plot.width + 5, 1.5 if i == 0 else 1}, theme.zero if i == 0 else fade(theme.grid, near * f32(theme.grid.a) / 255))
		if app.selected >= 0 && abs(y - selected.y) < 14 { continue }
		label := "0" if i == 0 else fmt.tprintf("%s%v", "+" if db > 0 else "−", abs(db))
		text({plot.x - 46, y - 10, 37, 20}, label, fade(theme.muted, 1 if i == 0 else near), .Small, .Right)
	}
}

// Ties the selected node to both axes, with its exact values there.
@(private="file")
draw_crosshair :: proc(plot: rl.Rectangle) {
	if app.selected < 0 { return }
	b := app.eq.bands[app.selected]
	p := node_drawn(plot, b)
	color := band_color(b)
	bottom := plot.y + plot.height
	dotted({p.x, plot.y}, {p.x, bottom}, fade(color, 0.7))
	// How far the band moves the measurement away from where it was.
	measured := app.right if app.channel == .Right && app.right != nil else app.measurement
	if measured != nil && shown(.Measurement) && shown(.Original) {
		from := rl.Vector2{p.x, clamp(graph_y(plot, dsp.curve_at(measured, b.freq)), plot.y, bottom)}
		rl.DrawLineEx(from, p, 1.8, color)
		rl.DrawCircleV(from, 4.5, theme.bg)
		rl.DrawCircleV(from, 3, theme.original)
	}
	dotted({plot.x, p.y}, {p.x, p.y}, fade(color, 0.7))
	rl.DrawTriangle({p.x, bottom}, {p.x - 3.5, bottom + 5}, {p.x + 3.5, bottom + 5}, color)
	drop: f32 = 8 if p.y > bottom - 14 else 0 // below a band that lies on the scale
	text({clamp(p.x - 40, 0, plot.x + plot.width - 60), bottom + 11 + drop, 80, 20}, format_number(b.freq, .Hertz), color, .Label, .Center)
	if !dsp.has_gain(b.type) { return }
	if p.x < plot.x + 14 { return } // the band covers its gain on the scale; the card shows it too
	rl.DrawTriangle({plot.x, p.y}, {plot.x - 5, p.y - 3.5}, {plot.x - 5, p.y + 3.5}, color)
	gain := format_number(b.gain, .Decibels)
	text({plot.x - 46, p.y - 10, 37, 20}, gain[:len(gain) - len(" dB")], color, .Label, .Right)
}

// Fills one column between a curve segment and `base`, fading towards the base.
fill_between :: proc(a, b: rl.Vector2, base: f32, color: rl.Color, near, far: f32) {
	y := (a.y + b.y) / 2
	curve, zero := fade(color, near), fade(color, far)
	if y < base {
		rl.DrawRectangleGradientEx({a.x, y, b.x - a.x, base - y}, curve, zero, zero, curve)
	} else {
		rl.DrawRectangleGradientEx({a.x, base, b.x - a.x, y - base}, zero, curve, curve, zero)
	}
}

// Drops points of a curve that a straight line passes within a fraction of a pixel, in
// place. Drawing hundreds of tiny segments per band would dominate the time of a frame.
@(private="file")
merge_straight :: proc(points: []rl.Vector2) -> []rl.Vector2 {
	TOLERANCE :: 0.25 // pixels
	LONGEST   :: 12 // points per segment; the shading follows the curve only at its ends
	kept, start := 1, 0
	origin := points[0]
	slope := (points[1].y - origin.y) / (points[1].x - origin.x)
	for i in 1 ..< len(points) {
		last := i == len(points) - 1
		if !last {
			next := points[i + 1]
			expected := origin.y + slope * (next.x - origin.x)
			if abs(next.y - expected) < TOLERANCE && i + 1 - start <= LONGEST { continue }
			slope = (next.y - points[i].y) / (next.x - points[i].x)
		}
		start, origin = i, points[i]
		points[kept] = origin
		kept += 1
	}
	return points[:kept]
}

// Fills a whole curve like fill_between, but with sloped pieces between its points.
@(private="file")
fill_curve :: proc(points: []rl.Vector2, base: f32, color: rl.Color, near, far: f32) {
	FLAT :: 0.5 // pixels; anything lower cannot be seen
	curve, zero := fade(color, near), fade(color, far)
	vertex :: proc(x, y: f32, c: rl.Color) {
		rlgl.Color4ub(c.r, c.g, c.b, c.a)
		rlgl.Vertex2f(x, y)
	}
	rlgl.SetTexture(rlgl.GetTextureIdDefault())
	rlgl.Begin(rlgl.QUADS)
	for b, i in points[1:] {
		a := points[i]
		if abs(a.y - base) < FLAT && abs(b.y - base) < FLAT { continue }
		// Counter-clockwise, or the piece would be culled.
		if a.y + b.y < 2 * base {
			vertex(a.x, a.y, curve); vertex(a.x, base, zero); vertex(b.x, base, zero); vertex(b.x, b.y, curve)
		} else {
			vertex(a.x, base, zero); vertex(a.x, a.y, curve); vertex(b.x, b.y, curve); vertex(b.x, base, zero)
		}
	}
	rlgl.End()
	rlgl.SetTexture(0)
}

// A band's own effect along the graph.
@(private="file")
band_curve :: proc(b: dsp.Band, count: int, sample_rate: f64) -> []f32 {
	if b.steeper == 0 { return filter_curve(&current_curves, b.slot, band_coeffs(b, sample_rate), count, sample_rate) }
	sum := make([]f32, count, context.temp_allocator)
	for i in 0 ..= b.steeper {
		section := dsp.band_section(b, i)
		for db, j in filter_curve(&current_curves, section.slot, band_coeffs(section, sample_rate), count, sample_rate) { sum[j] += db }
	}
	return sum
}

// The filter in use for a band. Making one can take a while at rates other than 48 kHz.
@(private="file")
band_coeffs :: proc(b: dsp.Band, sample_rate: f64) -> dsp.Coeffs {
	for lane in app.program.stages { if c := lane[b.slot]; c.g != 0 { return c } }
	return dsp.coeffs_make(b, sample_rate)
}

@(private="file")
draw_curves :: proc(plot: rl.Rectangle) {
	count := clamp(int(plot.width / 2), 2, MAX_POINTS)
	fs := display_rate()

	at :: proc(plot: rl.Rectangle, i, count: int) -> (x: f32, freq: f64) {
		x = plot.x + plot.width * f32(i) / f32(count - 1)
		return x, graph_freq(plot, x)
	}
	points: [MAX_POINTS]rl.Vector2

	// Preference bounds, behind everything else
	if app.bounds[0] != nil && shown(.Bounds) {
		edges: [2][MAX_POINTS]rl.Vector2
		for curve, edge in app.bounds {
			for i in 0 ..< count {
				x, f := at(plot, i, count)
				edges[edge][i] = {x, graph_y(plot, dsp.curve_at(curve, f) + app.bounds_offset)}
			}
		}
		for i in 1 ..< count {
			low, high := edges[0][i], edges[1][i]
			rl.DrawRectangleRec({edges[0][i - 1].x, high.y, low.x - edges[0][i - 1].x, max(low.y - high.y, 0)}, fade(theme.muted, 0.16))
		}
		for &edge in edges { rl.DrawSplineLinear(raw_data(edge[:]), i32(count), 1.2, fade(theme.muted, 0.6)) }
	}

	measured: [2]dsp.Curve
	if shown(.Measurement) { measured = {app.measurement, app.right if app.right != nil else app.measurement} }
	front := 1 if app.channel == .Right else 0
	sides := [2]int{1 - front, front} // the one being edited is drawn last and strongest

	// Each band's own effect; the selected one is always shown.
	zero := graph_y(plot, 0)
	for b, bi in app.eq.bands[:app.eq.count] {
		selected := bi == app.selected
		if !selected && (!app.graph.all_curves || !b.enabled) { continue }
		if (b.channel == .Left && !side_shown(0)) || (b.channel == .Right && !side_shown(1)) { continue }
		color := band_color(b)
		drawn := &drawn_bands[b.slot]
		if drawn.frame != ui.frame - 1 { drawn^ = {count = count, frame = ui.frame - 1} } // a new one grows from the zero line
		for db, i in glide_curve(drawn, band_curve(b, count, fs)) {
			x, _ := at(plot, i, count)
			points[i] = {x, graph_y(plot, f64(db))}
		}
		outline := merge_straight(points[:count])
		fill_curve(outline, zero, color, 0.26 if selected else 0.2, 0.04)
		rl.DrawSplineLinear(raw_data(outline), i32(len(outline)), 1.3, fade(color, 0.75 if selected else 0.45))
	}

	rl.DrawRectangleRec({plot.x, zero, plot.width, 1.5}, theme.zero)

	// Target: dashed line
	if app.target != nil && shown(.Target) {
		previous: rl.Vector2
		for i in 0 ..< count {
			x, f := at(plot, i, count)
			p := rl.Vector2{x, graph_y(plot, dsp.curve_at(app.target, f))}
			if i > 0 && (i / 4) % 2 == 0 { rl.DrawLineEx(previous, p, 1.5, theme.muted) }
			previous = p
		}
	}

	// Measurement curve
	for side in sides {
		curve := measured[side]
		if curve == nil || !shown(.Original) || !side_shown(side) || (side != front && app.right == nil) { continue }
		for i in 0 ..< count {
			x, f := at(plot, i, count)
			points[i] = {x, graph_y(plot, dsp.curve_at(curve, f))}
		}
		rl.DrawSplineLinear(raw_data(points[:]), i32(count), 1.4, fade(theme.original, 1 if side == front else 0.5))
	}

	// Convolution and impulse peaks
	convolving := dsp.impulse_loaded(&app.impulse)
	stereo := app.program.stages[0] != app.program.stages[1] || app.right != nil
	if convolving {
		mono := raw_data(app.impulse.samples[0]) == raw_data(app.impulse.samples[1])
		stereo ||= !mono
		for side := 0 if mono else 1; side >= 0; side -= 1 {
			if !mono && !side_shown(side) { continue }
			for i in 0 ..< count {
				x, f := at(plot, i, count)
				points[i] = {x, graph_y(plot, dsp.curve_at(app.impulse.curves[side], f))}
			}
			rl.DrawSplineLinear(raw_data(points[:]), i32(count), 1.4, fade(theme.tone, 0.8 if side == 0 else 0.45))
		}
	}

	// Main response, or A/B comparison when enabled
	c := &app.compare
	if seen := lit_up({"compare", 0}, c.enabled && !c.only_change); seen > 0 {
		// Reference (B) shown as dashed when adjusting match offset, solid otherwise
		dashed := ui.active == Id{"offset", 0}
		levels: [MAX_POINTS]f64
		result_curve(&reference_curves, &c.program, 0, fs, levels[:count])
		for db, i in levels[:count] {
			x, _ := at(plot, i, count)
			points[i] = {x, graph_y(plot, db + (c.offset if c.match else 0))}
		}
		color := fade(theme.muted, 0.9 * seen)
		if dashed {
			// Dashed draw
			for i in 1 ..< count {
				if (i / 5) % 2 == 0 { rl.DrawLineEx(points[i - 1], points[i], 2, color) }
			}
		} else {
			rl.DrawSplineLinear(raw_data(points[:]), i32(count), 2, color)
		}
	}
	// What EQ and convolution do, shared by every headphone on the graph.
	effect: [2][MAX_POINTS]f64
	for side in 0 ..< (2 if stereo else 1) {
		result_curve(&current_curves, &app.program, side, fs, effect[side][:count])
		if convolving {
			for i in 0 ..< count {
				_, f := at(plot, i, count)
				effect[side][i] += dsp.curve_at(app.impulse.curves[side], f)
			}
		}
		drawn := &drawn_results[side]
		if side == 1 && drawn.frame != ui.frame - 1 { // the channels part from a common curve
			drawn^ = drawn_results[0]
			drawn.frame = ui.frame - 1
		}
		for db, i in glide_curve(drawn, effect[side][:count]) { effect[side][i] = f64(db) }
	}
	for o, n in app.overlays {
		if !shown(.Compared) { break }
		for i in 0 ..< count {
			x, f := at(plot, i, count)
			points[i] = {x, graph_y(plot, dsp.curve_at(o.curve, f) + effect[front if stereo else 0][i])}
		}
		rl.DrawSplineLinear(raw_data(points[:]), i32(count), 1.8, overlay_color(n))
	}
	for side in sides {
		if !side_shown(side) || (side != front && !stereo) { continue }
		for i in 0 ..< count {
			x, f := at(plot, i, count)
			db := effect[side if stereo else 0][i]
			if measured[side] != nil { db += dsp.curve_at(measured[side], f) }
			points[i] = {x, graph_y(plot, db)}
		}
		// Bypassed it is only dimmed, because the reference is grey.
		color := fade(theme.result, (1 if side == front else 0.5) * (0.45 if app.bypass else 1))
		if side == front && !app.bypass && theme.halo > 0 { // its glow on the display
			for width in ([4]f32{13, 10, 7, 4.5}) { rl.DrawSplineLinear(raw_data(points[:]), i32(count), width, fade(theme.result, theme.halo)) }
		}
		rl.DrawSplineLinear(raw_data(points[:]), i32(count), 2.4, color)
	}

	// Inspect band highlight
	if inspecting() {
		b := app.eq.bands[app.selected]
		// Approximate -6 dB bandwidth: Δf ≈ f / Q
		lo := graph_x(plot, max(b.freq / math.pow(2, 0.5 / max(b.q, 0.1)), dsp.FREQ_MIN))
		hi := graph_x(plot, min(b.freq * math.pow(2, 0.5 / max(b.q, 0.1)), dsp.FREQ_MAX))
		rl.DrawRectangleRec({lo, plot.y, hi - lo, plot.height}, fade(band_color(b), 0.08))
	}

	// Tone and Q-calc marks
	marked := app.marks[0] > 0 && app.marks[1] > 0
	if marked {
		x0, x1 := graph_x(plot, min(app.marks[0], app.marks[1])), graph_x(plot, max(app.marks[0], app.marks[1]))
		rl.DrawRectangleRec({x0, plot.y, x1 - x0, plot.height}, fade(theme.tone, 0.1))
	}
	for mark in app.marks {
		if mark > 0 {
			x := graph_x(plot, mark)
			rl.DrawLineEx({x, plot.y}, {x, plot.y + plot.height}, 1, fade(theme.tone, 0.5))
		}
	}
	if app.tone.on {
		x := graph_x(plot, app.tone.freq)
		rl.DrawLineEx({x, plot.y}, {x, plot.y + plot.height}, 1.5, fade(theme.tone, 0.8))
	}
}

// Counts down from the last band colour, away from the first bands' colours.
@(private="file")
overlay_color :: proc(index: int) -> rl.Color {
	return theme.bands[len(theme.bands) - 1 - index]
}

// Names the headphones once there is more than one to tell apart.
@(private="file")
draw_legend :: proc(plot: rl.Rectangle) {
	if len(app.overlays) == 0 || !shown(.Compared) { return }
	ROW, SWATCH, PAD :: 20, 24, 10
	measured := app.measurement != nil && shown(.Measurement)
	names, rows := f32(0), len(app.overlays)
	for o in app.overlays { names = max(names, text_width(filepath.stem(o.path), .Small)) }
	if measured { names = max(names, text_width(filepath.stem(app.measurement_path), .Small)); rows += 1 }
	width := min(SWATCH + names + 1, plot.width / 3)
	// The curves stay visible behind it, but do not run through the names.
	panel := rl.Rectangle{plot.x + plot.width - width - 2 * PAD - 8, plot.y + 8, width + 2 * PAD, f32(rows) * ROW + 12}
	rounded(panel, fade(theme.bg, 0.8), FRAME_RADIUS)
	outline(panel, theme.line, FRAME_RADIUS)
	r := rl.Rectangle{panel.x + PAD, panel.y + 7, width, 18}
	entry :: proc(r: ^rl.Rectangle, name: string, color: rl.Color) {
		rl.DrawRectangleRec({r.x, r.y + 8, 16, 2}, color)
		text_fitted({r.x + SWATCH, r.y, r.width - SWATCH, r.height}, name, theme.text, .Small)
		r.y += ROW
	}
	if measured { entry(&r, filepath.stem(app.measurement_path), theme.result) }
	for o, i in app.overlays { entry(&r, filepath.stem(o.path), overlay_color(i)) }
}

@(private="file")
draw_selection_overlay :: proc(plot: rl.Rectangle) {
	if !app.graph.selecting { return }
	a, b := app.graph.sel_start, app.graph.sel_now
	r := rl.Rectangle{min(a.x, b.x), min(a.y, b.y), abs(a.x - b.x), abs(a.y - b.y)}
	rl.DrawRectangleRec(r, fade(theme.accent, 0.1))
	rl.DrawRectangleLinesEx(r, 1, fade(theme.accent, 0.7))
}

@(private="file")
node_pos :: proc(plot: rl.Rectangle, b: dsp.Band) -> rl.Vector2 {
	return {graph_x(plot, b.freq), clamp(graph_y(plot, b.gain if dsp.has_gain(b.type) else 0), plot.y, plot.y + plot.height)}
}

// Where the dot is drawn: like a Drawn_Curve, on its way to node_pos after a jump.
@(private="file")
node_drawn :: proc(plot: rl.Rectangle, b: dsp.Band) -> rl.Vector2 {
	at := ease({{"dot", b.slot}, .State}, {f32(math.log2(b.freq)), f32(b.gain)}, 0.004, jump = ui.active != {})
	moved := b
	moved.freq, moved.gain = math.pow(2, f64(at.x)), f64(at.y)
	return node_pos(plot, moved)
}

@(private="file")
node_at :: proc(plot: rl.Rectangle, pos: rl.Vector2) -> int {
	best, best_distance := -1, f32(SELECTED_RADIUS + 3)
	for b, i in app.eq.bands[:app.eq.count] {
		d := rl.Vector2Distance(node_pos(plot, b), pos)
		if d < best_distance { best, best_distance = i, d }
	}
	return best
}

@(private="file")
q_arrow_at :: proc(plot: rl.Rectangle, pos: rl.Vector2) -> (index: int, side: int) {
	if app.selected < 0 { return -1, 0 }
	for s in 0 ..< 2 {
		centre, inside := q_arrow_pos(plot, s)
		if inside && rl.Vector2Distance(pos, centre) < 10 { return app.selected, s }
	}
	return -1, 0
}

// An arrow that would lie on the scale beside the plot is left out; the other one does the same.
@(private="file")
q_arrow_pos :: proc(plot: rl.Rectangle, side: int) -> (centre: rl.Vector2, inside: bool) {
	centre = node_drawn(plot, app.eq.bands[app.selected])
	centre.x += Q_ARROW_OFFSET if side == 1 else -Q_ARROW_OFFSET
	return centre, centre.x > plot.x + 6 && centre.x < plot.x + plot.width - 6
}

@(private="file")
draw_nodes :: proc(plot: rl.Rectangle) {
	draw :: proc(plot: rl.Rectangle, i: int) {
		b := app.eq.bands[i]
		p := node_drawn(plot, b)
		color := band_color(b)
		if b.is_dynamic && b.enabled && hearing() {
			// A drop below or above the dot shows how far the band goes now.
			_, share := audio.engine_dynamic(app.engine, b.slot)
			gain := 20 * math.log10(1 + (math.pow(10, b.gain / 20) - 1) * share)
			now := rl.Vector2{p.x, clamp(graph_y(plot, gain), plot.y, plot.y + plot.height)}
			rl.DrawLineEx(p, now, 1.5, fade(color, 0.6))
			rl.DrawCircleV(now, 4, color)
		}
		if i == app.selected {
			rl.DrawCircleV(p, SELECTED_RADIUS + 5, fade(color, 0.28))
			rl.DrawRing(p, SELECTED_RADIUS + 4, SELECTED_RADIUS + 5, 0, 360, 48, fade(color, 0.8))
			rl.DrawCircleV(p, SELECTED_RADIUS + 1.5, theme.bg)
			raised_disc(p, SELECTED_RADIUS, color)
		} else {
			warm := warmth({"node", i}, i == app.pointed)
			if app.multi[i] { rl.DrawCircleV(p, NODE_RADIUS + 4, fade(color, 0.35)) } else if warm > 0 { rl.DrawCircleV(p, NODE_RADIUS + 4, fade(color, 0.25 * warm)) }
			rl.DrawCircleV(p, NODE_RADIUS + 1.5, theme.bg) // sets it apart from the curves it lies on
			rl.DrawCircleV(p, NODE_RADIUS, color)
			raised_disc(p, NODE_RADIUS - 1.6, tinted(color))
		}
		text({p.x - 15, p.y - 10, 30, 20}, fmt.tprint(i + 1), theme.bg if i == app.selected else color, .Label, .Center)
	}
	for i in 0 ..< app.eq.count { if i != app.selected { draw(plot, i) } }
	if app.selected >= 0 { draw(plot, app.selected) }
}

// The frequency and gain of the band under the pointer or being dragged, beside its dot.
@(private="file")
draw_tag :: proc(plot: rl.Rectangle) {
	band := app.selected if app.graph.dragging else app.pointed_now
	if band < 0 || band >= app.eq.count { return } // a right click has just removed it
	b := app.eq.bands[band]
	color := band_color(b)
	p := node_drawn(plot, b)
	label := format_number(b.freq, .Hertz)
	if dsp.has_gain(b.type) { label = fmt.tprintf("%s   %s", label, format_number(b.gain, .Decibels)) }
	if b.is_dynamic { label = fmt.tprintf("%s above %s", label, format_number(b.threshold, .Decibels)) }
	H, POINT, GAP :: 24, 5, 6
	CORNER :: 9 // the point keeps this far from the ends
	reach := f32((SELECTED_RADIUS + 5 if band == app.selected else NODE_RADIUS + 4) + GAP)
	w := text_width(label, .Label) + 18
	r := rl.Rectangle{clamp(p.x - w / 2, plot.x - CORNER, plot.x + plot.width + CORNER - w), p.y - reach - H, w, H}
	below := r.y < plot.y
	if below { r.y = p.y + reach }
	raised(r, color, 6)
	tip := p.x
	if below {
		rl.DrawTriangle({tip, r.y - POINT}, {tip - POINT, r.y + 1}, {tip + POINT, r.y + 1}, rl.ColorLerp(color, rl.WHITE, theme.lift))
	} else {
		rl.DrawTriangle({tip, r.y + H + POINT}, {tip + POINT, r.y + H - 1}, {tip - POINT, r.y + H - 1}, rl.ColorLerp(color, rl.BLACK, theme.drop))
	}
	text(r, label, theme.bg, .Label, .Center)
}

@(private="file")
draw_q_arrows :: proc(plot: rl.Rectangle) {
	if app.selected < 0 { return }
	color := band_color(app.eq.bands[app.selected])
	for side in 0 ..< 2 {
		c, inside := q_arrow_pos(plot, side)
		if !inside { continue }
		h := hovered({c.x - 8, c.y - 8, 16, 16}) || (app.graph.q_dragging && ui.active == Id{"q-arrow", side})
		if h { ui.cursor = .POINTING_HAND }
		ink := fade(color, 0.6 + 0.4 * warmth({"q-arrow", side}, h))
		// Chevron pointing outward
		dir := f32(1) if side == 1 else f32(-1)
		rl.DrawLineEx({c.x, c.y - 5}, {c.x + dir * 6, c.y}, 2, ink)
		rl.DrawLineEx({c.x + dir * 6, c.y}, {c.x, c.y + 5}, 2, ink)
	}
}

@(private="file")
graph_input :: proc(plot, card: rl.Rectangle) {
	g := &app.graph
	id := Id{"graph", 0}
	mouse := rl.GetMousePosition()

	// Continue an active gesture
	if ui.active == id {
		if g.selecting {
			g.sel_now = mouse
			if rl.IsMouseButtonReleased(.LEFT) {
				commit_selection(plot)
				g.selecting = false
			}
			return
		}
		if ui.frozen && (g.q_dragging || g.dragging) {
			if rl.Vector2Distance(mouse, g.last_pos) >= 3 { ui.refused = true; ui.cursor = .NOT_ALLOWED }
			return
		}
		if g.q_dragging && app.selected >= 0 {
			b := &app.eq.bands[app.selected]
			dx := mouse.x - g.q_press_x
			// Larger |dx| means wider band, so smaller Q
			factor := math.exp(f64(-dx) * 0.015)
			b.q = clamp(g.q_press_q * factor, dsp.Q_MIN, dsp.Q_MAX)
			ui.cursor = .RESIZE_EW
			return
		}
		if g.dragging && app.selected >= 0 {
			move_selection(graph_freq(plot, mouse.x + g.drag_offset.x), graph_db(plot, mouse.y + g.drag_offset.y))
			ui.cursor = .RESIZE_ALL
		}
		return
	}
	g.dragging = false
	g.q_dragging = false
	g.selecting = false
	if !hovered({plot.x - 8, plot.y - 8, plot.width + 16, plot.height + 16}) || hovered(card) { return }

	node := node_at(plot, mouse)
	q_index, q_side := q_arrow_at(plot, mouse)
	if node >= 0 || q_index >= 0 { ui.cursor = .POINTING_HAND }
	if node >= 0 { app.pointed_now = node }

	if wheel := rl.GetMouseWheelMove(); wheel != 0 {
		target := node if node >= 0 else app.selected
		if target >= 0 {
			b := &app.eq.bands[target]
			b.q = clamp(b.q * math.pow(1.1, f64(wheel)), dsp.Q_MIN, dsp.Q_MAX)
			settle()
			select_band(target)
		}
	}
	if rl.IsMouseButtonPressed(.RIGHT) && node >= 0 {
		remove_band(node)
		return
	}
	if !rl.IsMouseButtonPressed(.LEFT) { return }

	now := rl.GetTime()
	double := now - g.last_press < 0.35 && rl.Vector2Distance(mouse, g.last_pos) < 6
	g.last_press = 0 if double else now
	g.last_pos = mouse
	ui.active = id

	if q_index >= 0 {
		g.q_dragging = true
		g.q_press_x = mouse.x
		g.q_press_q = app.eq.bands[q_index].q
		select_band(q_index)
		_ = q_side
		return
	}
	switch {
	case double && node >= 0:
		app.eq.bands[node].enabled = !app.eq.bands[node].enabled
		g.dragging = false
	case double:
		add_band(graph_freq(plot, mouse.x), graph_db(plot, mouse.y))
		g.dragging = app.selected >= 0
		g.drag_offset = 0
	case node >= 0:
		if !app.multi[node] { select_band(node) } else { app.selected = node }
		g.dragging = true
		g.drag_offset = node_pos(plot, app.eq.bands[node]) - mouse
	case:
		g.selecting = true
		g.sel_start = mouse
		g.sel_now = mouse
	}
}

// Takes the held band to `freq` and `gain`, and the other marked bands along. They stop
// together when the first reaches a limit, so their arrangement never changes.
move_selection :: proc(freq, gain: f64) {
	held := app.eq.bands[app.selected]
	low, high, bottom, top := held.freq, held.freq, held.gain, held.gain
	for b, i in app.eq.bands[:app.eq.count] {
		if !app.multi[i] { continue }
		low, high = min(low, b.freq), max(high, b.freq)
		if dsp.has_gain(b.type) { bottom, top = min(bottom, b.gain), max(top, b.gain) }
	}
	ratio := clamp(freq / held.freq, dsp.FREQ_MIN / low, dsp.FREQ_MAX / high)
	rise := clamp(gain - held.gain, -dsp.GAIN_MAX - bottom, dsp.GAIN_MAX - top) if dsp.has_gain(held.type) else 0
	for &b, i in app.eq.bands[:app.eq.count] {
		if !app.multi[i] && i != app.selected { continue }
		b.freq *= ratio
		if dsp.has_gain(b.type) { b.gain += rise }
		b = dsp.band_clamped(b) // rounding only
	}
}

@(private="file")
commit_selection :: proc(plot: rl.Rectangle) {
	g := &app.graph
	a, b := g.sel_start, g.sel_now
	if rl.Vector2Distance(a, b) < 4 {
		select_band(-1)
		return
	}
	r := rl.Rectangle{min(a.x, b.x), min(a.y, b.y), abs(a.x - b.x), abs(a.y - b.y)}
	for &m in app.multi { m = false }
	first := -1
	for band, i in app.eq.bands[:app.eq.count] {
		p := node_pos(plot, band)
		if rl.CheckCollisionPointRec(p, r) {
			app.multi[i] = true
			if first < 0 { first = i }
		}
	}
	app.selected = first
}
