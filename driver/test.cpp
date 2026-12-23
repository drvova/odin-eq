// User-mode tests of cable.h.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vector>
#include "cable.h"

static int failures;
#define CHECK(condition, ...) do { if (!(condition)) { failures++; printf("test.cpp:%d: ", __LINE__); printf(__VA_ARGS__); puts(""); } } while (0)

static const u64 FREQUENCY = 10000000;

static void clock_is_exact_over_a_day() {
    for (u32 rate : RATES) for (int trim : {0, 37000, -MAX_TRIM_PPB, MAX_TRIM_PPB}) {
        Clock c = {0, 0, clock_step(rate, trim, FREQUENCY)};
        u64 now = 0, frames = 0;
        const u64 day = 86400 * FREQUENCY;
        while (now < day) {
            now += 1 + rand() * 40ull; // irregular calls, 0 to 131 ms apart
            if (now > day) now = day;
            frames += clock_advance(c, now);
        }
        double expected = 86400.0 * rate * (1 + trim * 1e-9);
        CHECK(frames <= expected + 1e-3 && frames >= expected - 1.001, "rate %u trim %d: %llu frames, expected %.3f", rate, trim, frames, expected);
    }
}

static void clock_ignores_time_running_backwards() {
    Clock c = {1000, 0, clock_step(48000, 0, FREQUENCY)};
    CHECK(clock_advance(c, 500) == 0 && c.last == 1000, "moved backwards");
}

// A client fills the half that is not playing at every notification, as an
// exclusive-mode app does. Every byte must arrive once, in order.
static void playback_is_bit_exact() {
    const struct { u32 container, valid; } depths[] = {{16, 16}, {24, 24}, {32, 24}, {32, 32}};
    for (u32 rate : RATES) for (auto depth : depths) {
        Format f = {rate, depth.container, depth.valid, CHANNELS * depth.container / 8};
        CHECK(format_supported(f), "format refused");
        u32 half = rate / 333 * f.frame_bytes; // 3 ms
        std::vector<u8> buffer(half * 2), storage(FIFO_BYTES), taken(rate / 25 * f.frame_bytes); // reads of up to 40 ms
        u32 written = 0; // running index, whose bytes are the signal
        auto fill = [&](u32 which) { for (u32 i = 0; i < half; i++) { buffer[which * half + i] = (u8)(written * 2654435761u >> 24); written++; } };
        fill(0); fill(1);

        Fifo fifo = {storage.data()};
        fifo_reset(fifo, f.frame_bytes);
        Playback p = {buffer.data(), half * 2, half, f.frame_bytes, 0, {0, 0, clock_step(rate, 250000, FREQUENCY)}};
        u32 next = 0, checked = 0;
        bool same = true;
        for (u64 now = 0; now < 3 * FREQUENCY; ) {
            now += 5000 + rand() % 10000; // 0.5 to 1.5 ms
            if (playback_run(p, now, &fifo)) { fill(next); next ^= 1; }
            if (rand() % 8 == 0) {
                u32 n = fifo_pop(fifo, taken.data(), (u32)(rand() / (RAND_MAX + 1.0) * taken.size()), f.frame_bytes);
                CHECK(n % f.frame_bytes == 0, "split a frame");
                for (u32 i = 0; i < n; i++) same &= taken[i] == (u8)((checked + i) * 2654435761u >> 24);
                checked += n;
            }
        }
        CHECK(same && checked > rate * 2 && fifo.lost == 0, "rate %u depth %u: corrupted after some of %u bytes, lost %llu", rate, depth.valid, checked, fifo.lost);
    }
}

static void fifo_keeps_the_newest_audio() {
    std::vector<u8> storage(FIFO_BYTES + 16, 0xEE), chunk(6 * 1000), out(FIFO_BYTES);
    Fifo f = {storage.data()};
    fifo_reset(f, 6);
    u64 total = 0;
    while (total < 5ull * FIFO_BYTES) {
        for (u8& b : chunk) b = (u8)(total++ / 6 * 31);
        fifo_push(f, chunk.data(), (u32)chunk.size());
    }
    CHECK(f.count == f.capacity && f.lost == total - f.capacity, "count %u lost %llu", f.count, f.lost);
    u32 n = fifo_pop(f, out.data(), FIFO_BYTES, 6);
    bool same = n == f.capacity;
    for (u32 i = 0; i < n; i++) same &= out[i] == (u8)((total - n + i) / 6 * 31);
    CHECK(same, "contents are not the newest audio");
    for (u32 i = 0; i < 16; i++) CHECK(storage[FIFO_BYTES + i] == 0xEE, "wrote past the end");

    std::vector<u8> huge(FIFO_BYTES * 2 / 6 * 6);
    for (size_t i = 0; i < huge.size(); i++) huge[i] = (u8)(i / 6);
    fifo_push(f, huge.data(), (u32)huge.size());
    CHECK(f.count == f.capacity && fifo_pop(f, out.data(), 6, 6) == 6 && out[0] == (u8)((huge.size() - f.capacity) / 6), "oversized push");
    CHECK(storage[FIFO_BYTES] == 0xEE, "oversized push wrote past the end");
}

static void stall_and_disconnect_are_safe() {
    std::vector<u8> buffer(4800), storage(FIFO_BYTES);
    Fifo f = {};
    fifo_reset(f, 4);
    Playback p = {buffer.data(), 4800, 2400, 4, 0, {0, 0, clock_step(48000, 0, FREQUENCY)}};
    CHECK(playback_run(p, 3600 * FREQUENCY, &f), "no notification after a stall");
    CHECK(p.position == 3600ull * 48000 * 4 - 4 || p.position == 3600ull * 48000 * 4, "position %llu", p.position);
    CHECK(f.count == 0 && f.lost == 0 && fifo_pop(f, buffer.data(), 100, 4) == 0, "stored without a reader");
    f.data = storage.data();
    playback_run(p, 7200 * FREQUENCY, &f);
    CHECK(f.count == 4800, "one lap expected, got %u", f.count);
}

static void formats_are_checked() {
    CHECK(!format_supported({48001, 16, 16, 4}), "rate");
    CHECK(!format_supported({48000, 32, 20, 8}), "depth");
    CHECK(!format_supported({48000, 16, 24, 4}), "valid bits above container");
    CHECK(!format_supported({48000, 16, 16, 0}), "frame size");
}

int main() {
    clock_is_exact_over_a_day();
    clock_ignores_time_running_backwards();
    playback_is_bit_exact();
    fifo_keeps_the_newest_audio();
    stall_and_disconnect_are_safe();
    formats_are_checked();
    printf(failures ? "%d checks FAILED\n" : "All cable tests passed\n", failures);
    return failures != 0;
}
