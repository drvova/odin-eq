// Contract between the driver and EQ. src/audio/cable.odin mirrors these layouts.
#pragma once

#define ODINEQ_DEVICE_NAME  L"\\Device\\OdinEQ"
#define ODINEQ_LINK_NAME    L"\\DosDevices\\Global\\OdinEQ" // user mode opens \\.\OdinEQ

// Vendor range. PortCls device objects never carry this type, so it also tells the
// control device apart in the shared dispatch routine.
#define ODINEQ_DEVICE_TYPE  0x8E51
#define ODINEQ_PROTOCOL     1u

// Input: Exchange_Request. Output: Exchange_Reply followed by audio.
// Sets the clock trim and takes up to the remaining output space of queued audio.
// Never waits. An output of exactly sizeof(Exchange_Reply) only queries.
#define ODINEQ_IOCTL_EXCHANGE CTL_CODE(ODINEQ_DEVICE_TYPE, 0x801, METHOD_OUT_DIRECT, FILE_READ_ACCESS | FILE_WRITE_ACCESS)

enum Stream_State : unsigned int {
    STREAM_NONE    = 0, // no app or mixer has the device open
    STREAM_IDLE    = 1, // open, not playing
    STREAM_RUNNING = 2,
};

struct Exchange_Request {
    unsigned int version;   // ODINEQ_PROTOCOL
    int          trim_ppb;  // clock speed offset in parts per billion, clamped to +-MAX_TRIM_PPB
};

struct Exchange_Reply {
    unsigned int       version;
    unsigned int       generation;     // changes when a stream opens in another format; 0 before the first
    unsigned int       state;          // Stream_State
    unsigned int       rate;           // Hz; 0 before the first stream
    unsigned short     channels;
    unsigned short     container_bits; // 16, 24 or 32
    unsigned short     valid_bits;     // left-aligned in the container
    unsigned short     frame_bytes;
    unsigned int       audio_bytes;    // audio following this header
    unsigned int       queued_bytes;   // left in the driver after this call
    unsigned long long lost_bytes;     // discarded in this format because EQ was late
};

static_assert(sizeof(Exchange_Request) == 8, "layout is shared with EQ");
static_assert(sizeof(Exchange_Reply) == 40, "layout is shared with EQ");
