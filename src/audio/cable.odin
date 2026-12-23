package audio

import "core:math"
import "core:strings"
import "core:sync"
import win "core:sys/windows"

import "../dsp"

// Reads the virtual output device in driver/. Its clock is steered to the output
// device's, so the audio arrives exactly as the app wrote it, without resampling.

@(private="file") CABLE_NAME    :: "Odin EQ Cable" // DeviceName in driver/odineq.inf
@(private)         CABLE_SECONDS :: 0.020 // queue kept in the driver; covers one output period

// Layouts and values of driver/protocol.h.
@(private="file") PROTOCOL       :: 1
@(private="file") IOCTL_EXCHANGE :: 0x8E51_E006
@(private="file") MAX_TRIM_PPB   :: 1_000_000

@(private="file") ERROR_BUSY :: 170 // the driver serves one reader at a time

@(private="file")
Exchange_Request :: struct { version: u32, trim_ppb: i32 }

@(private="file")
Stream_State :: enum u32 { None, Idle, Running }

@(private="file")
Exchange_Reply :: struct {
	version, generation: u32,
	state:               Stream_State,
	rate:                u32,
	channels, container_bits, valid_bits, frame_bytes: u16,
	audio_bytes, queued_bytes: u32,
	lost_bytes:          u64,
}
#assert(size_of(Exchange_Request) == 8 && size_of(Exchange_Reply) == 40)

@(private="file")
Packet :: struct {
	using reply: Exchange_Reply,
	audio:       [BLOCK * 8]byte, // largest frame: 2 x 32 bit
}
#assert(offset_of(Packet, audio) == size_of(Exchange_Reply))

// Everything but `changed` and `failed` belongs to the render thread while running.
@(private)
Cable :: struct {
	handle:      win.HANDLE, // nil when closed
	rate:        int, // the rate the engine was built for
	generation:  u32,
	frame_bytes: int,
	primed:      bool,
	fade:        f64, // below 1 only after audio had to be skipped
	steering:    Steering,
	trim_ppb:    i32,
	underruns:   u64, // atomic
	changed:     bool, // atomic, the stream moved to another rate
	failed:      bool, // atomic, the driver went away
	idle:        bool, // atomic, an app has the cable open but is not playing
}

// Turns the queue length into a clock trim. The law and its constants are those of
// Link, with the correction applied to the source's clock instead of by resampling.
@(private)
Steering :: struct {
	rate, target, fill: f64, // frames
}

@(private)
steering_update :: proc(s: ^Steering, queued: f64, frames: int) -> (trim_ppb: i32) {
	s.fill += (queued - s.fill) * (1 - math.exp(-f64(frames) / s.rate))
	return i32(clamp((s.target - s.fill) / (s.rate * 5) * 1e9, -MAX_TRIM_PPB, MAX_TRIM_PPB))
}

@(private)
is_cable :: proc(device_name: string) -> bool { return strings.contains(device_name, CABLE_NAME) }

// `idle_rate` is assumed until an app has opened the device.
@(private)
cable_open :: proc(c: ^Cable, idle_rate: int) -> (error: string) {
	c^ = {}
	handle := win.CreateFileW(`\\.\OdinEQ`, win.GENERIC_READ | win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, 0, nil)
	if handle == win.INVALID_HANDLE_VALUE {
		if win.GetLastError() == ERROR_BUSY { return "Another copy of EQ is using the Odin EQ Cable." }
		return "The Odin EQ Cable driver is not responding. Reinstall it or choose another device."
	}
	c.handle = handle
	packet: Packet
	if !exchange(c, &packet, 0, 0) {
		cable_close(c)
		return "This version of EQ does not match the installed Odin EQ Cable driver."
	}
	c.rate = int(packet.rate) if packet.generation != 0 else idle_rate
	c.generation = packet.generation
	c.frame_bytes = int(packet.frame_bytes)
	c.steering = {rate = f64(c.rate), target = CABLE_SECONDS * f64(c.rate)}
	return ""
}

@(private)
cable_close :: proc(c: ^Cable) {
	if c.handle != nil { win.CloseHandle(c.handle) }
	c.handle = nil
}

