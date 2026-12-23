// Odin EQ virtual output device.
//
// A render-only PortCls/WaveRT audio device without hardware. Apps play to it as to
// any output; EQ collects the audio, unmixed and unconverted when the app uses
// exclusive mode, through a private control device.
//
// The device's clock runs from the performance counter at a speed EQ trims by parts
// per billion until it matches the DAC. Source and output then share one clock and
// nothing has to be resampled. Without EQ the clock runs at nominal speed and the
// audio is discarded, so apps never stall.
//
// Everything reachable above PASSIVE_LEVEL is guarded by `cable.lock`. All code and
// data stay resident; the driver is too small for paging to be worth its hazards.

#define _NEW_DELETE_OPERATORS_ // stdunk.h's versions use a deprecated allocator
#include <initguid.h>
#include <portcls.h>
#include <stdunk.h>
#include <ksmedia.h>
#include <wdmsec.h>

#include "cable.h"
#include "protocol.h"

const ULONG TAG           = 'qEdO';
const ULONG MAX_BUFFER    = 16 << 20;  // 2.7 s at the highest format
const ULONG MAX_EXCHANGE  = 256 << 10; // bounds the copy done under the lock
const ULONG MAX_EVENTS    = 8;
const LONGLONG TICK_100NS = 10000;     // 1 ms

// {6B7E0C52-5B0D-4E0F-9A53-0E6F3C1D8A71}
DEFINE_GUID(GUID_ODINEQ_CONTROL_CLASS, 0x6b7e0c52, 0x5b0d, 0x4e0f, 0x9a, 0x53, 0x0e, 0x6f, 0x3c, 0x1d, 0x8a, 0x71);

// stdunk.lib supplies plain operator delete. The tag is a distinct type because
// POOL_FLAGS is an alias of size_t.
enum class Pool { Resident };
void* __cdecl operator new(size_t size, Pool) noexcept { return ExAllocatePool2(POOL_FLAG_NON_PAGED, size, TAG); } // zeroed
void __cdecl operator delete(void* p, size_t) noexcept { if (p) ExFreePoolWithTag(p, TAG); }
void __cdecl operator delete(void* p, Pool) noexcept { if (p) ExFreePoolWithTag(p, TAG); }

class Stream;

// One device exists per system; the fixed control device name enforces it.
static struct {
    KSPIN_LOCK     lock;
    u64            frequency;  // performance counter, constant
    PDEVICE_OBJECT control;    // PnP requests only, which are serialized
    PDEVICE_OBJECT owner;      // the audio device `control` belongs to
    bool           present;    // false once the device is being removed
    PFILE_OBJECT   reader;     // the handle EQ holds, or null
    Fifo           fifo;
    int            trim_ppb;
    Stream*        source;     // the stream feeding `fifo`, or null
    Format         format;     // of the most recent source
    u32            generation;
} cable;

static PDRIVER_DISPATCH portcls_dispatch[IRP_MJ_MAXIMUM_FUNCTION + 1];

static u64 now() { return (u64)KeQueryPerformanceCounter(nullptr).QuadPart; }

// ---- Formats ----

// Reads only within `size` bytes. Trailing data, such as format attributes, is allowed.
static NTSTATUS format_parse(const KSDATAFORMAT* data, ULONG size, Format* format) {
    const ULONG PLAIN = sizeof(KSDATAFORMAT) + sizeof(WAVEFORMATEX);
    if (size < PLAIN || data->FormatSize < PLAIN || data->FormatSize > size) return STATUS_INVALID_PARAMETER;
    if (!IsEqualGUIDAligned(data->MajorFormat, KSDATAFORMAT_TYPE_AUDIO) ||
        !IsEqualGUIDAligned(data->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) ||
        !IsEqualGUIDAligned(data->Specifier, KSDATAFORMAT_SPECIFIER_WAVEFORMATEX)) return STATUS_NO_MATCH;

    const WAVEFORMATEX* wave = (const WAVEFORMATEX*)(data + 1);
    if (wave->nChannels != CHANNELS) return STATUS_NO_MATCH;
    *format = {wave->nSamplesPerSec, wave->wBitsPerSample, wave->wBitsPerSample, wave->nBlockAlign};
    if (wave->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
        if (data->FormatSize < sizeof(KSDATAFORMAT) + sizeof(WAVEFORMATEXTENSIBLE) ||
            wave->cbSize < sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) return STATUS_INVALID_PARAMETER;
        const WAVEFORMATEXTENSIBLE* extended = (const WAVEFORMATEXTENSIBLE*)wave;
        if (!IsEqualGUID(extended->SubFormat, KSDATAFORMAT_SUBTYPE_PCM)) return STATUS_NO_MATCH;
        if (extended->dwChannelMask != KSAUDIO_SPEAKER_STEREO && extended->dwChannelMask != 0) return STATUS_NO_MATCH;
        format->valid_bits = extended->Samples.wValidBitsPerSample;
    } else if (wave->wFormatTag != WAVE_FORMAT_PCM) {
        return STATUS_NO_MATCH;
    }
    return format_supported(*format) ? STATUS_SUCCESS : STATUS_NO_MATCH;
}

