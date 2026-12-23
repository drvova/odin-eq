# EQ

A system-wide parametric equalizer for Windows, written in Odin.

## How it works

    apps -> unused output device -> EQ (WASAPI loopback) -> your headphones

No driver is needed. EQ then uses a second output device that you do not listen
to, such as a monitor's audio output or a virtual cable. The optional driver in
`driver/` provides its own device for this, clock-synced to your DAC and without
resampling. It is experimental and has to be signed first; see `driver/README.md`.

On the first launch EQ asks for both devices and does the rest. By hand:

1. Set **Capture** to the unused device and **Play to** to your headphones.
2. Press the power button at the top right.
3. In Windows sound settings, make the unused device the default output and set
   its volume to 100%. The captured level follows that volume. If the device has
   speakers of its own, turn them down on the device itself.

To go back to normal, set the Windows output to your headphones again. Closing EQ
stops the audio path, so apps stay silent until you do.

Or press *Send apps to EQ* in the status bar. That makes the unused device the default
output, now and whenever EQ starts, and stopping or closing EQ returns to the device you
used before. The settings turn this off. The volume stays yours to set; the status bar
shows it when it is below 100%. If you pick another output in Windows
meanwhile, EQ leaves it alone until you turn EQ off and on again.

## Install

Run `odin-eq-setup.exe`. It installs for your account only and needs no administrator
rights. Run a newer one to update, or the same one to change the folder or shortcuts;
settings and presets stay. Remove EQ under *Installed apps* in Windows.

The setup is not signed, so Windows may warn about an unknown publisher.

## Controls

| Action | Input |
| --- | --- |
| Add a band | Double-click the graph |
| Move a band | Drag its node |
| Change Q | Mouse wheel over a node |
| Turn a band on or off | Double-click its node, or click its power icon in the list |
| Delete a band | Right-click its node, or Delete |
| Edit a number | Click and type (`1.2k` works), or drag up and down; Shift is finer |
| Change several bands | Select them, then drag one, or scale all gains with **Strength** |
| Protect bands from the mouse | The lock above the list |
| Show or hide a curve | Click its name above the graph |
| Show or hide the other channel | The eye beside L and R, while editing one of them |
| Move the band card | Drag an empty part of it; the round arrow puts it back |
| Edit bands by keyboard | Tab picks a band, arrows change frequency and gain, Page Up and Down change Q |
| Copy, paste bands as text | Ctrl+C, Ctrl+V. Text with a preamp replaces the EQ; bands alone are added to it |
| All shortcuts | F1 |
| Bypass | Space |
| Mute, dim | M, D |
| Output A, B or C | F2, F3, F4 |
| Volume mixer | V |
| Plugins | P |
| The same while another app is in front | Settings > Shortcuts > Hot keys |
| Set the volume to a stored level | 1, 2, 3, or the keys above the volume; right-click one to store the present volume |
| Compare with a reference | **A/B**; choose the reference beside it |
| Set a knob or slider | Drag; Shift is finer |
| Undo, redo | Ctrl+Z, Ctrl+Y |
| Open, save, save as | Ctrl+O, Ctrl+S, Ctrl+Shift+S, or drop a file on the window (.pdf loads an EQ sheet, .wav a convolution) |

## Processing

    capture -> clock correction -> convolution -> upsampling -> tone -> EQ -> volume -> output

All processing is 64-bit floating point. Convolution and upsampling come before the
EQ, so EQ edits are heard at once even with a filter that delays audio by seconds.

**Exclusive** bypasses the Windows mixer on the output side and drives the DAC at the
chosen rate, with dither at the DAC's bit depth wherever samples need rounding. Other apps cannot use that device
meanwhile, and the Windows volume may stop working, so EQ lowers its own volume to
-30 dB when you turn it on.

**Upsampling** needs exclusive mode and offers the rates your DAC accepts.