@(private="file")
exchange :: proc(c: ^Cable, packet: ^Packet, trim_ppb: i32, audio_bytes: int) -> bool {
	request := Exchange_Request{PROTOCOL, trim_ppb}
	returned: u32
	ok := win.DeviceIoControl(c.handle, IOCTL_EXCHANGE, &request, size_of(request), packet, u32(size_of(Exchange_Reply) + audio_bytes), &returned, nil)
	return bool(ok) && int(returned) == size_of(Exchange_Reply) + int(packet.audio_bytes) && packet.version == PROTOCOL
}

// Fills `out`, with silence whenever nothing is playing.
@(private)
cable_read :: proc(c: ^Cable, out: []dsp.Frame) {
	assert(len(out) <= BLOCK)
	for &frame in out { frame = 0 }
	if sync.atomic_load(&c.failed) || sync.atomic_load(&c.changed) { return }
	packet: Packet

	if !c.primed {
		if !exchange_checked(c, &packet, c.trim_ppb, 0) || packet.queued_bytes == 0 { return }
		queued := f64(packet.queued_bytes) / f64(c.frame_bytes)
		// A sound shorter than the target must still play out once it has ended.
		if queued < c.steering.target + f64(len(out)) && packet.state == .Running { return }
		c.primed = true
		c.fade = 1
		c.steering.fill = min(queued, c.steering.target * 4)
	}

	if !exchange_checked(c, &packet, c.trim_ppb, len(out) * c.frame_bytes) { return }
	frames := int(packet.audio_bytes) / c.frame_bytes
	decode(packet.audio[:packet.audio_bytes], int(packet.container_bits), out[:frames])
	queued := f64(packet.queued_bytes) / f64(c.frame_bytes)
	c.trim_ppb = steering_update(&c.steering, queued, len(out))

	if c.fade < 1 {
		step := 1 / (0.005 * c.steering.rate)
		for &frame in out[:frames] {
			c.fade = min(1, c.fade + step)
			frame *= c.fade
		}
	}
	if frames < len(out) {
		c.primed = false
		if packet.state == .Running { sync.atomic_add(&c.underruns, 1) }
	} else if queued > c.steering.target * 4 {
		// The output was held up. Skip ahead, or the backlog would stay as delay.
		skip := int(queued - c.steering.target)
		for skip > 0 {
			count := min(skip, BLOCK)
			if !exchange_checked(c, &packet, c.trim_ppb, count * c.frame_bytes) || packet.audio_bytes == 0 { break }
			skip -= count
		}
		c.steering.fill = c.steering.target
		c.fade = 0
	}
}

// Returns false when the audio must not be used: the driver is gone or a new stream
// has replaced the one being read.
@(private="file")
exchange_checked :: proc(c: ^Cable, packet: ^Packet, trim_ppb: i32, audio_bytes: int) -> bool {
	if !exchange(c, packet, trim_ppb, audio_bytes) {
		sync.atomic_store(&c.failed, true)
		return false
	}
	sync.atomic_store(&c.idle, packet.state == .Idle)
	if packet.generation == c.generation { return true }
	c.generation = packet.generation
	c.frame_bytes = int(packet.frame_bytes)
	c.primed = false
	if int(packet.rate) != c.rate { sync.atomic_store(&c.changed, true) }
	return false
}

// Exact: every integer format fits a 64-bit float.
@(private)
decode :: proc(data: []byte, container_bits: int, out: []dsp.Frame) {
	for &frame, i in out {
		for &sample, side in frame {
			at := i * 2 + side
			switch container_bits {
			case 16: sample = f64(([^]i16)(raw_data(data))[at]) / (1 << 15)
			case 32: sample = f64(([^]i32)(raw_data(data))[at]) / (1 << 31) // 24-bit samples sit at the top
			case 24:
				b := data[at * 3:]
				sample = f64(i32(u32(b[0]) << 8 | u32(b[1]) << 16 | u32(b[2]) << 24)) / (1 << 31)
			}
		}
	}
}
