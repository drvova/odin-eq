package main

import "core:fmt"
import "core:math"

import "audio"
import "dsp"

// Finds by ear where left and right differ, in the headphones or in the ears. The same noise plays
// on both sides, and whoever hears it off the middle moves it there, one octave after the other.
// The balance knob cannot do this, because the difference is rarely the same everywhere.

@(private="file", rodata) FREQS := [?]f64{63, 125, 250, 500, 1000, 2000, 4000, 8000}
@(private="file", rodata) NAMES := []string{"63", "125", "250", "500", "1k", "2k", "4k", "8k"}

@(private="file")
balance: struct {
	step:   int,
	paused: bool,
	moved:  [len(FREQS)]f64, // dB, how much louder the right side has to be; negative for the left
}

open_balance :: proc() {
	switch {
	case !app.engine.running: note("Start EQ first, then match left and right."); return
	case app.monitor.mute:    note("Unmute first, or you cannot hear the noise."); return
	}
	balance = {}
	listening_test_open(.Balance)
}

// What plays while matching, instead of what the tone panel is set to.
balance_tone :: proc() -> audio.Tone {
	return {on = !balance.paused, signal = .Third_Octave_Noise, freq = FREQS[balance.step], level_db = app.tone.level_db, pan_db = balance.moved[balance.step]}
}

@(private="file")
apply_balance :: proc() {
	gains: [len(FREQS)]f64
	dsp.balance_fit(FREQS[:], balance.moved[:], gains[:], display_rate())
	added := 0
	for freq, i in FREQS {
		if abs(gains[i]) < 0.1 { continue }
		if _, ok := dsp.band_add(&app.eq, dsp.balance_band(freq, gains[i])); !ok { warn("The limit of %d bands is reached.", dsp.MAX_BANDS); return }
		added += 1
	}
	if added == 0 { note("Left and right already match, so nothing was added."); return }
	select_band(-1)
	note("Added %s to match left and right. Ctrl+Z removes them.", counted(added, "band"))
}

draw_balance_dialog :: proc(w, h: f32) {
	r := dialog_frame("Match left and right by ear", w, h, 560, 330)
	x, y, width := r.x + 20, r.y + 53, r.width - 40
	text({x, y, width, 20}, "Move each noise until it sits exactly in the middle of your head. Closing your eyes helps.", theme.muted, .Small)
	y += 34
	segmented({"balance-step", 0}, {x, y, width, 34}, &balance.step, NAMES, theme.tone)
	y += 56

	moved := &balance.moved[balance.step]
	SIDE :: 46
	text({x, y, SIDE, 28}, "Left", theme.muted)
	text({x + width - SIDE, y, SIDE, 28}, "Right", theme.muted, .Body, .Right)
	explain({x + SIDE, y, width - 2 * SIDE, 28}, "Drag it to the side the noise should move to. Shift is finer")
	ruler({"balance-move", 0}, {x + SIDE + 8, y + 4, width - 2 * SIDE - 16, 20}, moved, -12, 12, theme.tone)
	y += 34
	shown := math.round(moved^ * 10) / 10
	state := "Not moved" if shown == 0 else fmt.tprintf("%s side %.1f dB quieter", "Left" if shown > 0 else "Right", abs(shown))
	text({x, y, width, 22}, state, theme.muted if shown == 0 else theme.text, .Body, .Center)
	if icon_button({"balance-reset", 0}, {x + width / 2 + 104, y - 1, 24, 24}, .Reset, "Back to the middle", theme.tone, shown != 0, 14) { moved^ = 0 }
	y += 40

	explain({x, y, width, 28}, "The volume of EQ itself")
	text({x, y, 70, 28}, "Volume", theme.muted)
	wedge({"balance-volume", 0}, {x + 78, y + 5, 230, 18}, &app.volume_db, -60, 0, theme.accent)
	number_field({"balance-volume-value", 0}, {x + 316, y + 2, 76, 24}, &app.volume_db, -80, 0, .Decibels, boxed = false, align = .Right)
	if button({"balance-pause", 0}, {x + width - 84, y - 1, 84, 30}, "Play" if balance.paused else "Pause") { balance.paused = !balance.paused }

	y = r.y + r.height - 52
	if button({"balance-cancel", 0}, {x, y, 120, 36}, "Cancel") { app.dialog = .None }
	last := balance.step == len(FREQS) - 1
	if !last && button({"balance-next", 0}, {r.x + r.width - 268, y, 120, 36}, "Next") { balance.step += 1 }
	if primary_button({"balance-apply", 0}, {r.x + r.width - 140, y, 120, 36}, "Add bands", enabled = balance.moved != {}) {
		apply_balance()
		app.dialog = .None
	}
}