| Filter | Taps at x4 / x8 / x16 | Transition at 48 kHz | Delay |
| --- | --- | --- | --- |
| Short | 8k / 16k / 32k | 215 Hz | 21 ms |
| Long | 131k / 262k / 524k | 13.5 Hz | 341 ms |
| Extreme | 1.8M / 3.7M / 7.3M | 1 Hz | 4.8 s |

The delay is inherent to linear-phase filters of this length. Use Short for video,
games and calls.

**Convolution** loads mono or stereo WAV impulse responses (16, 24 or 32-bit PCM, 32
or 64-bit float), converts them to the source rate and shows their response.

**Outputs A, B and C** switch between, say, headphones, a second pair and speakers. Each remembers
its device, exclusive mode and upsampling, volume, balance, delay, crossfeed, EQ, convolution and undo
steps. An unused one starts as a copy of the present one. If two share a device and a filter,
switching has no pause, which also makes them two complete setups for the same headphones.

**Listen** plays everything, a mono mix, only the sides (what differs between the channels),
or one channel alone. It stays on until you change it, and lights up as a reminder.

**Volume mixer** (V) sets and mutes each app that plays into EQ, above a fader for everything.
These are the volumes of the Windows mixer, so Windows keeps them when EQ is closed. An app in
exclusive mode ignores them.

**Hot keys** work while another app is in front. None are set at first, because Windows takes a hot
key away from all other apps: choose them under Settings > Shortcuts > Hot keys. They need Ctrl, Alt
or the Windows key, except F13 to F24 and media keys. A Stream Deck can press them with its Hotkey action.

**MIDI** buttons, knobs and faders are set in the same place: click the field, then move the control.
A volume knob takes over once it reaches the present volume, so nothing jumps. Set buttons to send
one value when pressed and 0 when released.

**OSC** is off until you turn it on, for this PC only or for your network; there it has no password.
Send `/eq/volume` with a level in dB, or the name of an action: `/eq/mute`, `/eq/dim`, `/eq/mono`,
`/eq/bypass`, `/eq/compare` and `/eq/power` with 1 or 0, or without a value to change over;
`/eq/volume_up`, `/eq/volume_down`, `/eq/volume_1` to `_3`, `/eq/output_a` to `_c` and `/eq/show`.

**Plugins** (P) puts up to eight VST 3 effects before the EQ, for all outputs. EQ finds them in
`C:\Program Files\Common Files\VST3` and `%LOCALAPPDATA%\Programs\Common\VST3`. They have to be
64-bit and work in stereo; instruments and VST 2 are not supported. Undo does not cover them.
Plugins run inside EQ, so one that crashes closes EQ too. If that happens within ten seconds of
loading, EQ starts with all plugins off the next time.

**Phone remote**: turn it on under Settings > Phone, then scan the code with a phone on the same
network. It shows the volume, outputs, switches and loudness; there is nothing to install. The code
holds a key, and *New code* shuts out every phone that has the old one. The connection is not
encrypted, so use it on your own network only.

**Delay** in the settings holds the left or right speaker back when one stands closer.

**Dim** turns the volume down for a moment, by 20 dB unless you change that in the settings.

**Loudness** is measured after EQ and before the volume, following ITU-R BS.1770 and EBU R 128:
the last 3 seconds, the whole time since the reset, the range between quiet and loud parts, and
the true peak, which also counts peaks between samples. A test tone counts as music.

**Finding peaks by ear**: play the tone, move the slider to one edge of a peak and
press Start, move to the other edge and press End, then press Peak to cut it. For a
dip, press Dip to fill it.

**Auto-EQ** corrects a measurement toward a target. *Bands* adds ordinary filters you
can edit. *Precise* makes a minimum-phase convolution filter that follows the
measurement closely. Running it again replaces its own earlier result; your bands are
either cleared or kept on top as extra tuning, as you choose. Changes you made to
Auto-EQ's own bands are kept too, as separate bands.

