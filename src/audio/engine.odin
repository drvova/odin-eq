// Real-time audio path: captures what Windows plays to one output device,
// processes it, and plays the result on another output device.
//
//   capture thread -> Link -> render thread -> Out_Ring -> device thread
//   Odin EQ Cable driver  ---^
//
// The cable replaces the first two stages: the render thread reads it directly.
//
// The render thread runs: clock correction, convolution, plugins, upsampling, test signal,
// equalizer, monitoring, volume and automatic headroom. Everything adjusted by ear sits after the
// long filters, so changes are heard at once whatever their delay.
package audio

import "base:runtime"
import "core:math"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ma "vendor:miniaudio"

import "../dsp"
import "../vst3"

@(private) LATENCY_SECONDS :: 0.025 // capture buffer
@(private) PERIOD_MS       :: 10
@(private) BLOCK           :: 256
@(private) MAX_FACTOR      :: 16
MAX_PLUGINS :: 8

Device :: struct {
	id:         ma.device_id,
	name:       string, // owned by the engine
	is_default: bool,
}

Filter_Length :: enum { Short, Long, Extreme }

// Taps per source sample. Multiplied by the factor this gives the filter length:
// Extreme at 16x is 7,340,032 taps.
FILTER_TAPS := [Filter_Length]int{.Short = 2048, .Long = 32_768, .Extreme = 458_752}

@(private) FILTER_BLOCK := [Filter_Length]int{.Short = 512, .Long = 2048, .Extreme = 8192}

Output_Config :: struct {
	exclusive: bool,
	factor:    int, // upsampling, 1 to 16; above 1 requires exclusive
	filter:    Filter_Length,
}

@(private)
Settings :: struct {
	program: dsp.Program,
	tone:    Tone,
	monitor: Monitor_Target,
}

Meters :: struct {
	input, output: f32, // linear peak since the previous call
	clipped:       bool,
}

// Holds live device objects: allocate once and never copy or move.
Engine :: struct {
	devices:         [dynamic]Device,
	running:         bool,
	config:          Output_Config, // in effect; see engine_start
	source_rate:     f64,
	sample_rate:     f64, // of the output, where the equalizer runs
	latency:         f64, // seconds, estimated

	ctx:             ma.context_type,
	capture:         ma.device, // loopback source only
	cable:           Cable, // open when the source is the Odin EQ Cable
	playback:        ma.device, // shared mode only
	first_playback:  time.Tick, // device thread only, once playing
	exclusive:       Exclusive, // exclusive mode only

	// Triple buffer: the UI fills `back`, swaps it into `shared`, and the render
	// thread swaps `shared` for `front` when the fresh flag is set.
	settings:        [3]Settings,
	shared:          u32, // atomic: index | FRESH
	back:            u32, // UI thread
	front:           u32, // render thread

	link:            Link,
	out:             Out_Ring,

	// Render-thread state.
	renderer:        ^thread.Thread,
	stop:            bool, // atomic
	convolution:     dsp.Convolver, // block is 0 when unused
	plugins:         [MAX_PLUGINS]^vst3.Plugin, // not owned
	plugin_count:    int,
	upsampler:       dsp.Convolver, // block is 0 when unused
	generator:       Generator,
	processor:       dsp.Processor,
	dynamics:        [dsp.MAX_BANDS][2]u32, // atomic f32 bits by slot, see engine_dynamic
	night:           Night,
	night_db:        u32, // atomic f32 bits, what `night` applies now
	monitor:         Monitor_State,
	delay:           Delay,
	headroom:        Headroom,
	headroom_gain:   u32, // atomic f32 bits, what `headroom` applies now

	tap:             [TAP_FRAMES]Sample_Pair, // the latest music after EQ, a ring; see engine_tap
	tap_pos:         u64, // atomic
	recorder:        Recorder, // of the same music
	loudness:        Loudness, // of the same music, in stereo

	input_peak:      u32, // atomic f32 bits
	output_peak:     u32, // atomic f32 bits
	clipped:         u32, // atomic flag
}

@(private) FRESH :: 4

TAP_FRAMES :: 8192

engine_init :: proc(e: ^Engine) -> (error: string) {
	backends := [1]ma.backend{.wasapi}
	if r := ma.context_init(raw_data(backends[:]), 1, nil, &e.ctx); r != .SUCCESS {
		return "Windows audio (WASAPI) could not be opened."
	}
	return engine_refresh_devices(e)
}

