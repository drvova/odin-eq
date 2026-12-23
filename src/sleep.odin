package main

import "core:fmt"
import "core:math"
import rl "vendor:raylib"

// The sleep timer. It ends by muting and not by stopping EQ, because apps would then play straight
// to the headphones, at full volume and without EQ.

@(private="file") FADE_SECONDS :: 60.0
@(private="file") FADE_DB :: 60.0
@(private="file", rodata) MINUTES := [?]int{15, 30, 45, 60, 90}

@(private="file") sleep_at: f64 // on raylib's clock; 0 when off

// 0 turns it off.
sleep_set :: proc(minutes: f64) { sleep_at = rl.GetTime() + minutes * 60 if minutes > 0 else 0 }

sleep_update :: proc() {
	if sleep_at == 0 || rl.GetTime() < sleep_at { return }
	sleep_at = 0
	app.monitor.mute = true
	note("The sleep timer muted the sound. Press M to hear it again.")
}

// What the timer takes off the volume now, in dB.
sleep_fade_db :: proc() -> f64 {
	if sleep_at == 0 { return 0 }
	return -FADE_DB * clamp(1 - (sleep_at - rl.GetTime()) / FADE_SECONDS, 0, 1)
}

// In minutes, 0 when off.
sleep_minutes :: proc() -> int { return int(math.ceil(max(sleep_at - rl.GetTime(), 1) / 60)) if sleep_at != 0 else 0 }

// "" when off.
sleep_left :: proc() -> string { return fmt.tprintf("%d min", sleep_minutes()) if sleep_at != 0 else "" }

draw_sleep_menu :: proc(r: rl.Rectangle) {
	items := make([]string, len(MINUTES) + 1, context.temp_allocator)
	items[0] = "Off"
	for m, i in MINUTES { items[i + 1] = fmt.tprintf("%d minutes", m) }
	left := sleep_left()
	choice, _ := dropdown({"sleep", 0}, r, fmt.tprintf("%s left", left) if left != "" else "Off", items, boxed = true)
	if choice >= 0 { sleep_set(0 if choice == 0 else f64(MINUTES[choice - 1])) }
}
