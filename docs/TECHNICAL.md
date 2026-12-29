# Audio Works: technical notes

How Audio Works is built, what was measured, and what macOS does not allow. For installing and using the app,
see the [README](../README.md).

The app is called Audio Works; the code and its identifiers still use the earlier name, Spatial Bridge.

## How it works

```
Apple Music (Dolby Atmos = Automatic) ──► Apple's Atmos decoder ──► 9.1.6 PCM (16 ch)
        │                                                              │
        ▼                                                              ▼
 "Audio Works" output (selected in the macOS Sound menu)  ──►  loopback input
                                                                       │
                                     Apple AUSpatialMixer (headphone HRTF, 15 point sources + LFE)
                                                                       │
                                                                       ▼
                                                        your headphones (any brand)
```

| Route | What it does | Status |
|---|---|---|
| **Dolby Atmos / Multichannel (9.1.6)** (default) | Select **Audio Works** in the Sound menu. Apps render 5.1/7.1/7.1.4/9.1.6 into it; Apple Music decodes Atmos to a 9.1.6 bed (7.1.4 with the `atmos714` driver preset). The app binauralizes it with Apple's `AUSpatialMixer` onto your headphones. | Verified on macOS 27.0.1 with a Jabra Evolve2 30 SE |
| **Spatialize Stereo (all apps)** | A Core Audio process tap of everything playing on the headphones, rendered through `AUSpatialMixer` as two virtual speakers, as an ambience bed, or (**Upmix to 9.1.6**) upmixed onto 16 virtual speakers. | Verified (tap path); upmix verified with the test signal |
| **Built-in speaker aggregate (experimental)** | Creates "*Headphones* – Spatial Audio": an aggregate with the built-in speakers as clock/main device and stereo mapped onto the headphones (the community workaround). | Device creation and routing verified; macOS showed no Spatial Audio UI for it |

The menu bar volume keeps working: it controls the Audio Works device, and the app mirrors its position
onto the headphones' own volume control (and back), so the loudness matches playing to them directly.
There is no output limiter: very hot masters can exceed full scale after the 3D mix; lower Output gain if so.

## Verified results (this Mac, macOS 27.0.1, SIP enabled)

- The HAL driver loads in coreaudiod and appears as **Audio Works** in the native Sound menu. The
  default is 16 in / 16 out with an explicit L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr
  (Atmos 9.1.6) layout. The `atmos714` preset (`Driver/configure-identity.sh`) gives the earlier
  12 in / 12 out with an explicit L R C LFE Ls Rs Rls Rrs Vhl Vhr Ltr Rtr layout.
- **Switchable layout (driver 1.3.0, build 4).** The default identity offers its stream formats at both
  16 channels (9.1.6) and 12 channels (7.1.4). Setting a 12- or 16-channel physical format asks the HAL
  for a device configuration change (the channel count travels in bits 40..47 of the change action),
  the preferred channel layout follows, and the driver stores the choice. The app exposes this as
  **Settings → Audio Works output → Speaker layout** and restarts its engine when the device reports
  the new channel count. Identities with `SBOutputChannels` or `SBChannelLabels` keep a fixed layout.
  Verified on this Mac: after switching, Apple Music delivered a 12-channel bed and the app showed
  *Dolby Atmos · 7.1.4* with 0 underruns.
- **Why 7.1.4 is offered.** Apple's headphone presets
  (`/System/Library/Audio/Tunings/Generic/AU/aumx-3dem-appl-headphone-*-multichannel.aupreset`) set
  positions only for the 12 speakers of 7.1.4 (plus mono and a second LFE). In 9.1.6 the wides and
  top-middle speakers have no entry and keep the standard layout positions. The speaker maps draw the
  tuned positions while the tuning is active: L/R ±36° and C at −10° elevation, Ls/Rs ±110°,
  Rls/Rrs ±155°, Vhl/Vhr ±40° and Ltr/Rtr ±150° at 30° elevation.
- A 12-channel test file arrived channel-exact through the loopback, with 0 underruns.
- **Apple Music, Dolby Atmos = Automatic**, playing an Atmos track to the 12-channel Audio Works (now the `atmos714` preset): the centre, LFE,
  surround **and height** channels were populated, so this is a real decoded 7.1.4 Atmos bed. It was
  detected as *Dolby Atmos · 7.1.4* and rendered to the Jabra with 0 underruns.
- **Apple Music renders to 9.1.6** when the device advertises 16 channels (Dolby Atmos = Automatic).
  Measured on an Atmos track: Lw/Rw carried object energy (peaks about -26.7 dB, only intermittently
  active), Vhl/Vhr/Ltr/Rtr were active throughout, and Ltm/Rtm stayed at about -108 dB in that mix.
  On a 16-channel device the app labels any wide or height activity as *Dolby Atmos · 9.1.6*, so the
  badge does not flicker when the wides go quiet.