engine_destroy :: proc(e: ^Engine) {
	engine_stop(e)
	ma.context_uninit(&e.ctx)
	for d in e.devices { delete(d.name) }
	delete(e.devices)
}

engine_refresh_devices :: proc(e: ^Engine) -> (error: string) {
	infos: [^]ma.device_info
	count: u32
	if ma.context_get_devices(&e.ctx, &infos, &count, nil, nil) != .SUCCESS {
		return "Output devices could not be listed."
	}
	for d in e.devices { delete(d.name) }
	clear(&e.devices)
	for &info in infos[:count] {
		name := strings.clone_from_cstring(cstring(raw_data(info.name[:])))
		append(&e.devices, Device{info.id, name, bool(info.isDefault)})
	}
	return ""
}

engine_find_device :: proc(e: ^Engine, name: string) -> (^Device, bool) {
	for &d in e.devices {
		if d.name == name { return &d, true }
	}
	return nil, false
}

// `impulse` may be nil. Its samples are copied, not retained. Plugins must stay loaded until
// the engine stops. Settings must be
// published again after every start, because `sample_rate` may have changed.
//
// The cable's rate follows the app playing, so the requested configuration may not
// suit it. Upsampling is then reduced, and exclusive mode given up, as far as the
// output device requires; `engine.config` holds the result.
engine_start :: proc(e: ^Engine, source_name, output_name: string, config: Output_Config, impulse: ^dsp.Impulse, plugins: []^vst3.Plugin = nil) -> (error: string) {
	engine_stop(e)
	assert(config.factor >= 1 && config.factor <= MAX_FACTOR && (config.factor == 1 || config.exclusive))
	if source_name == output_name {
		return "Source and output must be different devices, or the sound would feed back."
	}
	source, source_ok := engine_find_device(e, source_name)
	output, output_ok := engine_find_device(e, output_name)
	if !source_ok { return "The source device is not connected." }
	if !output_ok { return "The output device is not connected." }

	config := config
	output_caps: Capabilities
	if config.exclusive { output_caps = capabilities_query(output) }

	if is_cable(source.name) {
		idle_rate := capabilities_query(source).mix_rate
		if error = cable_open(&e.cable, idle_rate if idle_rate > 0 else 48_000); error != "" { return }
		for config.factor > 1 && !supports_exclusive(&output_caps, e.cable.rate * config.factor) { config.factor /= 2 }
		if !supports_exclusive(&output_caps, e.cable.rate * config.factor) { config.exclusive = false }
		e.source_rate = f64(e.cable.rate)
	} else {
		if error = capture_open(e, source); error != "" { return }
		e.source_rate = f64(e.capture.sampleRate)
	}

	e.config = config
	e.sample_rate = e.source_rate * f64(config.factor)
	e.plugin_count = copy(e.plugins[:], plugins)
	prepare(e, impulse)

	e.running = true
	e.stop = false
	e.first_playback = {}
	e.renderer = thread.create_and_start_with_data(e, render_thread)
	if e.renderer == nil { error = "The processing thread could not be started." }

	if error == "" && config.exclusive { error = rate_error(&output_caps, int(e.source_rate), config.factor) }
	if error == "" && config.exclusive {
		error = exclusive_start(&e.exclusive, output, &output_caps, int(e.sample_rate), &e.out)
	} else if error == "" {
		playback := ma.device_config_init(.playback)
		playback.playback.pDeviceID = &output.id
		playback.playback.format = .f32
		playback.playback.channels = 2
		playback.sampleRate = u32(e.sample_rate)
		playback.periodSizeInMilliseconds = PERIOD_MS
		playback.dataCallback = on_playback
		playback.pUserData = e
		if ma.device_init(&e.ctx, &playback, &e.playback) != .SUCCESS {
			error = "The output device could not be opened. Another app may hold it in exclusive mode."
		} else if ma.device_start(&e.playback) != .SUCCESS {
			error = "The output device could not be started."
		}
	}
	if error == "" && e.cable.handle == nil && ma.device_start(&e.capture) != .SUCCESS {
		error = "The source device could not be started."
	}
	if error != "" { engine_stop(e) }
	return
}

