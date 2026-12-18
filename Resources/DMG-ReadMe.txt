AUDIO WORKS
Dolby Atmos, Spatial Audio, multi-output, EQ and per-app routing for any headphones and speakers.

Requirements: macOS 14.2 or later, on an Apple Silicon or Intel Mac.


1. INSTALL
   Drag "Audio Works" onto the Applications folder in this window.


2. FIRST LAUNCH
   Audio Works isn't from the Mac App Store and isn't notarized by Apple, so macOS blocks it the first time:

   a) Open Applications and double-click Audio Works. macOS shows a warning. Click "Done" (or "Cancel").
   b) Open System Settings > Privacy & Security, scroll down to the line about "Audio Works",
      and click "Open Anyway". Confirm with your password or Touch ID.

   Alternative (Terminal, one line):
      xattr -dr com.apple.quarantine "/Applications/Audio Works.app"

   You only need to do this once.


3. SET UP (inside the app)
   - Click "Install" for the Audio Works output. macOS asks for your administrator password.
     This adds a virtual 9.1.6 Dolby Atmos output to the Sound menu. You can switch it to
     7.1.4 later in Settings > Audio Works output > Speaker layout.
     System Integrity Protection stays on, and no system files are modified.
   - Allow Microphone access when asked. Audio Works uses it to read its own virtual output
     in real time. Your real microphone is used only while you run Auto-align > Measure.
     Nothing is recorded or saved.
   - Choose "Audio Works" as the Sound output (the app offers a "Select" button).
   - Apple Music: Settings > Playback > Dolby Atmos = "Automatic" (the app can set this for you).


4. FEATURES
   Spatial Audio  - Dolby Atmos (up to 9.1.6) and 5.1/7.1 rendered in 3D on any headphones;
                    stereo can stay as-is or be widened or upmixed.
   Outputs        - Play to several headphones and speakers at once, with per-speaker delay (up to 10 s),
                    volume, and Auto-align, which times Bluetooth and other outputs by microphone.
   Apps           - Send individual apps to the outputs you choose (macOS asks for
                    "System Audio Recording" permission the first time).
   Equalizer      - 10-band parametric EQ for each output, with presets.


5. UNINSTALL
   Audio Works > Settings > Audio Works output > Uninstall (restores your normal sound setup),
   then quit the app and move it to the Trash.
