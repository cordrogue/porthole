# Teleris

Bring a Linux desktop into Apple Vision Pro. Pop a terminal out beside your editor and resize the real window by resizing its spatial counterpart. The same project builds for iPhone.

[Project site](https://porthole.cordrogue.com/) · [Privacy](https://porthole.cordrogue.com/privacy.html) · [Roadmap and A/B testing](ROADMAP.md) · [Support](https://github.com/cordrogue/porthole/issues)

**Pre-release.** The planned App Store edition includes a free sample workspace and repeatable one-hour connections to a real computer. Unlimited sessions cost US $19 per year (auto-renewing) or US $49 once. Apple handles purchases and restoration. Source, the Linux companion and build instructions are available here without charge.

## Compatibility

- Apple Vision Pro requires visionOS 26 or later. The iPhone target requires iOS 27.1 or later.
- Omarchy with Hyprland is the primary host for spatial windows. The companion needs Sunshine, wtype and a user systemd session.
- Standard Sunshine can pair without the companion and offers a single desktop. Other Linux environments, Windows and macOS are validation targets. Separate windows and microphone forwarding require the companion.

## How it fits together

```text
Vision Pro or iPhone                                Linux computer
┌───────────────────────────┐                      ┌──────────────────────────────────┐
│ App/     the app          │   video, sound       │ Sunshine  (Teleris's own copy)   │
│   windows, hands, voice   │ ◀─────────────────── │   captures and encodes           │
│                           │   pointer, keys      │                                  │
│ Kit/     the connection   │ ───────────────────▶ │                                  │
│   Moonlight core, decoder │                      │                                  │
│                           │   windows, text,     │ Linux/  the porthole helper      │
│                           │ ◀──── microphone ──▶ │   virtual screen, window layout  │
└───────────────────────────┘                      └──────────────────────────────────┘
```

- `Kit/` is a Swift package with no user interface: pairing, the stream, video and sound decoding, and the helper's messages. It wraps `moonlight-common-c`, the network core of Moonlight. `porthole-probe` is a Mac command that streams without a headset.
- `App/` is one app for both devices. `VisionDesktop.swift` and `PhoneDesktop.swift` hold what differs: how the desktop and its controls are laid out. Everything else is shared. `AppTests/` runs it in both simulators.
- `Linux/` is the helper, one Go program with no dependencies. It makes a virtual screen in Hyprland, runs a private Sunshine to stream it, and moves windows on request. Any Sunshine you already use for games is left alone.

**Separate windows share one video.** The virtual screen is taller than the desktop. Windows you pop out float in the hidden part below it, and the app cuts each one out: into its own window on Vision Pro, or in place of the desktop on iPhone. One encoder and one decoder serve all of them, so they stay in step and cost little.

## How the two devices stay in sync

- **The app.** Both come from one target with one version number. `testflight.sh` uploads neither unless both build.
- **Your computers.** Pair once and the computer appears on both. Each pairing is one item in iCloud Keychain, so it needs the same Apple Account and iCloud Keychain on both. Removing a computer removes it from both.
- **The desktop.** One device shows it at a time. Opening it on one makes the helper tell the other, which stops and says so.

Settings stay on each device, because the right size and speed differ.

## Linux setup

Teleris was previously called Porthole. The Linux command and service remain `porthole` so existing installations keep working.

Install [Sunshine](https://github.com/SunshineStream/Sunshine/releases/latest) and `wtype` on your Hyprland host. On Omarchy, `omarchy install service sunshine` adds Sunshine, and `wtype` is already there.

1. On the Mac, run `make porthole-helper`. Copy the program it names to the Linux computer. Use `make helper ARCH=arm64` for ARM64. Alternatively, with Go 1.25 or later on the Linux computer, run `cd Linux && go run . setup` there and skip step 2.
2. On the Linux computer, run `./porthole setup`. It installs itself and starts in the background at login.
3. In the app, choose **Add Computer** and enter its Tailscale name. Run the `porthole pair` command it shows on the Linux computer.

`porthole status` checks everything. If the computer's own screens ever stay off, run `porthole restore`. Prefer a trusted private network. `porthole setup --lan` opens the ports to other devices on the local network.

For desktop-only pairing with ordinary Sunshine, enter the PIN in Sunshine’s web interface. Ensure it has a Desktop entry and no active session you need to keep. To try the interface offline, select **Sample workspace**, then **Windows → Pop Out**.

## Use

### On Vision Pro

| Do this | To get this |
| --- | --- |
| Look and pinch | Click. Twice for a double click. |
| Pinch and move | Scroll. A flick keeps going. |
| Pinch, hold until the ring shows, then move | Drag |
| Pinch, hold until the ring shows, then let go | Right-click |
| Super, Ctrl, Alt or Shift in the toolbar | Holds it for the next key or click. Super and a pinch moves a window. |
| Dictate | Types what you say. The headset does the recognition, so no sound leaves it. |
| Windows, then Pop Out | Gives a Linux window its own window. Resize it and the real one resizes. |

### On iPhone

| Do this | To get this |
| --- | --- |
| Tap | Click |
| Slide a finger | Scroll |
| Hold until it taps back, then slide | Drag |
| Hold until it taps back, then let go | Right-click |
| Pinch with two fingers | Zoom. Two fingers also move a zoomed picture. |
| Fold the phone halfway | Puts the desktop on one half and a trackpad on the other |
| Keyboard | Types, with Esc, Tab, arrows and the modifiers above the keys |
| Windows, then Pop Out | Shows that one window alone, sized for the phone |

**Fit this iPhone**, the usual size there, matches the screen pixel for pixel. Folding or turning the phone restarts the video at the new shape, which takes a moment. If you leave the app for more than two minutes it doesn't reconnect by itself, so a glance at the phone never takes the desktop from the headset.

A connected keyboard, trackpad or mouse works on both.

## Privacy and support

Pair only with trusted computers. Teleris checks paired certificates and requests media encryption on all routes. Keep hosts on a trusted network or VPN. Review the [privacy policy](docs/privacy.html) before sharing diagnostics. For public issues use synthetic examples without names, addresses, pairing codes, logs or personal screenshots.

## Build and test

Use Xcode 27.3 with visionOS and iOS SDKs, XcodeGen, Swift 6.2 or later and Go 1.25 or later. From the checkout root run:

```sh
make test       # Swift, Go and shared protocol checks
make build      # regenerate and build both targets unsigned
make helper     # cross-compile the Linux companion
make ui-test    # Apple Vision Pro and iPhone Duo simulators
```

Run `make generate` after project.yml changes. Open Porthole.xcodeproj and choose the Porthole scheme for a simulator. Use your own signing settings and unique bundle identifiers for local device builds. Keep local signing edits out of commits. The release upload script is for maintainers only and reads signing configuration outside this repository. Set BUILD to override the build directory.

`Linux/testdata` holds example messages that both the Swift and Go tests check, because the app and the helper must agree on them.

To check a real computer from the Mac:

```sh
cd Kit
swift run porthole-probe pair workstation
swift run porthole-probe stream workstation 10 3840x2160 60 1440
```

Add `--sound` to see how loud, and at what pitch, the computer's sound arrives.

Debug builds can isolate the sample workspace for UI tests. Launch the app with the arguments `-sample YES`.

To run the whole app against one, set `TEST_RUNNER_PORTHOLE_HOST` to its address for `make porthole-ui-test`, and enter the PIN the test prints. To test reconnecting as well, set `TEST_RUNNER_PORTHOLE_DROP=1` and restart the helper while it streams.

## License and release source

Copyright 2026 Teleris contributors. You may modify and redistribute Teleris under [GNU GPL version 3 with the App Store Distribution Exception](LICENSE). No warranty is provided to the extent permitted by law. The exception permits app store distribution with a separate unrestricted GPL source channel. See [notices and dependency revisions](NOTICE.txt). Sunshine and Tailscale are separate installations.

Find the build number in Settings → Source, licenses and privacy. Download the corresponding [source tag](https://github.com/cordrogue/porthole/tags) or check out `build-N` with Git. Historical snapshots [build 2](https://github.com/cordrogue/porthole/tree/build-2) and [build 3](https://github.com/cordrogue/porthole/tree/build-3) omit local signing settings and private metadata. The license and source remain available independently of any purchase.
