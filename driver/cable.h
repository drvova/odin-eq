// Timing and data movement of the virtual cable. Pure integer code without kernel
// calls, so test.cpp runs exactly what the driver runs. The caller provides locking.
#pragma once

#include <intrin.h>

// The driver kit's intrin.h predates this one.
extern "C" unsigned __int64 _udiv128(unsigned __int64 high, unsigned __int64 low, unsigned __int64 divisor, unsigned __int64* remainder);
#pragma intrinsic(_udiv128)

typedef unsigned char      u8;
typedef unsigned int       u32;
typedef unsigned long long u64;

const u32 CHANNELS     = 2;
const int MAX_TRIM_PPB = 1000000;  // 0.1 %, several times the error of any real DAC clock
const u32 FIFO_BYTES   = 2 << 20;  // 0.34 s of 768 kHz 32-bit stereo

constexpr u32 RATES[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000, 705600, 768000};

struct Format {
    u32 rate;
    u32 container_bits;
    u32 valid_bits;
    u32 frame_bytes;
};

inline bool format_equal(const Format& a, const Format& b) {
    return a.rate == b.rate && a.container_bits == b.container_bits && a.valid_bits == b.valid_bits && a.frame_bytes == b.frame_bytes;
}

inline bool format_supported(const Format& f) {
    bool rate = false;
    for (u32 r : RATES) rate |= r == f.rate;
    bool depth = (f.container_bits == 16 && f.valid_bits == 16) ||
                 (f.container_bits == 24 && f.valid_bits == 24) ||
                 (f.container_bits == 32 && (f.valid_bits == 24 || f.valid_bits == 32));
    return rate && depth && f.frame_bytes == CHANNELS * f.container_bits / 8;
}

// Converts performance counter time to frames at a finely adjustable rate. `step` is
// frames per tick as a 0.64 fixed-point fraction, so nothing accumulates but the
// 2^-64 truncation of the step itself.
struct Clock {
    u64 last;
    u64 fraction;
    u64 step;
};

// Requires a counter faster than 768,768 Hz; Windows on x64 uses 10 MHz.
inline u64 clock_step(u32 rate, int trim_ppb, u64 frequency) {
    u64 remainder;
    return _udiv128(rate * (u64)(1000000000 + trim_ppb), 0, frequency * 1000000000, &remainder);
}

inline u64 clock_advance(Clock& c, u64 now) {
    if (now <= c.last) return 0; // counters read on two processors may arrive out of order
    u64 whole;
    u64 part = _umul128(now - c.last, c.step, &whole);
    c.last = now;
    c.fraction += part;
    return whole + (c.fraction < part);
}

// Byte queue that keeps the newest audio. `data` is null while EQ is not connected,
// and audio is then discarded. `capacity` is always a whole number of frames.
struct Fifo {
    u8* data;
    u32 capacity;
    u32 start;
    u32 count;
    u64 lost;
};

inline void fifo_reset(Fifo& f, u32 frame_bytes) {
    f.capacity = FIFO_BYTES - FIFO_BYTES % frame_bytes;
    f.start = f.count = 0;
    f.lost = 0;
}

// `bytes` must be a whole number of frames, which keeps both ends frame-aligned.
inline void fifo_push(Fifo& f, const u8* source, u32 bytes) {
    if (!f.data) return;
    if (bytes > f.capacity) {
        f.lost += bytes - f.capacity;
        source += bytes - f.capacity;
        bytes = f.capacity;
    }
    if (bytes > f.capacity - f.count) {
        u32 drop = bytes - (f.capacity - f.count);
        f.start = (f.start + drop) % f.capacity;
        f.count -= drop;
        f.lost += drop;
    }
    u32 at = (f.start + f.count) % f.capacity;
    u32 first = bytes < f.capacity - at ? bytes : f.capacity - at;
    memcpy(f.data + at, source, first);
    memcpy(f.data, source + first, bytes - first);
    f.count += bytes;
}

inline u32 fifo_pop(Fifo& f, u8* target, u32 space, u32 frame_bytes) {
    if (!f.data) return 0;
    u32 bytes = space < f.count ? space : f.count;
    bytes -= bytes % frame_bytes;
    u32 first = bytes < f.capacity - f.start ? bytes : f.capacity - f.start;
    memcpy(target, f.data + f.start, first);
    memcpy(target + first, f.data, bytes - first);
    f.start = (f.start + bytes) % f.capacity;
    f.count -= bytes;
    return bytes;
}

// The cyclic buffer an app or the Windows mixer writes, and the point the virtual
// hardware has reached in it.
struct Playback {
    const u8* buffer;
    u32       size;         // whole frames
    u32       notify_bytes; // distance between notifications; 0 when not requested
    u32       frame_bytes;
    u64       position;     // bytes played since the last stop
    Clock     clock;
};

// Plays up to `now`, handing the audio to `sink` when there is one. Returns whether
// a notification point was passed.
inline bool playback_run(Playback& p, u64 now, Fifo* sink) {
    u64 from = p.position;
    p.position += clock_advance(p.clock, now) * p.frame_bytes;
    u64 bytes = p.position - from;
    if (bytes > p.size) bytes = p.size; // stalled for over a lap: only this much exists
    if (sink && bytes) {
        u32 at = (u32)((p.position - bytes) % p.size);
        u32 first = (u32)bytes < p.size - at ? (u32)bytes : p.size - at;
        fifo_push(*sink, p.buffer + at, first);
        fifo_push(*sink, p.buffer, (u32)bytes - first);
    }
    return p.notify_bytes && from / p.notify_bytes != p.position / p.notify_bytes;
}