// ---- Stream ----

class Stream : public IMiniportWaveRTStreamNotification, public CUnknown {
public:
    DECLARE_STD_UNKNOWN();
    DEFINE_STD_CONSTRUCTOR(Stream);
    ~Stream();
    IMP_IMiniportWaveRTStream;
    IMP_IMiniportWaveRTStreamNotification;

    NTSTATUS init(PPORTWAVERTSTREAM port, const Format& format);
    void service();             // lock held
    KSSTATE state() const { return ks_state; }

private:
    static EXT_CALLBACK tick;
    NTSTATUS allocate(ULONG requested, ULONG notifications, PMDL* mdl, ULONG* actual, ULONG* offset, MEMORY_CACHING_TYPE* cache);
    void release(PMDL mdl);

    PPORTWAVERTSTREAM port = nullptr;
    PEX_TIMER         timer = nullptr;
    Format            format = {};

    // Guarded by cable.lock.
    KSSTATE           ks_state = KSSTATE_STOP;
    Playback          playback = {}; // buffer is null until allocated
    PKEVENT           events[MAX_EVENTS] = {};
};

NTSTATUS Stream::init(PPORTWAVERTSTREAM stream_port, const Format& stream_format) {
    port = stream_port; // it owns this object, so a reference would keep both alive forever
    format = stream_format;
    timer = ExAllocateTimer(tick, this, EX_TIMER_HIGH_RESOLUTION);
    return timer ? STATUS_SUCCESS : STATUS_INSUFFICIENT_RESOURCES;
}

