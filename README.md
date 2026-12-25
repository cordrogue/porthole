# Porthole

Shows a Linux computer's desktop on Apple Vision Pro, and gives any Linux window a window of its own. Built for Omarchy (Hyprland) over Tailscale. It also connects to a plain Sunshine host, without the extras.

## How it fits together

```text
Vision Pro                                          Linux computer
┌───────────────────────────┐                      ┌──────────────────────────────────┐
│ Vision/  the app          │   video, sound       │ Sunshine  (Porthole's own copy)  │
│   windows, hands, voice   │ ◀─────────────────── │   captures and encodes           │
│                           │   pointer, keys      │                                  │
│ Kit/     the connection   │ ───────────────────▶ │                                  │
│   Moonlight core, decoder │                      │                                  │
│                           │   windows, text,     │ Linux/  the porthole helper      │
│                           │ ◀──── microphone ──▶ │   virtual screen, window layout  │
└───────────────────────────┘                      └──────────────────────────────────┘
```

- `Kit/` is a Swift package with no user interface: pairing, the stream, video and sound decoding, and the helper's messages. It wraps `moonlight-common-c`, the network core of Moonlight. `porthole-probe` is a Mac command that streams without a headset.
- `Vision/` is the visionOS app. `VisionTests/` runs it in the simulator.
- `Linux/` is the helper, one Go program with no dependencies. It makes a virtual screen in Hyprland, runs a private Sunshine to stream it, and moves windows on request. Any Sunshine you already use for games is left alone.

**Separate windows share one video.** The virtual screen is taller than the desktop. Windows you pop out float in the hidden part below it, and the headset cuts each one out into its own window. One encoder and one decoder serve all of them, so they stay in step and cost little.

## Set up a Linux computer

It needs Hyprland, Sunshine and `wtype`. On Omarchy, `omarchy install service sunshine` adds Sunshine, and `wtype` is already there.

1. On the Mac, run `make porthole-helper`. Copy the program it names to the Linux computer. With Go installed there, `go run . setup` in `Linux/` does steps 1 and 2 together.
2. On the Linux computer, run `./porthole setup`. It installs itself and starts in the background at login.
3. In the app, choose **Add Computer** and enter its Tailscale name. Run the `porthole pair` command it shows on the Linux computer.

`porthole status` checks everything. If the computer's own screens ever stay off, run `porthole restore`. Tailscale needs no firewall changes; `porthole setup --lan` opens the ports to other devices on the local network.

## Use

| Do this | To get this |
| --- | --- |
| Look and pinch | Click. Twice for a double click. |
| Pinch and move | Scroll. A flick keeps going. |
| Pinch, hold until the ring shows, then move | Drag |
| Pinch, hold until the ring shows, then let go | Right-click |
| Super, Ctrl, Alt or Shift in the toolbar | Holds it for the next key or click. Super and a pinch moves a window. |
| Dictate | Types what you say. The headset does the recognition, so no sound leaves it. |
| Windows, then Pop Out | Gives a Linux window its own window. Resize it and the real one resizes. |

A connected keyboard, trackpad or mouse works too.

## Security

Pairing exchanges certificates, proven by the PIN. After that the app accepts only that computer, and the helper accepts only devices paired with it. Input is always encrypted. Video and sound are encrypted too, except over Tailscale, which has already done it. Logs never hold typed text, dictated words, keys or window titles.

## Build and test

From the repo root: `make test`, `make build`, `make porthole-ui-test`, and `make testflight-porthole` after raising `CURRENT_PROJECT_VERSION` in `project.yml`.

`Linux/testdata` holds example messages that both the Swift and Go tests check, because the app and the helper must agree on them.

To check a real computer from the Mac:

```sh
cd Kit
swift run porthole-probe pair workstation
swift run porthole-probe stream workstation 10 3840x2160 60 1440
```

Add `--sound` to see how loud, and at what pitch, the computer's sound arrives.

To run the whole app against one, set `TEST_RUNNER_PORTHOLE_HOST` to its address for `make porthole-ui-test`, and enter the PIN the test prints. To test reconnecting as well, set `TEST_RUNNER_PORTHOLE_DROP=1` and restart the helper while it streams.

## License

GPL-3.0, because the Moonlight core is. Its App Store exception allows TestFlight and App Store distribution as long as this source is also available under the GPL. Publish the source before sharing the app with anyone else.

## Not built yet

- **Foveated video.** visionOS doesn't tell ordinary windows where you look. An immersive version could, with an entitlement Apple grants on request (`com.apple.developer.foveated-streaming-provider`, visionOS 27).
- **3D rendered on Linux.** Apple's foveated streaming framework, which works with NVIDIA CloudXR, is the likely route.
- **AV1.** Only M5 headsets decode it, and it has no 4:4:4 mode on NVIDIA cards.