**Headroom**: *Auto* works out in advance how far your EQ could boost and lowers the
trim by that much. *AHR* instead watches the output, turns it down just before it would
clip and holds that level until you change something. With AHR alone the sound stays as
loud as possible; with both, AHR only catches what Auto cannot foresee. AHR also counts
peaks that a DAC reconstructs between samples, so it can turn down very loud masters by
a decibel or two even without any EQ.

**Spectrum**, the bars button above the graph, shows the music after EQ and before the
volume. The top of the graph is full scale and the bottom is -90 dB.

**If a device is unplugged**, or not connected yet when the app starts, EQ waits for it
and starts by itself once it is there.

**Your session**, including measurements, target and bounds, is saved within a few seconds
of every change, in `%APPDATA%\OdinEQ`. Curves are read again from their own files.

**If another app blocks the input**: an app in exclusive mode locks every other app out
of the captured device. The status bar names it when Windows can tell which one it is.
Click the status for ways to free the device. EQ carries on by itself afterwards.

**Tray icon**: click it to show the window, right-click it to choose the output or a preset,
bypass, start or stop.

## Files

Presets use the Equalizer APO / AutoEq parametric text format, with left and right
bands in one file. Tilt and contrast are written as shelf filters, so other apps apply
them too. Settings decides whether the preamp includes what Auto and AHR currently apply.

EQ sheets by oratory1990 open directly as PDF. Bands below 20 Hz are moved to 20 Hz.

Save writes to the file the preset came from; a dot on the Save icon means unsaved changes.
It asks for a new file when the original is a PDF or has lines EQ could not read, so nothing
in it is lost.

The preset menu lists the presets in one folder. *Preset folder* changes it; a folder in
OneDrive or Dropbox shares your presets between computers.

Measurements and targets are CSV or text files with frequency and level columns, shown
as they are: compare a raw measurement with a raw target, not a compensated one.
Measurement > Left and right measurements loads the two channels from separate files and keeps the
level difference between them. Auto-EQ then corrects each channel on its own. Up to six
more headphones can be shown with the same EQ applied.

Measurement > Preference bounds shades a preferred range. The file has three columns:
frequency, lower level and upper level.

Save as WAV, in the preset menu, writes the precise filter together with your bands and preamp for
Roon, HQPlayer and other convolvers: one 32-bit float file per sample rate from 44.1 to
192 kHz. Mid and side bands don't fit a stereo WAV and are left out.

## Build

Requires Odin and the Visual Studio 2022 C++ build tools.

    build.bat          build\eq.exe
    build.bat run      build and launch
    build.bat test     run the tests
    build.bat setup    build, and pack it into build\odin-eq-setup.exe

The version number is in `src/eq.rc`.

## Layout

- `src/dsp`: filters, FFT convolution, upsampling, presets, curves. No device or UI code.
- `src/vst3`: loads and runs VST 3 plugins, after Steinberg's interfaces.
- `src/remote`: reads MIDI, OSC and web requests, and makes the QR code.
- `src/audio`: capture, clock correction, shared and exclusive output, tone generator.
- `driver`: the optional virtual output device (C++, Windows Driver Kit).
- `src`: application state and interface (raylib). `install.odin` and `wizard.odin` are the
  setup program, which is EQ itself built with `INSTALLER` on, and the uninstaller in `eq.exe`.
- `src/assets`: Instrument Sans (OFL), Lucide icons (ISC) and the program's icon, built into the exe.

## Limits

- Without the driver the input side is not bit-perfect. Apps play through the Windows
  mixer of the captured device, and because that device and your DAC run on separate
  clocks, EQ resamples very slightly to keep them together.
- The minimum delay is about 65 ms.
- Up to 512 bands.
- Bands sound the same at every output rate as in tools that run at 48 kHz, usually
  within 0.1 dB. Narrow or strong bands near 20 kHz can differ by a few dB.