@(private="file")
capture_open :: proc(e: ^Engine, source: ^Device) -> (error: string) {
	capture := ma.device_config_init(.loopback)
	capture.capture.pDeviceID = &source.id
	capture.capture.format = .f32 // the format of the Windows mixer itself
	capture.capture.channels = 2
	capture.periodSizeInMilliseconds = PERIOD_MS
	capture.dataCallback = on_capture
	capture.pUserData = e
	if ma.device_init(&e.ctx, &capture, &e.capture) != .SUCCESS {
		return "The source device could not be captured. Another app may hold it in exclusive mode."
	}
	return ""
}

engine_stop :: proc(e: ^Engine) {
	if !e.running { return }
	exclusive_stop(&e.exclusive)
	ma.device_uninit(&e.playback) // no effect when it was never opened
	e.playback = {}
	ma.device_uninit(&e.capture)
	e.capture = {}
	if e.renderer != nil {
		sync.atomic_store(&e.stop, true)
		sync.sema_post(&e.out.space)
		thread.destroy(e.renderer) // joins
		e.renderer = nil
	}
	cable_close(&e.cable)
	dsp.convolver_destroy(&e.convolution)
	dsp.convolver_destroy(&e.upsampler)
	e.running = false
}

// False when the engine has to be restarted: a device was unplugged or changed by
// Windows, or an app opened the cable at another sample rate.
engine_healthy :: proc(e: ^Engine) -> bool {
	if e.cable.handle != nil {
		if sync.atomic_load(&e.cable.failed) || sync.atomic_load(&e.cable.changed) { return false }
	} else if !ma.device_is_started(&e.capture) {
		return false
	}
	if e.config.exclusive { return !sync.atomic_load(&e.exclusive.failed) }
	return bool(ma.device_is_started(&e.playback))
}

// UI thread only. The program must be compiled for `engine.sample_rate`.
engine_publish :: proc(e: ^Engine, program: ^dsp.Program, tone: Tone, volume_db: f64, monitor: Monitor = {}) {
	e.settings[e.back] = {program^, tone, monitor_target(monitor, volume_db, e.sample_rate)}
	e.back = sync.atomic_exchange(&e.shared, e.back | FRESH) & ~u32(FRESH)
}

engine_meters :: proc(e: ^Engine) -> Meters {
	return {
		input   = transmute(f32)sync.atomic_exchange(&e.input_peak, 0),
		output  = transmute(f32)sync.atomic_exchange(&e.output_peak, 0),
		clipped = sync.atomic_exchange(&e.clipped, 0) != 0,
	}
}

// The latest music after EQ and before the volume, oldest first. It is at
// the source rate: upsampled music holds nothing above that. A block written while this
// copies can mix in, which a display does not show.
engine_tap :: proc(e: ^Engine, out: ^[TAP_FRAMES]dsp.Frame) {
	start := sync.atomic_load(&e.tap_pos)
	for &v, i in out { f := e.tap[(start + u64(i)) % TAP_FRAMES]; v = {f64(f[0]), f64(f[1])} }
}

// How loud the music is after EQ and before the volume, since the engine started or the last reset.
engine_loudness :: proc(e: ^Engine) -> Loudness_Reading {
	if !e.running { return {NO_LOUDNESS, NO_LOUDNESS, NO_LOUDNESS, NO_LOUDNESS} }
	at :: proc(e: ^Engine, i: int) -> f64 { return f64(transmute(f32)sync.atomic_load(&e.loudness.shown[i])) }
	return {at(e, 0), at(e, 1), at(e, 2), at(e, 3)}
}

engine_loudness_reset :: proc(e: ^Engine) { sync.atomic_store(&e.loudness.reset, true) }

// What automatic headroom currently takes away, in dB: 0 or negative.
engine_headroom_db :: proc(e: ^Engine) -> f64 {
	if !e.running { return 0 }
	return 20 * math.log10(f64(transmute(f32)sync.atomic_load(&e.headroom_gain)))
}

// How loud the music is in the range of a dynamic band, in dB, and how much of its filter works, 0 to 1.
engine_dynamic :: proc(e: ^Engine, slot: int) -> (level_db, share: f64) {
	return f64(transmute(f32)sync.atomic_load(&e.dynamics[slot][0])), f64(transmute(f32)sync.atomic_load(&e.dynamics[slot][1]))
}

// What night mode takes away now, in dB: 0 or negative.
engine_night_db :: proc(e: ^Engine) -> f64 { return f64(transmute(f32)sync.atomic_load(&e.night_db)) if e.running else 0 }

