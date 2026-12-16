# Mac-Volume

Control individual apps and adjust fixed-volume displays from the Mac menu bar.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/mixer-dark.png">
  <img src="docs/screenshots/mixer-light.png" width="356" alt="Mixer with a display, Music, Safari and muted system sounds">
</picture>

The screenshot uses sample levels and app names. See the [WebKit limitation](#limitations) for Safari.

## Features

- Use the volume keys or a keyboard knob with displays that have no writable volume control.
- Switch output devices from the heading. Native devices keep their macOS volume controls.
- Set a separate level or mute for each active app. Settings follow app identity across restarts.
- Drag the round master thumb for continuous adjustment. The thumb shows the saved position even while muted. Volume keys use 16 steps.
- Scroll through active apps while keeping the master controls in place.
- Enable Launch at Login from the options menu. No Dock icon, helper daemon or virtual audio driver.

![Software volume indicator](docs/screenshots/level.png)

## Requirements

macOS 26 or later on Apple Silicon or Intel. Source builds need Xcode 26 or later with Swift 6.2 or newer. There are no third-party packages.

## Install

After a successful [manual workflow run](https://github.com/manikpruthi/Mac-Volume/actions/workflows/Mac-Volume-build.yml), download the universal artifact, extract it, open the DMG and drag Mac-Volume to Applications. The artifact also includes a ZIP and SHA-256 checksums. Choose the Mac-Volume universal artifact. The one-day `unsigned` archive is a build intermediate. Owner dispatches on `main` use a separate runner and the branch-restricted `local-signing` environment to self-sign the app and DMG. The app requirement binds its bundle ID to the signing certificate (expires 2046-12-16 21:23:35 UTC). CI appends the run number to the bundle build number. Local builds remain ad-hoc signed. Neither route includes Apple notarization. Keep Gatekeeper enabled. The first switch may require new Accessibility and system audio approvals. Verify permissions after updates.

To build from source on a Mac with Xcode selected, run these commands from the repository root.

```sh
./build.sh                    # Debug app in ~/Library/Caches/Mac-VolumeBuild/
./package.sh                  # Universal release, DMG and ZIP in release/
open release/*.dmg
```

Quit any previous instance before replacing it. Version 0.2.3 uses the name `Mac-Volume.app` and retains the same bundle identifier and signing requirement. Keep only one installed copy. Open the installed app from Applications and look for the speaker icon in the menu bar.

## Permissions

In System Settings → Privacy & Security, allow Mac-Volume under **Accessibility** for volume keys on fixed-volume outputs. Allow **Screen & System Audio Recording** for software attenuation and per-app mixing. Use the mixer buttons to open the relevant settings. macOS may ask again after a rebuild or require a relaunch.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/permission-dark.png">
  <img src="docs/screenshots/permission-light.png" width="356" alt="Fixed output awaiting system audio access with a button to open the recording settings">
</picture>

On a fixed-volume output, the mixer checks access even at 100%. If capture is unavailable, one Settings button replaces the software controls. Reopen the mixer after granting access to refresh permissions. The app also checks when changing outputs and before software adjustments. System audio access is checked on demand. Starting in 0.2.2, an active volume-key tap checks Accessibility before handling or re-enabling events and every 250 ms while idle. Losing access removes the tap and stops the timer. Reopen the mixer after restoring access. If input becomes unresponsive, use Spotlight to open Terminal and run `pkill -x Mac-Volume`. A denied adjustment leaves saved levels alone and cannot trigger a successful volume indicator.

The engine processes audio in memory. It does not save or transmit the samples. Without capture access, the app leaves system playback untouched and cannot apply software volume. Native device volume remains available.

## Usage

| Control | Action |
| --- | --- |
| Speaker in the menu bar | Open or close the mixer |
| Output name | Choose a playback device |
| Speaker next to a fader | Mute or unmute |
| Click or drag a fader | Set the level |
| Arrow keys on a focused fader | Adjust by 1/16 |
| Option + arrow | Adjust by one percentage point |
| Escape | Dismiss the mixer |
| Ellipsis | Launch at Login or Quit |
| Command + Q with the mixer open | Quit |

## How it works

Core Audio listeners track devices and running audio processes. Native volume goes straight to the output. On fixed-volume devices, a media key tap handles volume steps and a small panel shows the result on the display under the pointer.

A private aggregate device combines one tap per adjusted app and, when needed, a master tap that excludes those apps and the mixer itself. The render callback applies each gain once. A 30 ms ramp carries its remaining frame count across callbacks. Returning the last app to 100% restores its gain immediately through the ramp, even while the graph waits up to eight seconds to shut down.

The mixer is built on demand and released when dismissed. It queries the device list when the picker opens, reuses unchanged app rows and keeps diagnostic writes off the main thread. See the [design plan](docs/DESIGN.md).

## Performance

In the initial 0.2.0 redesign on one Apple Silicon Mac with a fixed-volume display, physical footprint went from 14.63 to 10.78 MiB at idle, 67.84 to 14.28 MiB with the mixer open, and 32.05 to 13.78 MiB after closing it. The first synchronous open call took 89 ms before and 60 ms after. This measures the call returning, not the time to a displayed frame.

These are local observations from instrumented release builds, one original run and the median of three redesigned runs. The app ran through LaunchServices with permission prompts disabled, no active audio graph and no additional app processes. Samples used `ri_phys_footprint` at two seconds after startup, one second after opening and three seconds after closing. Each run included 300 unchanged UI refreshes before closing. Active audio and permission prompts can change these values.

The 0.2.1 follow-up measured 11.09 MiB idle, 14.19 MiB open and 13.77 MiB after closing using the same three-run method with capture access off. The open panel now displays the permission action in this state. These figures do not measure active mixing.

To sample a running copy, use `swift run Mac-Volume-diag measure "$(pgrep -x Mac-Volume)" --seconds 15` with one instance running.

## Tests and builds

Run **Actions → Mac-Volume universal build → Run workflow** for future changes. Pushes and pull requests do not trigger it. The macOS runner executes `swift test`, packages both architectures, checks both executable slices before signing and verifies the signed installers, and retains artifacts for seven days. Tests include synthetic audio buffers and require no recording grants. The Intel slice is cross-compiled.

Hardware checks are separate. Build tone sources with `Scripts/make-test-apps.sh` before using `swift run Mac-Volume-diag app-test` on a test device. This plays tones. The optional `--switch` flag changes the default output during testing. The `engine-test` command needs a loopback device. Logs are in `~/Library/Logs/Mac-Volume/`.

## Limitations

- Safari and other apps using the shared WebKit audio service can appear together as WebKit audio. There is no per-tab control.
- Only active audio processes appear. Protected streams may be unavailable. Mixing applies to the selected output.
- Software gain attenuates only. Native mute requires a writable mute property.
- Test physical keys, output changes, sleep/wake and real playback on the intended hardware. CI cannot verify these interactions.

## Project layout

```text
Sources/
  Mac-Volume/        AppKit menu bar, mixer and indicator
  MacVolumeCore/     Gain, identity, routing and persistence
  MacVolumeAudio/    Device monitoring, process taps and rendering
  MacVolumeControl/  Controller and audio graph lifecycle
  Mac-Volume-diag/   Diagnostic CLI
  TonePlayer/        Test audio source
Tests/               Swift Testing suites
Resources/           Bundle metadata
Scripts/             Icon renderer, installer and test fixtures
docs/                Design and screenshots
build.sh             Universal app builder
package.sh           DMG and ZIP packaging
```

## License

No license has been specified.
