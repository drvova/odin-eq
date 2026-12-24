# EQ

A system-wide parametric equalizer for Windows, written in Odin.

<img src="docs/images/window.png" alt="The main window with seven bands" width="900">

## How it works

    apps -> unused output device -> EQ (WASAPI loopback) -> your headphones

No driver is needed. EQ then uses a second output device that you do not listen
to, such as a monitor's audio output or a virtual cable. The optional driver in
`driver/` provides its own device for this, clock-synced to your DAC and without
resampling. It is experimental and has to be signed first; see `driver/README.md`.

On the first launch EQ asks for both devices and does the rest.

<img src="docs/images/first-setup.png" alt="The first setup, which asks for both devices" width="480">

By hand:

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

<img src="docs/images/setup-welcome.png" alt="Setup, the welcome page" width="430">
<img src="docs/images/setup-location.png" alt="Setup, choosing the folder" width="430">
<img src="docs/images/setup-options.png" alt="Setup, shortcuts and starting with Windows" width="430">
<img src="docs/images/setup-install.png" alt="Setup while installing" width="430">
<img src="docs/images/setup-finish.png" alt="Setup when finished" width="430">
<img src="docs/images/uninstall.png" alt="Removing Odin EQ" width="430">

## The window

**Top bar**: the device EQ listens to, the one it plays to, the preset, Auto-EQ, measurements, and at the right
the power button and the settings.

<img src="docs/images/toolbar.png" alt="The top bar" width="900">

**Graph**: the yellow line is the whole EQ, the numbered nodes are its bands.

<img src="docs/images/graph.png" alt="The graph with its nodes" width="700">

**Band list**: every band with its channel, frequency, gain and Q.

<img src="docs/images/band-list.png" alt="The band list" width="330">

**Band card**: appears for the selected band, with its filter type, channel and knobs.

<img src="docs/images/band-card.png" alt="The card of a band" width="620">

**Output, listening and loudness**: which output plays, what you hear of it, how loud it is, and the stored volumes.

<img src="docs/images/output-and-loudness.png" alt="The row with outputs, listening modes, loudness and stored volumes" width="900">

**Lower panels**: plugins, upsampling and convolution, then contrast and tilt, the A/B comparison, levels and balance,
and the tone generator, crossfeed, Mute and Bypass.

<img src="docs/images/sound-panels.png" alt="The lower panels" width="900">

**Settings** (the gear):

<img src="docs/images/settings.png" alt="The settings" width="480">

**About** (Settings > About) shows the version, what is new in each one, the licences and a link to this page.
EQ updates itself: once a day it asks GitHub for a new version, downloads it in the background and installs it
the next time EQ starts, or at once with *Update now*. It checks the file against the checksum that GitHub
gives for it. A dot on the gear shows that a new version is there. Turn off *Update automatically* to have EQ ask
only when you press *Check now*:

<img src="docs/images/about.png" alt="The About page" width="560">

**Crossfeed** (Settings > Crossfeed) lets each ear hear a little of the other side, as with speakers.

<img src="docs/images/crossfeed.png" alt="The crossfeed page" width="440">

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
| Night mode | N |
| Record what plays | R |
| Output A, B or C | F2, F3, F4 |
| Volume mixer | V |
| Quit, also from the background | Ctrl+Q, or right-click the icon beside the clock |
| Plugins | P |
| Stereo image and history | G |
| The same while another app is in front | Settings > Shortcuts > Hot keys |
| Set the volume to a stored level | 1, 2, 3, or the keys above the volume; right-click one to store the present volume |
| Compare with a reference | **A/B**; choose the reference beside it |
| Set a knob or slider | Drag; Shift is finer |
| Undo, redo | Ctrl+Z, Ctrl+Y |
| Open, save, save as | Ctrl+O, Ctrl+S, Ctrl+Shift+S, or drop a file on the window (.pdf loads an EQ sheet, .wav a convolution) |

**All shortcuts** (F1):

<img src="docs/images/shortcuts.png" alt="The keyboard shortcuts" width="640">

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