- **Apple's decoder renders at most 9.1.6.** With a 22-channel driver (`atmos_max` preset: 9.1.6 plus
  Lc Rc Cs Vhc Ts Tbc via `SBChannelLabels`), Apple Music (Atmos, Automatic) filled all 16 of the
  9.1.6 channels, while Lc/Rc/Cs/Vhc/Ts/Tbc stayed at exactly -120 dB (digital silence) the whole time.
  So 9.1.6 is the default. Larger layouts are only useful for testing (the app shows them as
  *Dolby Atmos · extended*).
- With Dolby Atmos = *Always On*, Music renders Atmos to binaural stereo itself and sends only two
  channels, so **use Automatic**. The app shows the setting and can switch it for you. Measured key:
  `com.apple.Music preferredDolbyAtmosPlaySetting` 10 = Automatic, 20 = Always On.
- Offline impulse self-test of the renderer (`sbctl engine selftest`): about 650–730 µs interaural
  delay and about 16 dB level difference at ±90°, so this is genuine HRTF rendering, not panning.

## Stereo upmix to 9.1.6 (not Atmos)

*Stereo as → Upmix to 9.1.6* (`StereoStyle.upmix916`) applies to 2-channel sources in **Fixed** mode.
A real-time upmixer spreads the stereo signal over the 16 virtual 9.1.6 speakers:

- **Centre:** each block, the correlated (centre-panned) part of the mid signal is estimated from the
  L/R correlation and balance and moved to C, power-preserving. At most 50 % of it moves, so L/R keep a
  phantom centre and the image does not collapse.
- **Front:** the L/R residual stays on L/R, with a little of it on Lw/Rw for width.
- **Ambience:** the side signal (L−R) only, low-passed at 7 kHz, goes to Ls/Rs/Rls/Rrs (-6/-7 dB). Each channel
  has its own 5–25 ms delay and two short allpasses, so the result is diffuse rather than doubled. The
  six heights get the same treatment high-passed at 200 Hz, at -9/-10.5 dB.
- **LFE:** the mono sum low-passed at 100 Hz.

Loudness matches *Virtual speakers* to within about 0.5 dB on the test signal. The render path is
allocation-free and lock-free. In release builds `sbctl engine tone --channels 2` used about 3.9 % of
one core with the upmix versus 1.3 % for virtual speakers.

This is an **upmix, not Dolby Atmos**: the detected format stays *Stereo*, `SpatialEngineStatus.upmixActive`
is set, and the channel meters show the 16 upmixed virtual-speaker levels. Try it with
`sbctl engine tone --channels 2 --stereo-style upmix916` (also works with `tap` and `loopback`).

## Apple spatial upmix (Apple's own "Spatialize Stereo")

*Stereo as → Apple spatial upmix* (`StereoStyle.appleSpatial`, `Engine/AppleStereo.swift`) runs stereo
through the two units macOS itself uses for Spatialize Stereo on headphones (graph
`mac_hal_spatial_stereo` in `/System/Library/Audio/Tunings/Generic/ADM/Spatial-stereo.dspg`):

```
stereo ──► Apple's stereo upmixer (aufx 'scty', 2 → 5.1) ──► AUSpatialMixer, 5.1 bed ──► headphones
           preset aufx-scty-appl-headphone-general-stereo     preset aumx-3dem-appl-headphone-general-stereo
```

- **Nothing is re-implemented.** The upmixer is not in the public component list, but
  `AudioDSP.component` exports its factory (`AUScottyFactory`), so the engine registers it for its own
  process with `AudioComponentRegister`. No system file is changed.
- **The upmixer only renders blocks of exactly its `MaximumFramesPerSlice`**, so the chain collects the
  sound into fixed blocks (128 frames at 48 kHz) and reads the result one block later.
- **Delay:** about 49 ms at 48 kHz end to end (the upmixer takes about twice the 21 ms it reports).
  Fine for music, slightly late against video.
- **Speaker positions** from Apple's stereo preset: L/R ±49° and C at −10° elevation, Ls/Rs ±130°.
- **Stereo inside a multichannel source** (the usual case on the Audio Works output): the engine fades
  from the multichannel render to this chain after 1 s with sound on L/R alone, and back at once when
  any other channel plays, as for the 9.1.6 upmix.
- **Checked:** the renderer state is read back and compared with Apple's stereo preset (102 values
  equal, 0 different); `sbctl engine selftest` has an "Apple spatial upmix" row per sample rate.
- **Left out:** the loudness normaliser and limiter that follow the spatializer in Apple's graph. They
  load the same way; this engine runs without a limiter.
- If a macOS update removes the upmixer, the mode falls back and Diagnostics says so.

Try it with `sbctl engine tone --channels 2 --stereo-style appleSpatial`.

## Surround and Atmos rendering

By default the engine loads the setup macOS uses for its own Spatial Audio on headphones, read from the system's
tuning files (`/System/Library/Audio/Tunings/Generic`): Apple's renderer in bed mode with its speaker positions,
listening room (impulse responses) and bass level. After loading, the renderer's state is read back and compared
with those files value by value; Diagnostics shows the result, and shows a fallback line only if the tuning could
not be used (2-channel sources, layouts other than 5.1 / 7.1 / 7.1.4 / 9.1.6, or files missing on a future macOS).
"Dry" in the settings renders the virtual speakers with no room. Some of the settings involved are not in Apple's
public headers, so a macOS update can change them; the engine then falls back to dry and says so.

