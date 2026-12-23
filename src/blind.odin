package main

import "core:fmt"
import "core:math"
import "core:math/rand"

import "dsp"

// Whether the difference between A and B can be heard at all: X is one of them, and the user says
// which. The number of rounds is fixed and the score hidden until the end, because stopping after
// a lucky streak would prove nothing.

@(private="file") ROUNDS :: 10

@(private="file")
blind: struct {
	x_is_b:  bool,
	choice:  int, // what plays: 0 for A, 1 for B, 2 for X
	round:   int,
	right:   int,
}

// What a listening test began with. Hot keys, the phone or an app that closes can still change it,
// and then the answers so far belong to another sound.
@(private="file")
tested: struct { eq: dsp.State, slot: int, bypass: bool }

listening_test_open :: proc(dialog: Dialog) {
	tested = {app.eq, app.slot, app.bypass}
	app.dialog = dialog
}

listening_test_update :: proc() {
	if app.dialog != .Blind && app.dialog != .Balance { return }
	switch {
	case !app.engine.running: warn("The test ended, because EQ stopped.")
	case app.slot != tested.slot || app.eq != tested.eq || app.bypass != tested.bypass: warn("The test ended, because the EQ or the output changed.")
	case: return
	}
	app.dialog = .None
}

// Whether the reference plays instead of the present EQ.
reference_heard :: proc() -> bool {
	if app.dialog == .Blind { return blind.choice == 1 || (blind.choice == 2 && blind.x_is_b) }
	if app.dialog == .Balance { return false }
	return app.compare.enabled && app.compare.listen_b
}

open_blind :: proc() {
	switch {
	case !app.engine.running: note("The blind test needs music. Start EQ first."); return
	case app.bypass:          note("Turn Bypass off for the blind test, or A sounds like no EQ."); return
	case app.eq == app.compare.reference && !app.compare.only_change:
		note("A and B are the same. Choose another reference for B first."); return
	}
	if app.compare.only_change { set_reference({auto_preamp = true}, "") }
	// A louder sound seems better, so an unequal level would give it away.
	app.compare.enabled, app.compare.match = true, true
	listening_test_open(.Blind)
	restart()
}

@(private="file")
restart :: proc() {
	blind = {}
	next_round()
}

@(private="file")
next_round :: proc() {
	blind.x_is_b = rand.int_max(2) == 1
	blind.choice = 2
}

@(private="file")
judge :: proc(b: bool) {
	if b == blind.x_is_b { blind.right += 1 }
	blind.round += 1
	if blind.round < ROUNDS { next_round() } else { blind.choice = 0 }
}

// How often pure guessing gets at least this many right.
@(private="file")
guessing :: proc(right, rounds: int) -> (chance: f64) {
	ways := 1.0 // of getting k right
	for k in 0 ..= rounds {
		if k >= right { chance += ways }
		ways = ways * f64(rounds - k) / f64(k + 1)
	}
	return chance / math.pow(2, f64(rounds))
}

draw_blind_dialog :: proc(w, h: f32) {
	r := dialog_frame("Blind test", w, h, 520, 292)
	x, y, width := r.x + 20, r.y + 53, r.width - 40
	done := blind.round == ROUNDS
	if done {
		chance := guessing(blind.right, ROUNDS)
		heard := chance < 0.05
		text({x, y + 8, width, 34}, fmt.tprintf("%d of %d right", blind.right, ROUNDS), theme.accent if heard else theme.text, .Title, .Center)
		text({x, y + 48, width, 24}, "You can hear the difference." if heard else "This does not show that you hear a difference.", theme.text, .Body, .Center)
		text({x, y + 76, width, 20}, fmt.tprintf("Pure guessing does at least as well in %s of tests.", "nearly all" if chance > 0.99 else fmt.tprintf("%.*f %%", 1 if chance < 0.1 else 0, chance * 100)), theme.muted, .Small, .Center)
	} else {
		text({x, y, width, 20}, "X is either A or B. Listen to all three as often as you like, then decide.", theme.muted, .Small)
		segmented({"blind-play", 0}, {x, y + 32, width, 40}, &blind.choice, {"A: your EQ", "B: reference", "X"}, theme.accent)
		half := (width - 12) / 2
		if button({"blind-a", 0}, {x, y + 92, half, 44}, "X is A") { judge(false) }
		if button({"blind-b", 0}, {x + half + 12, y + 92, half, 44}, "X is B") { judge(true) }
	}
	y = r.y + r.height - 52
	if done {
		if button({"blind-again", 0}, {x, y, 120, 36}, "Again") { restart() }
	} else {
		text({x, y, 200, 36}, fmt.tprintf("Round %d of %d", blind.round + 1, ROUNDS), theme.muted, .Small)
	}
	if primary_button({"blind-close", 0}, {r.x + r.width - 140, y, 120, 36}, "Done" if done else "Stop") { app.dialog = .None }
}
