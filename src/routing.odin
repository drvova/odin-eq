package main

import "audio"

// Points Windows at the captured device while EQ runs, and back afterwards, so apps are
// neither silent when EQ is closed nor unprocessed when it runs. Only when the user
// turned this on; otherwise the Windows output is never touched.

route_apply :: proc() {
	if !app.route || !app.engine.running || source_is_default() { return }
	source, ok := audio.engine_find_device(app.engine, app.source)
	if !ok { return }
	// Kept over a change of the captured device, and in the settings in case of a crash.
	if app.route_back == "" {
		for d in app.engine.devices { if d.is_default { set_string(&app.route_back, d.name) } }
	}
	if !audio.device_make_default(source) { warn("The Windows output could not be changed. Choose it in the sound settings."); return }
	refresh_devices()
}

route_restore :: proc() {
	if app.route_back == "" { return }
	audio.engine_refresh_devices(app.engine)
	// Leave it alone if the user chose something else in the meantime.
	if source_is_default() {
		device, ok := audio.engine_find_device(app.engine, app.route_back)
		if !ok { device, ok = audio.engine_find_device(app.engine, app.output) }
		if ok { audio.device_make_default(device) }
	}
	set_string(&app.route_back, "")
	refresh_devices()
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