Stream::~Stream() {
    if (timer) ExDeleteTimer(timer, TRUE, TRUE, nullptr); // waits for a running callback
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    if (cable.source == this) cable.source = nullptr;
    KeReleaseSpinLock(&cable.lock, irql);
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::NonDelegatingQueryInterface(REFIID iid, PVOID* object) {
    if (IsEqualGUIDAligned(iid, IID_IUnknown) || IsEqualGUIDAligned(iid, IID_IMiniportWaveRTStream) ||
        IsEqualGUIDAligned(iid, IID_IMiniportWaveRTStreamNotification)) {
        *object = static_cast<IMiniportWaveRTStreamNotification*>(this);
        AddRef();
        return STATUS_SUCCESS;
    }
    *object = nullptr;
    return STATUS_INVALID_PARAMETER;
}

void Stream::service() {
    if (ks_state != KSSTATE_RUN || !playback.buffer) return;
    playback.clock.step = clock_step(format.rate, cable.source == this ? cable.trim_ppb : 0, cable.frequency);
    if (playback_run(playback, now(), cable.source == this ? &cable.fifo : nullptr)) {
        for (PKEVENT event : events) if (event) KeSetEvent(event, IO_SOUND_INCREMENT, FALSE);
    }
}

_Use_decl_annotations_
VOID Stream::tick(PEX_TIMER, PVOID context) {
    KeAcquireSpinLockAtDpcLevel(&cable.lock);
    if (context) static_cast<Stream*>(context)->service();
    KeReleaseSpinLockFromDpcLevel(&cable.lock);
}

NTSTATUS Stream::allocate(ULONG requested, ULONG notifications, PMDL* mdl, ULONG* actual, ULONG* offset, MEMORY_CACHING_TYPE* cache) {
    // Every notification interval must hold the same whole number of frames.
    ULONG unit = format.frame_bytes * (notifications ? notifications : 1);
    if (playback.buffer) return STATUS_INVALID_DEVICE_STATE;
    if (requested > MAX_BUFFER || requested < unit) return STATUS_INVALID_PARAMETER;
    ULONG size = requested - requested % unit;

    PHYSICAL_ADDRESS anywhere;
    anywhere.QuadPart = MAXLONGLONG;
    PMDL pages = port->AllocatePagesForMdl(anywhere, size);
    if (!pages) return STATUS_INSUFFICIENT_RESOURCES;
    // The allocator may deliver fewer pages than asked for.
    void* buffer = MmGetMdlByteCount(pages) >= size ? port->MapAllocatedPages(pages, MmCached) : nullptr;
    if (!buffer) {
        port->FreePagesFromMdl(pages);
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    RtlZeroMemory(buffer, MmGetMdlByteCount(pages)); // whole pages become visible to the app

    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    playback = {(const u8*)buffer, size, notifications ? size / notifications : 0, format.frame_bytes};
    // Announced now rather than on RUN, so EQ can switch the DAC's rate before playback.
    cable.source = this;
    // In the same format the new stream continues the queue, so a player that reopens
    // the device between tracks does not cut the end of the previous one.
    if (!format_equal(cable.format, format)) {
        cable.format = format;
        cable.generation++;
        fifo_reset(cable.fifo, format.frame_bytes);
    }
    KeReleaseSpinLock(&cable.lock, irql);

    *mdl = pages;
    *actual = size;
    *offset = 0;
    *cache = MmCached;
    return STATUS_SUCCESS;
}

void Stream::release(PMDL mdl) {
    if (!mdl) return;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    void* buffer = (void*)playback.buffer;
    playback = {};
    if (cable.source == this) cable.source = nullptr; // queued audio still plays out
    KeReleaseSpinLock(&cable.lock, irql);
    if (buffer) port->UnmapAllocatedPages(buffer, mdl);
    port->FreePagesFromMdl(mdl);
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::AllocateAudioBuffer(ULONG requested, PMDL* mdl, ULONG* actual, ULONG* offset, MEMORY_CACHING_TYPE* cache) {
    return allocate(requested, 0, mdl, actual, offset, cache);
}

_Use_decl_annotations_ STDMETHODIMP_(VOID) Stream::FreeAudioBuffer(PMDL mdl, ULONG) { release(mdl); }

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::AllocateBufferWithNotification(ULONG notifications, ULONG requested, PMDL* mdl, ULONG* actual, ULONG* offset, MEMORY_CACHING_TYPE* cache) {
    if (notifications < 1 || notifications > 2) return STATUS_INVALID_PARAMETER; // the documented counts
    return allocate(requested, notifications, mdl, actual, offset, cache);
}

_Use_decl_annotations_ STDMETHODIMP_(VOID) Stream::FreeBufferWithNotification(PMDL mdl, ULONG) { release(mdl); }

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::RegisterNotificationEvent(PKEVENT added) {
    NTSTATUS status = STATUS_INSUFFICIENT_RESOURCES;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    PKEVENT* slot = nullptr;
    bool known = false;
    for (PKEVENT& event : events) {
        known |= event == added;
        if (!event && !slot) slot = &event;
    }
    if (known) {
        status = STATUS_UNSUCCESSFUL;
    } else if (slot) {
        *slot = added;
        status = STATUS_SUCCESS;
    }
    KeReleaseSpinLock(&cable.lock, irql);
    return status;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::UnregisterNotificationEvent(PKEVENT removed) {
    NTSTATUS status = STATUS_NOT_FOUND;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    for (PKEVENT& event : events) {
        if (removed && event == removed) {
            event = nullptr;
            status = STATUS_SUCCESS;
        }
    }
    KeReleaseSpinLock(&cable.lock, irql);
    return status;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::SetFormat(PKSDATAFORMAT) { return STATUS_NOT_SUPPORTED; }

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::SetState(KSSTATE target) {
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    KSSTATE previous = ks_state;
    if (target == KSSTATE_RUN && previous != KSSTATE_RUN) {
        playback.clock.last = now();
        playback.clock.fraction = 0;
    } else if (target != KSSTATE_RUN) {
        service(); // account for the time up to this moment
    }
    ks_state = target;
    if (target == KSSTATE_STOP) playback.position = 0;
    KeReleaseSpinLock(&cable.lock, irql);

    if (target == KSSTATE_RUN && previous != KSSTATE_RUN) ExSetTimer(timer, -TICK_100NS, TICK_100NS, nullptr);
    if (target != KSSTATE_RUN && previous == KSSTATE_RUN) ExCancelTimer(timer, nullptr);
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::GetPosition(PKSAUDIO_POSITION position) {
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    service();
    position->PlayOffset = playback.size ? playback.position % playback.size : 0;
    KeReleaseSpinLock(&cable.lock, irql);
    position->WriteOffset = position->PlayOffset;
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(VOID) Stream::GetHWLatency(KSRTAUDIO_HWLATENCY* latency) { *latency = {}; }
_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::GetPositionRegister(KSRTAUDIO_HWREGISTER*) { return STATUS_NOT_IMPLEMENTED; }
_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Stream::GetClockRegister(KSRTAUDIO_HWREGISTER*) { return STATUS_NOT_IMPLEMENTED; }

// ---- Wave filter ----

enum { WAVE_PIN_STREAM, WAVE_PIN_BRIDGE };
enum { TOPOLOGY_PIN_WAVE, TOPOLOGY_PIN_SPEAKER };

// Windows expects every device to offer at least the default (or raw) processing mode.
// This says that streams may name a mode; Wave::GetModes lists the modes.
static KSATTRIBUTE mode_attribute = {sizeof(KSATTRIBUTE), 0, STATICGUIDOF(KSATTRIBUTEID_AUDIOSIGNALPROCESSING_MODE)};
static PKSATTRIBUTE stream_attributes[] = {&mode_attribute};
static KSATTRIBUTE_LIST stream_attribute_list = {ARRAYSIZE(stream_attributes), stream_attributes};

static KSDATARANGE_AUDIO stream_range = {
    {sizeof(KSDATARANGE_AUDIO), KSDATARANGE_ATTRIBUTES, 0, 0, STATICGUIDOF(KSDATAFORMAT_TYPE_AUDIO), STATICGUIDOF(KSDATAFORMAT_SUBTYPE_PCM), STATICGUIDOF(KSDATAFORMAT_SPECIFIER_WAVEFORMATEX)},
    CHANNELS, 16, 32, RATES[0], RATES[ARRAYSIZE(RATES) - 1],
};
static KSDATARANGE bridge_range = {sizeof(KSDATARANGE), 0, 0, 0, STATICGUIDOF(KSDATAFORMAT_TYPE_AUDIO), STATICGUIDOF(KSDATAFORMAT_SUBTYPE_ANALOG), STATICGUIDOF(KSDATAFORMAT_SPECIFIER_NONE)};
static PKSDATARANGE stream_ranges[] = {(PKSDATARANGE)&stream_range, (PKSDATARANGE)&stream_attribute_list}; // the flag above announces the list
static PKSDATARANGE bridge_ranges[] = {&bridge_range};

static PCPIN_DESCRIPTOR wave_pins[] = {
    {1, 1, 0, nullptr, {0, nullptr, 0, nullptr, ARRAYSIZE(stream_ranges), stream_ranges, KSPIN_DATAFLOW_IN, KSPIN_COMMUNICATION_SINK, &KSCATEGORY_AUDIO, nullptr, {0}}},
    {0, 0, 0, nullptr, {0, nullptr, 0, nullptr, ARRAYSIZE(bridge_ranges), bridge_ranges, KSPIN_DATAFLOW_OUT, KSPIN_COMMUNICATION_NONE, &KSCATEGORY_AUDIO, nullptr, {0}}},
};
static PCCONNECTION_DESCRIPTOR wave_connections[] = {{PCFILTER_NODE, WAVE_PIN_STREAM, PCFILTER_NODE, WAVE_PIN_BRIDGE}};

// Windows asks here whether a format would work before it opens a stream.
static NTSTATUS propose_format(PPCPROPERTY_REQUEST request) {
    if (request->Verb & KSPROPERTY_TYPE_BASICSUPPORT) {
        if (request->ValueSize == 0) {
            request->ValueSize = sizeof(ULONG);
            return STATUS_BUFFER_OVERFLOW;
        }
        if (request->ValueSize < sizeof(ULONG)) return STATUS_BUFFER_TOO_SMALL;
        *(ULONG*)request->Value = KSPROPERTY_TYPE_SET | KSPROPERTY_TYPE_BASICSUPPORT;
        request->ValueSize = sizeof(ULONG);
        return STATUS_SUCCESS;
    }
    // The instance data starts at the first field after the property header.
    if (request->InstanceSize < sizeof(KSP_PIN) - FIELD_OFFSET(KSP_PIN, PinId)) return STATUS_INVALID_PARAMETER;
    if (*(const ULONG*)request->Instance != WAVE_PIN_STREAM) return STATUS_NOT_SUPPORTED;
    if (!(request->Verb & KSPROPERTY_TYPE_SET)) return STATUS_INVALID_DEVICE_REQUEST;
    if (request->ValueSize == 0) {
        request->ValueSize = sizeof(KSDATAFORMAT) + sizeof(WAVEFORMATEXTENSIBLE);
        return STATUS_BUFFER_OVERFLOW;
    }
    Format format;
    return format_parse((const KSDATAFORMAT*)request->Value, request->ValueSize, &format);
}

static PCPROPERTY_ITEM wave_properties[] = {
    {&KSPROPSETID_Pin, KSPROPERTY_PIN_PROPOSEDATAFORMAT, KSPROPERTY_TYPE_SET | KSPROPERTY_TYPE_BASICSUPPORT, propose_format},
};
DEFINE_PCAUTOMATION_TABLE_PROP(wave_automation, wave_properties);

static PCFILTER_DESCRIPTOR wave_filter = {
    0, &wave_automation, sizeof(PCPIN_DESCRIPTOR), ARRAYSIZE(wave_pins), wave_pins,
    sizeof(PCNODE_DESCRIPTOR), 0, nullptr, ARRAYSIZE(wave_connections), wave_connections, 0, nullptr,
};

class Wave : public IMiniportWaveRT, public IMiniportAudioSignalProcessing, public CUnknown {
public:
    DECLARE_STD_UNKNOWN();
    DEFINE_STD_CONSTRUCTOR(Wave);
    IMP_IMiniportWaveRT;
    IMP_IMiniportAudioSignalProcessing;
};

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::NonDelegatingQueryInterface(REFIID iid, PVOID* object) {
    if (IsEqualGUIDAligned(iid, IID_IUnknown) || IsEqualGUIDAligned(iid, IID_IMiniport) || IsEqualGUIDAligned(iid, IID_IMiniportWaveRT)) {
        *object = static_cast<IMiniportWaveRT*>(this);
        AddRef();
        return STATUS_SUCCESS;
    }
    if (IsEqualGUIDAligned(iid, IID_IMiniportAudioSignalProcessing)) {
        *object = static_cast<IMiniportAudioSignalProcessing*>(this);
        AddRef();
        return STATUS_SUCCESS;
    }
    *object = nullptr;
    return STATUS_INVALID_PARAMETER;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::Init(PUNKNOWN, PRESOURCELIST, PPORTWAVERT) { return STATUS_SUCCESS; }

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::GetModes(ULONG pin, GUID* modes, ULONG* count) {
    if (pin >= ARRAYSIZE(wave_pins)) return STATUS_INVALID_PARAMETER;
    if (pin != WAVE_PIN_STREAM) return STATUS_NOT_SUPPORTED;
    ULONG space = *count;
    *count = 1;
    if (modes) {
        if (space < 1) return STATUS_BUFFER_TOO_SMALL;
        modes[0] = AUDIO_SIGNALPROCESSINGMODE_DEFAULT;
    }
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::GetDescription(PPCFILTER_DESCRIPTOR* description) {
    *description = &wave_filter;
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::GetDeviceDescription(PDEVICE_DESCRIPTION description) {
    RtlZeroMemory(description, sizeof(*description));
    description->Version = DEVICE_DESCRIPTION_VERSION;
    description->Master = TRUE;
    description->ScatterGather = TRUE;
    description->Dma32BitAddresses = TRUE;
    description->InterfaceType = PCIBus; // selects the DMA adapter PortCls requests but never uses
    description->MaximumLength = MAXULONG;
    return STATUS_SUCCESS;
}

// Picks the format Windows starts out with: 48 kHz and 32 bits if the client's range
// allows, otherwise the best it does allow.
_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::DataRangeIntersection(ULONG pin, PKSDATARANGE client, PKSDATARANGE, ULONG space, PVOID result, PULONG length) {
    *length = 0;
    if (pin != WAVE_PIN_STREAM) return STATUS_NOT_IMPLEMENTED; // PortCls has a default for bridge pins
    if (!IsEqualGUIDAligned(client->Specifier, KSDATAFORMAT_SPECIFIER_WAVEFORMATEX) || client->FormatSize < sizeof(KSDATARANGE_AUDIO)) return STATUS_NO_MATCH;
    const KSDATARANGE_AUDIO* range = (const KSDATARANGE_AUDIO*)client;

    u32 rate = 0, bits = 0;
    for (u32 r : RATES) {
        if (r >= range->MinimumSampleFrequency && r <= range->MaximumSampleFrequency && rate != 48000) rate = r;
    }
    for (u32 b = 16; b <= 32; b += 8) {
        if (b >= range->MinimumBitsPerSample && b <= range->MaximumBitsPerSample) bits = b;
    }
    if (!rate || !bits || range->MaximumChannels < CHANNELS) return STATUS_NO_MATCH;

    const ULONG SIZE = sizeof(KSDATAFORMAT) + sizeof(WAVEFORMATEXTENSIBLE);
    *length = SIZE;
    if (space == 0) return STATUS_BUFFER_OVERFLOW;
    if (space < SIZE || !result) return STATUS_BUFFER_TOO_SMALL;

    KSDATAFORMAT* data = (KSDATAFORMAT*)result;
    WAVEFORMATEXTENSIBLE* wave = (WAVEFORMATEXTENSIBLE*)(data + 1);
    RtlZeroMemory(result, SIZE);
    WORD frame = (WORD)(CHANNELS * bits / 8);
    data->FormatSize = SIZE;
    data->SampleSize = frame;
    data->MajorFormat = KSDATAFORMAT_TYPE_AUDIO;
    data->SubFormat = KSDATAFORMAT_SUBTYPE_PCM;
    data->Specifier = KSDATAFORMAT_SPECIFIER_WAVEFORMATEX;
    wave->Format = {WAVE_FORMAT_EXTENSIBLE, (WORD)CHANNELS, rate, rate * frame, frame, (WORD)bits, sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)};
    wave->Samples.wValidBitsPerSample = (WORD)bits;
    wave->dwChannelMask = KSAUDIO_SPEAKER_STEREO;
    wave->SubFormat = KSDATAFORMAT_SUBTYPE_PCM;
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Wave::NewStream(PMINIPORTWAVERTSTREAM* result, PPORTWAVERTSTREAM port, ULONG pin, BOOLEAN capture, PKSDATAFORMAT data) {
    *result = nullptr;
    if (pin != WAVE_PIN_STREAM || capture) return STATUS_INVALID_PARAMETER;
    Format format;
    NTSTATUS status = format_parse(data, data->FormatSize, &format);
    if (!NT_SUCCESS(status)) return status;

    Stream* stream = new (Pool::Resident) Stream(nullptr);
    if (!stream) return STATUS_INSUFFICIENT_RESOURCES;
    stream->AddRef();
    status = stream->init(port, format);
    if (NT_SUCCESS(status)) *result = stream;
    else stream->Release();
    return status;
}

// ---- Topology filter ----

// No volume or mute node: Windows then applies the volume slider in its own mixer,
// and exclusive streams pass through untouched.

static PCPIN_DESCRIPTOR topology_pins[] = {
    {0, 0, 0, nullptr, {0, nullptr, 0, nullptr, ARRAYSIZE(bridge_ranges), bridge_ranges, KSPIN_DATAFLOW_IN, KSPIN_COMMUNICATION_NONE, &KSCATEGORY_AUDIO, nullptr, {0}}},
    {0, 0, 0, nullptr, {0, nullptr, 0, nullptr, ARRAYSIZE(bridge_ranges), bridge_ranges, KSPIN_DATAFLOW_OUT, KSPIN_COMMUNICATION_NONE, &KSNODETYPE_SPEAKER, nullptr, {0}}},
};
static PCCONNECTION_DESCRIPTOR topology_connections[] = {{PCFILTER_NODE, TOPOLOGY_PIN_WAVE, PCFILTER_NODE, TOPOLOGY_PIN_SPEAKER}};
static PCFILTER_DESCRIPTOR topology_filter = {
    0, nullptr, sizeof(PCPIN_DESCRIPTOR), ARRAYSIZE(topology_pins), topology_pins,
    sizeof(PCNODE_DESCRIPTOR), 0, nullptr, ARRAYSIZE(topology_connections), topology_connections, 0, nullptr,
};

class Topology : public IMiniportTopology, public CUnknown {
public:
    DECLARE_STD_UNKNOWN();
    DEFINE_STD_CONSTRUCTOR(Topology);
    IMP_IMiniportTopology;
};

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Topology::NonDelegatingQueryInterface(REFIID iid, PVOID* object) {
    if (IsEqualGUIDAligned(iid, IID_IUnknown) || IsEqualGUIDAligned(iid, IID_IMiniport) || IsEqualGUIDAligned(iid, IID_IMiniportTopology)) {
        *object = static_cast<IMiniportTopology*>(this);
        AddRef();
        return STATUS_SUCCESS;
    }
    *object = nullptr;
    return STATUS_INVALID_PARAMETER;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Topology::Init(PUNKNOWN, PRESOURCELIST, PPORTTOPOLOGY) { return STATUS_SUCCESS; }

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Topology::GetDescription(PPCFILTER_DESCRIPTOR* description) {
    *description = &topology_filter;
    return STATUS_SUCCESS;
}

_Use_decl_annotations_ STDMETHODIMP_(NTSTATUS) Topology::DataRangeIntersection(ULONG, PKSDATARANGE, PKSDATARANGE, ULONG, PVOID, PULONG length) {
    *length = 0;
    return STATUS_NOT_IMPLEMENTED;
}

// ---- Control device ----

static NTSTATUS control_open(PFILE_OBJECT file) {
    u8* storage = (u8*)ExAllocatePool2(POOL_FLAG_NON_PAGED, FIFO_BYTES, TAG);
    if (!storage) return STATUS_INSUFFICIENT_RESOURCES;
    NTSTATUS status = STATUS_DEVICE_BUSY;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    if (!cable.present) {
        status = STATUS_DEVICE_NOT_CONNECTED;
    } else if (!cable.reader) {
        cable.reader = file;
        cable.trim_ppb = 0;
        cable.fifo.data = storage;
        fifo_reset(cable.fifo, cable.format.frame_bytes ? cable.format.frame_bytes : 1);
        storage = nullptr;
        status = STATUS_SUCCESS;
    }
    KeReleaseSpinLock(&cable.lock, irql);
    if (storage) ExFreePoolWithTag(storage, TAG);
    return status;
}

// Runs when no request on the handle is outstanding any more.
static void control_close(PFILE_OBJECT file) {
    u8* storage = nullptr;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    if (cable.reader == file) {
        storage = cable.fifo.data;
        cable.fifo.data = nullptr;
        cable.fifo.start = cable.fifo.count = 0;
        cable.trim_ppb = 0;
        cable.reader = nullptr;
    }
    KeReleaseSpinLock(&cable.lock, irql);
    if (storage) ExFreePoolWithTag(storage, TAG);
}

static NTSTATUS control_exchange(PIRP irp, PIO_STACK_LOCATION stack, ULONG_PTR* written) {
    const auto& parameters = stack->Parameters.DeviceIoControl;
    if (parameters.IoControlCode != ODINEQ_IOCTL_EXCHANGE) return STATUS_INVALID_DEVICE_REQUEST;
    if (parameters.InputBufferLength < sizeof(Exchange_Request)) return STATUS_INVALID_PARAMETER;
    if (parameters.OutputBufferLength < sizeof(Exchange_Reply) || !irp->MdlAddress) return STATUS_BUFFER_TOO_SMALL;
    Exchange_Request request = *(const Exchange_Request*)irp->AssociatedIrp.SystemBuffer;
    if (request.version != ODINEQ_PROTOCOL) return STATUS_REVISION_MISMATCH;
    int trim = max(-MAX_TRIM_PPB, min(request.trim_ppb, MAX_TRIM_PPB));

    u8* output = (u8*)MmGetSystemAddressForMdlSafe(irp->MdlAddress, NormalPagePriority | MdlMappingNoExecute);
    if (!output) return STATUS_INSUFFICIENT_RESOURCES;
    ULONG space = min(parameters.OutputBufferLength - (ULONG)sizeof(Exchange_Reply), MAX_EXCHANGE);

    Exchange_Reply reply = {ODINEQ_PROTOCOL};
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    bool valid = cable.present && cable.reader == stack->FileObject;
    if (valid) {
        cable.trim_ppb = trim;
        if (cable.source) cable.source->service(); // makes queued_bytes exact rather than 1 ms coarse
        if (cable.generation) {
            reply.audio_bytes = fifo_pop(cable.fifo, output + sizeof(reply), space, cable.format.frame_bytes);
        }
        reply.generation     = cable.generation;
        reply.state          = !cable.source ? STREAM_NONE : cable.source->state() == KSSTATE_RUN ? STREAM_RUNNING : STREAM_IDLE;
        reply.rate           = cable.format.rate;
        reply.channels       = (unsigned short)CHANNELS;
        reply.container_bits = (unsigned short)cable.format.container_bits;
        reply.valid_bits     = (unsigned short)cable.format.valid_bits;
        reply.frame_bytes    = (unsigned short)cable.format.frame_bytes;
        reply.queued_bytes   = cable.fifo.count;
        reply.lost_bytes     = cable.fifo.lost;
    }
    KeReleaseSpinLock(&cable.lock, irql);
    if (!valid) return STATUS_DEVICE_NOT_CONNECTED;

    // The app can change the output while it is written, so it is never read back.
    RtlCopyMemory(output, &reply, sizeof(reply));
    *written = sizeof(reply) + reply.audio_bytes;
    return STATUS_SUCCESS;
}

static NTSTATUS control_dispatch(PIRP irp) {
    PIO_STACK_LOCATION stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
    ULONG_PTR written = 0;
    switch (stack->MajorFunction) {
    case IRP_MJ_CREATE:
        // Only the device itself can be opened, not a path below it.
        status = stack->FileObject->FileName.Length ? STATUS_OBJECT_NAME_NOT_FOUND : control_open(stack->FileObject);
        break;
    case IRP_MJ_CLEANUP:
        status = STATUS_SUCCESS;
        break;
    case IRP_MJ_CLOSE:
        control_close(stack->FileObject);
        status = STATUS_SUCCESS;
        break;
    case IRP_MJ_DEVICE_CONTROL:
        status = control_exchange(irp, stack, &written);
        break;
    }
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = written;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS control_create(PDEVICE_OBJECT owner) {
    UNICODE_STRING name = RTL_CONSTANT_STRING(ODINEQ_DEVICE_NAME);
    UNICODE_STRING link = RTL_CONSTANT_STRING(ODINEQ_LINK_NAME);
    // System, administrators and the signed-in user, who can record any output through
    // WASAPI loopback anyway. Services and network logons get nothing.
    UNICODE_STRING access = RTL_CONSTANT_STRING(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)");
    PDEVICE_OBJECT device;
    NTSTATUS status = IoCreateDeviceSecure(owner->DriverObject, 0, &name, ODINEQ_DEVICE_TYPE, FILE_DEVICE_SECURE_OPEN, FALSE, &access, &GUID_ODINEQ_CONTROL_CLASS, &device);
    if (!NT_SUCCESS(status)) return status;
    status = IoCreateSymbolicLink(&link, &name);
    if (!NT_SUCCESS(status)) {
        IoDeleteDevice(device);
        return status;
    }
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    cable.present = true;
    KeReleaseSpinLock(&cable.lock, irql);
    cable.control = device;
    cable.owner = owner;
    device->Flags &= ~DO_DEVICE_INITIALIZING;
    return STATUS_SUCCESS;
}

// If EQ still holds a handle, the object lives until that closes, and Windows does not
// retry unloading the driver afterwards: an update then needs a restart.
static void control_delete(PDEVICE_OBJECT owner) {
    // A second device, which fails to start, must not take the first one's away.
    if (!cable.control || cable.owner != owner) return;
    KIRQL irql;
    KeAcquireSpinLock(&cable.lock, &irql);
    cable.present = false;
    KeReleaseSpinLock(&cable.lock, irql);
    UNICODE_STRING link = RTL_CONSTANT_STRING(ODINEQ_LINK_NAME);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(cable.control);
    cable.control = cable.owner = nullptr;
}

// ---- Adapter ----

static NTSTATUS install_filter(PDEVICE_OBJECT device, PIRP irp, PRESOURCELIST resources, REFCLSID port_class, PUNKNOWN miniport, PCWSTR name, PPORT* port) {
    *port = nullptr;
    if (!miniport) return STATUS_INSUFFICIENT_RESOURCES;
    miniport->AddRef();
    PPORT created;
    NTSTATUS status = PcNewPort(&created, port_class);
    if (NT_SUCCESS(status)) {
        status = created->Init(device, irp, miniport, nullptr, resources);
        // The names are the reference strings of the interfaces in odineq.inf.
        if (NT_SUCCESS(status)) status = PcRegisterSubdevice(device, const_cast<PWSTR>(name), created);
        if (NT_SUCCESS(status)) *port = created;
        else created->Release();
    }
    miniport->Release(); // the port holds its own reference
    return status;
}

static NTSTATUS start_device(PDEVICE_OBJECT device, PIRP irp, PRESOURCELIST resources) {
    PPORT wave = nullptr, topology = nullptr;
    NTSTATUS status = install_filter(device, irp, resources, CLSID_PortTopology, static_cast<IMiniportTopology*>(new (Pool::Resident) Topology(nullptr)), L"Topology", &topology);
    if (NT_SUCCESS(status)) status = install_filter(device, irp, resources, CLSID_PortWaveRT, static_cast<IMiniportWaveRT*>(new (Pool::Resident) Wave(nullptr)), L"Wave", &wave);
    if (NT_SUCCESS(status)) status = PcRegisterPhysicalConnection(device, wave, WAVE_PIN_BRIDGE, topology, TOPOLOGY_PIN_WAVE);
    if (NT_SUCCESS(status)) status = control_create(device);
    if (wave) wave->Release(); // registration keeps both alive
    if (topology) topology->Release();
    return status;
}

static DRIVER_ADD_DEVICE add_device;
_Use_decl_annotations_
static NTSTATUS add_device(PDRIVER_OBJECT driver, PDEVICE_OBJECT physical) {
    return PcAddAdapterDevice(driver, physical, start_device, 2, 0);
}

_Dispatch_type_(IRP_MJ_CREATE) _Dispatch_type_(IRP_MJ_CLOSE) _Dispatch_type_(IRP_MJ_CLEANUP)
_Dispatch_type_(IRP_MJ_DEVICE_CONTROL) _Dispatch_type_(IRP_MJ_PNP)
static DRIVER_DISPATCH dispatch;
_Use_decl_annotations_
static NTSTATUS dispatch(PDEVICE_OBJECT device, PIRP irp) {
    if (device->DeviceType == ODINEQ_DEVICE_TYPE) return control_dispatch(irp);
    PIO_STACK_LOCATION stack = IoGetCurrentIrpStackLocation(irp);
    if (stack->MajorFunction == IRP_MJ_PNP) {
        switch (stack->MinorFunction) {
        case IRP_MN_STOP_DEVICE:
        case IRP_MN_SURPRISE_REMOVAL:
        case IRP_MN_REMOVE_DEVICE:
            control_delete(device);
        }
    }
    return portcls_dispatch[stack->MajorFunction](device, irp);
}

extern "C" DRIVER_INITIALIZE DriverEntry;
_Use_decl_annotations_
extern "C" NTSTATUS DriverEntry(PDRIVER_OBJECT driver, PUNICODE_STRING registry_path) {
    LARGE_INTEGER frequency;
    KeQueryPerformanceCounter(&frequency);
    if (frequency.QuadPart < 1000000) return STATUS_NOT_SUPPORTED; // see clock_step
    cable.frequency = (u64)frequency.QuadPart;
    KeInitializeSpinLock(&cable.lock);

    NTSTATUS status = PcInitializeAdapterDriver(driver, registry_path, add_device);
    if (!NT_SUCCESS(status)) return status;

    // PortCls handlers assume a PortCls device object, so every request is routed here
    // first and the control device's are kept away from them. Fast I/O would bypass
    // this and is only an optimization.
    for (ULONG i = 0; i <= IRP_MJ_MAXIMUM_FUNCTION; i++) {
        portcls_dispatch[i] = driver->MajorFunction[i];
        driver->MajorFunction[i] = dispatch;
    }
    driver->FastIoDispatch = nullptr;
    return STATUS_SUCCESS;
}
