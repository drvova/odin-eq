# Odin EQ Cable

A virtual output device for Windows 10 2004 and later, x64. Apps play to it like to
any sound card, and EQ picks the audio up unmixed and without resampling.

**Status: it has never been loaded.** It compiles with warnings as errors and code
analysis, the INF passes InfVerif, and its timing and buffer code is tested in user
mode. Behaviour inside Windows is unproven. A kernel driver fault crashes the whole
PC, so try it first in a virtual machine, with Driver Verifier on, or on a PC you can
afford to reinstall.

## How it stays in step with the DAC

The device has no hardware clock, so the driver derives one from the CPU's
performance counter. EQ watches how much audio is queued and trims that clock by up
to 0.1 % until it runs exactly as fast as the DAC. Nothing needs to be resampled.

- An app using exclusive mode delivers its samples unaltered, and EQ follows its
  sample rate by restarting the output, which takes a moment at each change.
- Everything else passes through the Windows mixer first, at the format set for the
  device in Windows sound settings.
- With EQ closed the device keeps time but is silent.

Formats: stereo PCM, 16, 24 or 32 bit, 44.1 to 768 kHz.

## Build

    driver\build.bat

Needs the Visual Studio 2022 C++ tools and the Windows Driver Kit. The result is
`build\driver`: `odineq.sys` and `odineq.inf`, both unsigned.

## Sign

64-bit Windows loads only signed drivers. Signing also needs a catalog,
`odineq.cat`, which the build does not make. `inf2cat.exe` from the driver kit does:

    inf2cat /driver:build\driver /os:10_X64

- **For this PC only**: a self-made test certificate. Windows accepts it only in test
  mode (`bcdedit /set testsigning on`), which requires Secure Boot to be off. Some
  games with anti-cheat refuse to run in test mode.
- **For everyone**: an EV code signing certificate and a Microsoft Partner Center
  hardware account, where Microsoft signs the package (attestation signing).
  Secure Boot stays on.

Before changing Secure Boot or boot settings, save your BitLocker recovery key.
Windows may ask for it at the next start.

## Install and remove

From an administrator prompt, with `devcon.exe` from the driver kit:

    devcon install build\driver\odineq.inf ROOT\OdinEQ
    devcon remove ROOT\OdinEQ

Close EQ before removing or updating the driver. If it was open, restart Windows,
or the old version can stay in memory. `devcon remove` leaves the package in Windows'
driver store; `pnputil /enum-drivers` lists it and `pnputil /delete-driver` removes it.

Install it once only; a second copy fails to start. "Speakers (Odin EQ Cable)" then
appears among the outputs. Windows may make it the default device.

In EQ, choose it under **Capture** and your headphones under **Play to**. The status
line shows "clock-synced" while the cable is in use.

If Windows does not start after installing, boot into Safe Mode and remove the
device in Device Manager.

## Files

- `cable.h`: clock, queue and playback position. No kernel calls; tested by `test.cpp`.
- `driver.cpp`: the audio device and the control device EQ talks to.
- `protocol.h`: the contract with EQ, mirrored in `src/audio/cable.odin`.
- `odineq.inf`: installation. Its structure follows Microsoft's simpleaudiosample,
  as do the filter descriptions in `driver.cpp`; see `LICENSE-MS-PL.txt`.

The control device accepts one reader at a time, and only administrators and the
signed-in user. That reader receives everything played to the cable, as any app can
already do for any output through Windows' own loopback recording.
