# Host compatibility

Porthole is an Apple client. These priorities describe the computer being streamed. A Sunshine connection alone does not imply support for spatial windows.

1. **Omarchy Linux with Hyprland.** Keep this the first system for every feature. Check pop-out, resize, focus, typing, microphone, handoff and monitor restoration on a real computer before release. Keep hardware-specific profiles local and opt-in. Promote a workaround to a general capability check only after reproducing it with synthetic fixtures.
2. **Broader Linux.** Check standard Sunshine first on GNOME, KDE Plasma and X11 across supported GPU vendors. Exercise pairing, keyboard layouts, display scaling, audio, sleep and reconnection. Split Hyprland-specific operations from the companion protocol. Add compositor integrations incrementally.
3. **Windows.** Validate desktop streaming on Windows 11. Prototype a companion with a virtual display, window enumeration and a reversible layout. Test multi-monitor DPI, focus, dialogs and recovery after a crash. Compare individual window capture against the shared display before promising spatial windows.
4. **macOS.** Evaluate Sunshine compatibility separately from a ScreenCaptureKit companion. Test screen recording permissions, Accessibility, window movement and audio. The Mac probe is a diagnostic client.

Keep capability-specific controls hidden until a host reports support. Record tested combinations with OS, desktop, GPU family and app version. Never include identifying hardware details or addresses.

## Streaming experiments

Keep Moonlight and Sunshine as baseline A. First isolate the video input to the existing decoder from Moonlight types. Prototype B on Omarchy with the same virtual screen, hardware HEVC encoding and an established encrypted transport. Preserve the existing renderer and window coordinates. Include pairing, key release on disconnect, loss recovery and cleanup in the comparison. Only switch defaults after both device classes pass the same workloads.

The Mac probe already supports a smaller A/B experiment. After pairing, run the same scrolling text workload at the same size and frame rate with and without full color resolution.

```sh
cd Kit
swift run porthole-probe stream workstation 60 2560x1440 60
swift run porthole-probe stream workstation 60 2560x1440 60 --standard-color
```

Repeat in reverse order. Discard the first five seconds. Check the actual negotiated formats differ. Compare the reported median and 95th percentile decode and receive times, throughput, loss, text clarity and host load. Keep raw output private. The probe moves the pointer unless passed `--still`, can take over an active session and ends streaming when done. Saving a frame requires explicit `--save-frame`. Use a disposable desktop. No measurements are sent to the project.