## Lining up several outputs

Each output can be delayed by up to 10,000 ms. Auto-align (Outputs pane) finds the right delays in one of three ways:

- **Measure** plays a short noise from each output and times it with a wired or built-in microphone, then sets the
  delays and checks the result. This is the only way to get Bluetooth right, as those devices do not report their
  real latency. It finds latencies up to 3 s. The microphone is open only during the measurement; nothing is saved.
- **Use estimates** uses the latency each device reports, and at least 150 ms for Bluetooth.
- **Sync clicks** ticks on every output at once, so the delays can be set by ear.

Measure again if a Bluetooth device sounds off after reconnecting: its latency can change.
From the command line: `sbctl engine align --outputs <uid>,<uid> --mic <uid>` (audible).

## What macOS does not allow (tested, documented)

macOS shows the **Spatial Audio section / "Dolby Atmos" label in Control Centre only for devices it
deems eligible** (AirPods/Beats, built-in speakers). With SIP enabled there is no way to add a
third-party headset to that list:

1. **HAL property scan.** 3.5 M four-char property selectors were probed on the built-in speakers and
   on the Jabra. No "spatial capable" property exists; the only differences are standard data/clock
   source properties.
2. **Identity spoof.** The driver can present itself as *AirPods Pro* (Bluetooth transport, model
   `200E 4C`, headphone terminal type) via `Driver/configure-identity.sh`. macOS showed no Spatial
   Audio UI, and stopped routing audio to the device.
3. **Built-in speaker aggregate.** No Spatial Audio UI, and no volume control.

Eligibility is decided inside Apple's Bluetooth and audio daemons. Changing that would require
patching system binaries with SIP off, which is out of scope. The app therefore shows the **real
detected format** (Stereo / 5.1 / 7.1 / Dolby Atmos · 7.1.4 / 9.1.6) in its own window and menu bar extra
and never fakes an Apple indicator. Head tracking is not used (third-party headphones expose no
motion data to macOS).

## Install / use

```bash
./scripts/build-app.sh      # builds "build/Audio Works.app" (app + sbctl + driver), no Xcode needed
./scripts/install-app.sh    # copies it to /Applications and launches it
```

1. Open **Audio Works** and click **Install** for the Audio Works output (administrator password; SIP stays on).
2. Apple Music → Settings → Playback → **Dolby Atmos: Automatic** (or press *Set to Automatic* in the app).
3. Select **Audio Works** in the macOS Sound menu. The first time, allow the audio-input prompt
   (the app reads its own loopback).
4. Play an Atmos track. The app's badge shows **Dolby Atmos · 9.1.6** and the 16 channel meters move
   (**Dolby Atmos · 7.1.4** and 12 meters with the `atmos714` driver preset).

The app runs in the background (optional launch at login, optional menu bar icon). When headphones
connect it can switch the output to Audio Works automatically. When they disconnect it falls back
to a physical output, so audio never goes to a dead device.

## Command line (`sbctl`)

```
sbctl devices                  devices + headphone classification
sbctl status                   live status of the running app
sbctl driver                   driver state
sbctl default <uid|name>       set the system output
sbctl native create|destroy|list
sbctl engine selftest|tone|tap|loopback ...   renderer tests (see `sbctl engine help`)
sbctl update [--install]       compare with the latest release / update the app this tool is in
```

## Updates

`AppUpdate.swift` asks `api.github.com/repos/.../releases/latest` once at every start. A release counts only if it
has an https `github.com` disk image with a SHA-256 digest. Installing downloads the image, checks the digest,
mounts it read-only, and requires the app inside to have the same bundle identifier and exactly the release's
version (so a mislabelled release cannot cause a restart loop). The copy is staged next to the running app and
swapped in with a rename; the app then quits and a small shell waiter reopens it. With "Update automatically"
off, Settings only shows the new version and an Install button. The build is not signed with a Developer ID, so
macOS asks for microphone access again after each update.

## Layout

- `Driver/`: AudioServerPlugIn (C) 9.1.6 loopback (16 ch, switchable to 7.1.4 at runtime) with
  volume/mute, configurable identity, and a harness with about 150 checks (`Driver/tests/run.sh`).
- `Sources/SpatialBridgeCore/`: Core Audio helpers, device monitor, headphone classifier, native
  aggregate route, driver installer, and `Engine/` (AUSpatialMixer renderer: loopback, tap and test
  sources).
- `Sources/SpatialBridge/`: SwiftUI app (controller, UI, preferences, Apple Music setting).
- `Sources/sbctl/`: CLI.

## Uninstall

In the app: Settings → Audio Works output → **Uninstall**. Then delete
`/Applications/Audio Works.app`.