**Find headphones** (in the preset menu) searches the 8,800 results of the [AutoEq](https://github.com/jaakkopasanen/AutoEq)
project. *Use EQ* opens the finished EQ for a headphone; Ctrl+Z brings back yours. *Measurement* loads the
curve instead, for Auto-EQ, and the target AutoEq used if you have not chosen one. *As target* makes Auto-EQ aim for the
sound of that headphone: load the measurement of your own, then the other one as target. Take both from the
same person, because everyone measures a little differently.
Crinacle's measurements are not published there, only the finished EQs. The same model can be listed several times, measured by
different people. The list and your choice come from GitHub. Apart from
looking for updates, EQ uses the internet for nothing else.

<img src="docs/images/find-headphones.png" alt="Search results for headphones" width="580">

**Outputs A, B and C** (the *Output* menu above the lower panels) switch between, say, headphones, a second pair and speakers. Each remembers
its device, exclusive mode and upsampling, volume, balance, delay, crossfeed, EQ, convolution and undo
steps. An unused one starts as a copy of the present one. If two share a device and a filter,
switching has no pause, which also makes them two complete setups for the same headphones.

*Switch when a device is plugged in*, in the same menu, changes to an output as soon as its device appears, and back
to the one before when it is gone. With headphones as A and speakers as B, plugging the headphones in is all it takes.

<img src="docs/images/output-menu.png" alt="The output menu with device names" width="400">

**Listen** plays everything, a mono mix, only the sides (what differs between the channels),
or one channel alone. It stays on until you change it, and lights up as a reminder.

**Volume mixer** (V) sets and mutes every app that plays, below a fader for EQ itself. Apps are grouped by the device
they play to, those that go through EQ first. Drag a fader, turn the mouse wheel over it, right-click it for
100 %, or click the percentage to type. Right-click *Mute* to hear only that app, and again to hear all.
While EQ is closed or minimized, a click on its icon beside the clock opens the mixer there. It can have a hot key too. Below the apps, choose the device and the preset, and turn on
Bypass, Dim, Night mode or Fuller sound. A device that was set up as output A, B or C comes with its own volume and EQ.
These are the volumes of the Windows mixer, so Windows keeps them when EQ is closed. An app in
exclusive mode ignores them.

<img src="docs/images/volume-mixer.png" alt="The volume mixer in the window" width="540">

**Hot keys** work while another app is in front. None are set at first, because Windows takes a hot
key away from all other apps: choose them under Settings > Shortcuts > Hot keys. They need Ctrl, Alt
or the Windows key, except F13 to F24 and media keys. A Stream Deck can press them with its Hotkey action.

<img src="docs/images/hot-keys.png" alt="Hot keys, MIDI and OSC" width="640">

**MIDI** buttons, knobs and faders are set in the same place: click the field, then move the control.
A volume knob takes over once it reaches the present volume, so nothing jumps. Set buttons to send
one value when pressed and 0 when released.

**OSC** is off until you turn it on, for this PC only or for your network; there it has no password.
Send `/eq/volume` with a level in dB, or the name of an action: `/eq/mute`, `/eq/dim`, `/eq/night`, `/eq/mono`,
`/eq/bypass`, `/eq/compare` and `/eq/power` with 1 or 0, or without a value to change over;
`/eq/volume_up`, `/eq/volume_down`, `/eq/volume_1` to `_3`, `/eq/output_a` to `_c`, `/eq/next_preset`,
`/eq/previous_preset`, `/eq/mixer` and `/eq/show`.

**High-pass, low-pass and notch** bands have no gain. The first two remove what is below or above
their frequency, by 12, 24, 36 or 48 dB per octave. A notch removes one frequency, such
as mains hum. Pick them on the band's card. Other apps read them too: a steep one is saved as
several ordinary filters, which EQ puts together again.

**Dynamic bands** work only while the music is loud in their own range, for example to tame a voice
that turns harsh when it gets loud. Turn on *Dyn* on the band's card and set the level it starts from. It changes the
sound by 1 dB for every 2 dB above that, up to the band's gain. While music plays, the graph shows
what it does at the moment. Presets keep these bands, but Equalizer APO has none, so there they are
off. A saved WAV leaves them out.

**Fuller sound at low volume** (Settings) adds the bass and treble that ears lose as music gets
quieter, after the equal-loudness contours of ISO 226. Turning it on takes the present volume as the
normal one, where it adds nothing. The boost stays smaller than what the volume takes away, so it cannot clip.

**Night mode** (N) turns down only what is louder than a limit, for films and ads at night. Quiet
parts stay as they are, so turn the volume up until speech is clear. Set the limit in the settings. A sudden bang
may still rise a little above it for a moment.

**Sleep timer** (Settings) fades the sound out over its last minute and then mutes it. EQ keeps running,
so nothing gets loud when an app plays on; press M to hear it again.

**Recording** (R) saves what plays to a WAV file, after EQ and before the volume, night mode and
the other listening controls. It is 32-bit float at the rate of the music, so nothing clips. One hour takes
about 1.4 GB at 48 kHz. The file ends at 4 GB or when the sample rate changes.

**Change only** (in the same menu) makes B play what your EQ adds and takes away, without the music
itself. Silence means that it does nothing to this sound. It is usually quieter than the music, and it follows
the bands while you move them.

**Blind test** (in the menu beside A/B) finds out whether you really hear what your EQ does. X is A or
B at random, both equally loud, and you say which, ten times. Nine right is more than luck: guessing
gets there in about 1 of 100 tests.

<img src="docs/images/blind-test.png" alt="The blind test" width="450">

**Presets by app** (in the preset menu) opens a preset when an app comes to the front. It stays while you
look at other windows. When the app closes, your EQ returns, unless you chose another preset or
output in the meantime.

<img src="docs/images/presets-by-app.png" alt="Presets for two apps" width="520">

**Stereo image and history** (G) shows how wide the music is, whether left and right would cancel
each other in mono, and the last 20 seconds by pitch.

<img src="docs/images/stereo-and-history.png" alt="Stereo image, correlation and history" width="900">

**Plugins** (P) puts up to eight VST 3 effects before the EQ, for all outputs. EQ finds them in
`C:\Program Files\Common Files\VST3` and `%LOCALAPPDATA%\Programs\Common\VST3`. They have to be
64-bit and work in stereo; instruments and VST 2 are not supported. Undo does not cover them.
Plugins run inside EQ, so one that crashes closes EQ too. If that happens within ten seconds of
loading, EQ starts with all plugins off the next time.

<img src="docs/images/plugins.png" alt="Two plugins before the EQ" width="520">

**Phone remote**: turn it on under Settings > Phone, then scan the code with a phone on the same
network. The page looks like EQ and follows its light or dark theme: volume, output, preset and switches first, then the
listening mode, sleep timer and loudness under *More*. There is nothing to install.
The address is below the code too, to type or copy.

The code pairs one phone, once, while the window with it is open. EQ and the phone then share a key of their own, which
never crosses the network, and the phone stays paired; Safari may forget it when the page is not used for a while, so
scan again then. *Paired phones* lists up to four, and *Remove* shuts one out. Every request is signed, but without HTTPS
the connection is not encrypted, so use it on your own network only.

**If Safari does not open the page**, turn on *Use HTTPS* on the same page and scan the code again, as Safari keeps the two apart. EQ makes the
certificate itself, so Safari warns once: tap *Show Details*, then *visit this website*. If the page then says that
the code was used, scan the new one. The key of the certificate stays in the Windows key store of your account.

<img src="docs/images/phone-remote.png" alt="The code for the phone" width="450">
<img src="docs/images/phone-page.png" alt="The page on the phone" width="260">

**Delay** in the settings holds the left or right speaker back when one stands closer.

**Dim** turns the volume down for a moment, by 20 dB unless you change that in the settings.

**Loudness** is measured after EQ and before the volume, following ITU-R BS.1770 and EBU R 128:
the last 3 seconds, the whole time since the reset, the range between quiet and loud parts, and
the true peak, which also counts peaks between samples. A test tone counts as music.

**Finding peaks by ear**: play the tone, move the slider to one edge of a peak and
press Start, move to the other edge and press End, then press Peak to cut it. For a
dip, press Dip to fill it.

<img src="docs/images/tone-generator.png" alt="The tone generator" width="900">

**Matching left and right by ear** (*Match L/R* in the tone panel, T): the same noise plays on both sides.
Move it until it sits in the middle, for each of eight octaves, and EQ adds bands that turn the louder side down.
Unlike the balance knob, this also corrects a difference that changes with pitch. To find out whether it comes from the headphones
or from your ears, put them on the wrong way round: if the noise moves to the other side, it is the headphones.

<img src="docs/images/match-left-right.png" alt="Matching both sides at 2 kHz" width="480">

**Auto-EQ** corrects a measurement toward a target. *Bands* adds ordinary filters you
can edit. *Precise* makes a minimum-phase convolution filter that follows the
measurement closely. Running it again replaces its own earlier result; your bands are
either cleared or kept on top as extra tuning, as you choose. Changes you made to
Auto-EQ's own bands are kept too, as separate bands.

<img src="docs/images/auto-eq.png" alt="The Auto-EQ page" width="420">

<img src="docs/images/measurement.png" alt="A measurement, its target and the result of Auto-EQ" width="900">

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

<img src="docs/images/engine.png" alt="The engine page while another app blocks the input" width="530">

**In the background**: closing the window only hides it, and EQ keeps working. Click its icon beside the clock for the
volume mixer, and *Open EQ* there for the window, or start EQ once more from the taskbar or Start menu. Right-click the icon to choose the output or a preset, bypass, start, stop
or quit; Ctrl+Q quits too. With *Start with Windows*, EQ starts hidden. The settings can make the close button quit instead.

<img src="docs/images/mixer-beside-clock.png" alt="The volume mixer beside the clock" width="360">

## Files

Presets use the Equalizer APO / AutoEq parametric text format, with left and right
bands in one file. Tilt and contrast are written as shelf filters, so other apps apply
them too. Settings decides whether the preamp includes what Auto and AHR currently apply.

EQ sheets by oratory1990 open directly as PDF. Bands below 20 Hz are moved to 20 Hz.

Save writes to the file the preset came from; a dot on the Save icon means unsaved changes.
It asks for a new file when the original is a PDF or has lines EQ could not read, so nothing
in it is lost.

The preset menu lists the presets in one folder. *Preset folder* changes it; a folder in
OneDrive or Dropbox shares your presets between computers. The bin beside a preset deletes it, after asking.
Its file goes to the Recycle Bin.

**Back up everything**, in the preset menu, puts your settings, outputs, EQ, hot keys and presets into one zip file, with
copies of the measurements, targets and convolution filters in use. *Restore a backup* brings them back, also on another computer. Your presets there
stay: one with the same name but other content is added beside it. Before restoring, EQ backs up what you have now, in
`%APPDATA%\OdinEQ\backups`. Paired phones and the plugins themselves are not part of a backup.

<img src="docs/images/restore.png" alt="Asking before a backup is restored" width="450">

Measurements and targets are CSV or text files with frequency and level columns, shown
as they are: compare a raw measurement with a raw target, not a compensated one.
Measurement > Left and right measurements loads the two channels from separate files and keeps the
level difference between them. Auto-EQ then corrects each channel on its own. Up to six
more headphones can be shown with the same EQ applied.

<img src="docs/images/import-left-right.png" alt="Importing left and right measurements" width="450">

Measurement > Preference bounds shades a preferred range. The file has three columns:
frequency, lower level and upper level.

Save as WAV, in the preset menu, writes the precise filter together with your bands and preamp for
Roon, HQPlayer and other convolvers: one 32-bit float file per sample rate from 44.1 to
192 kHz. Mid and side bands don't fit a stereo WAV and are left out.

If such files exist already, EQ asks first:

<img src="docs/images/replace-wav.png" alt="Asking before files are replaced" width="400">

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
- `src/assets`: Instrument Sans (OFL), Lucide icons (ISC) and the program's icon, built into the exe,
  with the licences of these and of the libraries. **Settings > About** shows them.

## Limits

- Without the driver the input side is not bit-perfect. Apps play through the Windows
  mixer of the captured device, and because that device and your DAC run on separate
  clocks, EQ resamples very slightly to keep them together.
- The minimum delay is about 65 ms.
- Up to 512 bands.
- Bands sound the same at every output rate as in tools that run at 48 kHz, usually
  within 0.1 dB. Narrow or strong bands near 20 kHz can differ by a few dB.

## Licence

Copyright (c) 2026 drvova. All rights reserved. Odin EQ is free to install and use, and you may read the
code. Anything more, such as sharing, changing or selling Odin EQ or using its code elsewhere, needs written
permission. The full terms are in [LICENSE.txt](LICENSE.txt); parts by others keep their own licences.
