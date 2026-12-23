package main

import "audio"

// Points Windows at the captured device while EQ runs, and back afterwards, so apps are
// neither silent when EQ is closed nor unprocessed when it runs. Only when the user
// turned this on; otherwise the Windows output is never touched. An output the user
// chooses in Windows meanwhile stays, until EQ is turned off and on again.

// After a crash Windows may still point at the captured device.
route_init :: proc() {
	if source_is_default() { set_string(&app.route_to, app.source) } else { set_string(&app.route_back, "") }
}

route_apply :: proc() {
	if !app.route || !app.engine.running { return }
	refresh_devices()
	current := default_output()
	source, ok := audio.engine_find_device(app.engine, app.source)
	if !ok || current == app.source || (app.route_back != "" && current != app.route_to) { return }
	if !audio.device_make_default(source) { warn("The Windows output could not be changed. Choose it in the sound settings."); return }
	// Kept over a change of the captured device, and in the settings in case of a crash.
	if app.route_back == "" { set_string(&app.route_back, current) }
	set_string(&app.route_to, app.source)
	refresh_devices()
}

route_restore :: proc() {
	if app.route_back == "" { return }
	refresh_devices()
	if default_output() == app.route_to {
		device, ok := audio.engine_find_device(app.engine, app.route_back)
		if !ok { device, ok = audio.engine_find_device(app.engine, app.output) }
		if !ok || !audio.device_make_default(device) {
			// `route_back` stays, so that the next stop or launch tries again.
			warn("The Windows output could not be changed back. Choose it in the sound settings.")
			return
		}
	}
	set_string(&app.route_back, "")
	refresh_devices()
}

@(private="file")
default_output :: proc() -> string {
	for d in app.engine.devices { if d.is_default { return d.name } }
	return ""
}

// The user asks for it, so it also replaces an output chosen in Windows meanwhile.
route_now :: proc() {
	app.route = true
	set_string(&app.route_back, "")
	route_apply()
	if source_is_default() { note("Apps now play through EQ. The Windows output changes back when EQ stops.") }
}

// The user turns EQ on or off, as opposed to a restart.
toggle_power :: proc() {
	if audio_wanted() {
		stop_audio()
		route_restore()
	} else {
		start_audio()
	}
}