// Times the output or the cable ran dry since the engine started.
engine_dropouts :: proc(e: ^Engine) -> int {
	return int(sync.atomic_load(&e.out.dropouts) + sync.atomic_load(&e.cable.underruns))
}

// Whether the source plays in step with the output, with no resampling between them.
engine_clock_synced :: proc(e: ^Engine) -> bool { return e.cable.handle != nil }

// Whether an app has the cable open without playing. Only the cable can tell; other
// sources stop when an app takes them exclusively, and then refuse to start.
engine_input_idle :: proc(e: ^Engine) -> bool {
	return e.cable.handle != nil && sync.atomic_load(&e.cable.idle)
}

engine_uses_cable :: proc(source_name: string) -> bool { return is_cable(source_name) }

@(private)
prepare :: proc(e: ^Engine, impulse: ^dsp.Impulse) {
	// Before either thread starts, drop both active and pending settings from the
	// previous stream. The initial front slot stays silent until the UI publishes.
	e.settings = {}
	e.back, e.front, e.shared = 0, 1, 2
	e.monitor = {}
	e.night, e.night_db = {}, 0
	e.delay = {}
	e.delay.fade = 1
	headroom_init(&e.headroom, e.source_rate, e.config.factor)
	e.headroom_gain = transmute(u32)f32(1)
	e.input_peak, e.output_peak, e.clipped = 0, 0, 0
	e.tap = {}
	loudness_init(&e.loudness, e.source_rate)
	link_init(&e.link, e.source_rate, LATENCY_SECONDS)
	generator_init(&e.generator, e.sample_rate)
	dsp.processor_init(&e.processor, e.sample_rate)

	delay := LOOKAHEAD // source frames
	for p in e.plugins[:e.plugin_count] {
		vst3.prepare(p, e.source_rate)
		delay += p.latency
	}
	largest_block := 0
	if impulse != nil && dsp.impulse_loaded(impulse) {
		mono := raw_data(impulse.samples[0]) == raw_data(impulse.samples[1])
		kernels: [2][]f64
		kernels[0] = dsp.impulse_resampled(impulse.samples[0], impulse.sample_rate, e.source_rate)
		kernels[1] = kernels[0] if mono else dsp.impulse_resampled(impulse.samples[1], impulse.sample_rate, e.source_rate)
		block := 512
		for block < 8192 && len(kernels[0]) > block * 64 { block *= 2 }
		dsp.convolver_init(&e.convolution, kernels, 1, block)
		delete(kernels[0])
		if !mono { delete(kernels[1]) }
		delay += block
		largest_block = block
	}
	if e.config.factor > 1 {
		taps, block := FILTER_TAPS[e.config.filter], FILTER_BLOCK[e.config.filter]
		kernel := dsp.upsample_kernel(taps, e.config.factor)
		dsp.convolver_init(&e.upsampler, {kernel, kernel}, e.config.factor, block)
		delete(kernel)
		delay += block + taps / 2
		largest_block = max(largest_block, block)
	}

	// Shared mode takes three periods at once when it starts. A larger transform takes
	// longer in one go, so it needs a deeper reserve.
	depth := 0.020 if e.config.exclusive else 0.035
	if largest_block > 2048 { depth = 0.100 }
	out_ring_init(&e.out, int(depth * e.sample_rate))
	// Buffers on both ends plus one device period for playback and, on loopback, capture.
	input := CABLE_SECONDS if e.cable.handle != nil else LATENCY_SECONDS + PERIOD_MS / 1000.0
	e.latency = input + depth + PERIOD_MS / 1000.0 + f64(delay) / e.source_rate
}

@(private="file")
render_thread :: proc(data: rawptr) {
	e := (^Engine)(data)
	task: u32
	boost := AvSetMmThreadCharacteristicsW("Pro Audio", &task)
	defer if boost != nil { AvRevertMmThreadCharacteristics(boost) }
	for !sync.atomic_load(&e.stop) {
		if out_ring_wants(&e.out) { render_block(e) } else { sync.sema_wait(&e.out.space) }
	}
}

