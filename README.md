<p align="center"><img src="Resources/AppIcon-1024.png" width="128" alt="Audio Works icon"></p>

# Audio Works

**Dolby Atmos and Spatial Audio on any headphones, on your Mac.**

macOS plays Dolby Atmos in 3D only on AirPods, Beats and the built-in speakers. Audio Works brings it to the
headphones you already own (USB, Bluetooth, wireless or wired), and lets you play to several headphones and
speakers at the same time.

**[Download the latest version](https://github.com/Suhas-Neramya/audio-works/releases/latest)**

## Features

- **Dolby Atmos on any headphones.** Atmos from Apple Music (up to 9.1.6) and 5.1 / 7.1 surround are rendered in 3D
  with Apple's own decoder and spatial renderer.
- **Apple tuning.** Surround and Atmos use the same speaker positions, listening room and bass level that macOS
  uses for its own Spatial Audio. A dry mode without the room is one click away.
- **Two speaker layouts.** Switch between 9.1.6 (16 speakers) and 7.1.4 (12 speakers, the layout Apple's
  headphone tuning is made for) from Settings, without reinstalling anything.
- **3D room.** See every virtual speaker light up around you as it plays, each drawn at the angle it is rendered
  from. Click a speaker to hear it alone.
- **Multi-output.** Play to several headphones and speakers at once. Each output has its own volume, EQ and delay
  (up to 10 seconds).
- **Auto-align.** Lines up all outputs, Bluetooth included, by timing each one with a microphone. You can also
  align by ear with sync clicks.
- **Per-app routing.** Send individual apps to the outputs you choose.
- **Equalizer.** A 10-band parametric EQ with presets for every output, including the EQs macOS itself applies
  for Apple's wired earphones.
- **Stereo your way.** Keep stereo as it is, widen it, upmix it to 9.1.6, or use **Apple spatial upmix**, which
  runs Apple's own Spatialize Stereo on any headphones. Upmixed stereo is always labelled as stereo, never as
  Dolby Atmos.
- **Honest status.** The app shows the format that is really playing, and its Diagnostics page shows how the sound
  is being rendered.
- **Updates itself.** Each time it starts, the app checks this page for a newer release and installs it. You can
  turn that off in Settings.

## Requirements

- macOS 14.2 or later, on an Apple silicon or Intel Mac
- Apple Music (or another app that plays Dolby Atmos or surround sound) for Atmos content

## Install

1. Download `Audio-Works-<version>.dmg` from [Releases](https://github.com/Suhas-Neramya/audio-works/releases/latest)
   and drag **Audio Works** to Applications.
2. Open the app. It is not notarized by Apple, so macOS blocks it the first time: go to
   **System Settings → Privacy & Security** and click **Open Anyway**. You only do this once.
3. In the app, click **Install** for the Audio Works output and enter your administrator password.
4. Allow **Microphone** access when macOS asks. The app needs it to read its own virtual output.
5. Choose **Audio Works** as your sound output.
6. In Apple Music, set **Settings → Playback → Dolby Atmos** to **Automatic**. The app can do this for you.

Play an Atmos track and the app shows **Dolby Atmos · 9.1.6** (or **7.1.4**, if you picked that speaker layout).

## Privacy

- System Integrity Protection stays on, and no system files are changed.
- Your microphone is used only while you run **Auto-align → Measure**, to time your speakers and headphones.
- Nothing is recorded, saved or sent anywhere.
- The only time the app goes online is the update check at start: a plain request to GitHub's public releases
  page, with nothing about you or your Mac's audio in it.

## Good to know

- The Dolby Atmos label in Control Centre is reserved by macOS for AirPods, Beats and the built-in speakers.
  Audio Works shows the real format in its own window and menu bar icon instead.
- Head tracking and Personalised Spatial Audio profiles are not available to third-party apps.
- The Apple tuning reads settings that ship with macOS. If a macOS update changes them, the app switches to dry
  rendering and says so in Diagnostics.

## Uninstall

In the app, open **Settings → Audio Works output → Uninstall**. This restores your normal sound setup. Then quit
the app and move it to the Trash.

## Build from source

No Xcode project is needed, only the Xcode command line tools.

```bash
./scripts/build-app.sh      # builds build/Audio Works.app (app, command line tool and driver)
./scripts/install-app.sh    # copies it to /Applications and opens it
./scripts/make-dmg.sh       # creates the disk image in dist/
```

How it works, the measurements behind it and the command line tool are described in the
[technical notes](docs/TECHNICAL.md).

---

Audio Works is an independent project and is not affiliated with Apple or Dolby Laboratories. Dolby and Dolby Atmos
are trademarks of Dolby Laboratories. Apple, AirPods and Apple Music are trademarks of Apple Inc.