@(private)
render_block :: proc(e: ^Engine) {
	adjusted := sync.atomic_load(&e.shared) & FRESH != 0
	if adjusted {
		e.front = sync.atomic_exchange(&e.shared, e.front) & ~u32(FRESH)
		dsp.processor_set(&e.processor, &e.settings[e.front].program)
	}
	settings := &e.settings[e.front]

	source: [BLOCK]dsp.Frame
	if e.cable.handle != nil { cable_read(&e.cable, source[:]) } else { link_read(&e.link, source[:]) }
	discard_invalid(source[:])
	raise_peak(&e.input_peak, block_peak(source[:]))
	if e.convolution.block > 0 { dsp.convolver_run(&e.convolution, source[:], source[:]) }
	for p in e.plugins[:e.plugin_count] { vst3.run(p, source[:]) }
	if e.plugin_count > 0 { discard_invalid(source[:]) }

	buffer: [BLOCK * MAX_FACTOR]dsp.Frame
	block := buffer[:BLOCK * e.config.factor]
	if e.upsampler.block > 0 { dsp.convolver_run(&e.upsampler, source[:], block) } else { copy(block, source[:]) }

	generator_run(&e.generator, settings.tone, block)
	dsp.processor_run(&e.processor, block)
	for slot in e.processor.listening[:e.processor.listeners] {
		level_db, share := dsp.processor_dynamic(&e.processor, slot)
		sync.atomic_store(&e.dynamics[slot][0], transmute(u32)f32(level_db))
		sync.atomic_store(&e.dynamics[slot][1], transmute(u32)f32(share))
	}
	music: [BLOCK]dsp.Frame
	for &frame, i in music {
		frame = block[i * e.config.factor]
		e.tap[(e.tap_pos + u64(i)) % TAP_FRAMES] = {f32(frame[0]), f32(frame[1])}
	}
	recorder_push(&e.recorder, e.source_rate, music[:])
	loudness_run(&e.loudness, music[:])
	sync.atomic_store(&e.tap_pos, e.tap_pos + BLOCK)
	night_run(&e.night, settings.monitor.night, settings.monitor.night_lufs, e.loudness.energy, BLOCK / e.source_rate, block)
	sync.atomic_store(&e.night_db, transmute(u32)f32(e.night.gain_db))
	monitor_run(&e.monitor, settings.monitor, e.generator.alpha, block)
	delay_run(&e.delay, settings.monitor.delay, e.sample_rate, block)
	headroom_run(&e.headroom, settings.monitor.headroom, adjusted, block)
	sync.atomic_store(&e.headroom_gain, transmute(u32)f32(e.headroom.gain))

	peak := block_peak(block)
	raise_peak(&e.output_peak, peak)
	if peak > 1 { sync.atomic_store(&e.clipped, 1) }
	out_ring_write(&e.out, block)
}

@(private="file")
on_capture :: proc "c" (device: ^ma.device, _, input: rawptr, frame_count: u32) {
	context = runtime.default_context()
	e := (^Engine)(device.pUserData)
	if input == nil { return }
	link_write(&e.link, ([^]Sample_Pair)(input)[:frame_count])
}

@(private="file")
on_playback :: proc "c" (device: ^ma.device, output, _: rawptr, frame_count: u32) {
	context = runtime.default_context()
	e := (^Engine)(device.pUserData)
	// Windows fills its whole buffer at once when playback starts, which is more than
	// the reserve holds. Leave that first burst silent; miniaudio has cleared it.
	START_BURST :: 5 * time.Millisecond
	if e.first_playback == {} { e.first_playback = time.tick_now() }
	if time.tick_since(e.first_playback) < START_BURST { return }
	out := ([^]Sample_Pair)(output)[:frame_count]
	buffer: [BLOCK]dsp.Frame
	for start := 0; start < len(out); start += BLOCK {
		target := out[start:min(start + BLOCK, len(out))]
		block := buffer[:len(target)]
		out_ring_read(&e.out, block)
		for frame, i in block { target[i] = {f32(frame[0]), f32(frame[1])} }
	}
}

// Filters remember their input, so a single invalid sample from another app would
// otherwise spoil the sound until the engine restarts.
@(private)
discard_invalid :: proc(block: []dsp.Frame) {
	for &frame in block {
		for &sample in frame {
			if math.is_nan(sample) || math.is_inf(sample) { sample = 0 }
		}
	}
}

@(private="file")
raise_peak :: proc(peak: ^u32, value: f32) {
	// A reset racing with this store can only lose one block of meter history.
	if value > transmute(f32)sync.atomic_load(peak) { sync.atomic_store(peak, transmute(u32)value) }
}

@(private="file")
block_peak :: proc(block: []dsp.Frame) -> (peak: f32) {
	for f in block { peak = max(peak, f32(abs(f[0])), f32(abs(f[1]))) }
	return
}
