import PortholeKit
import SwiftUI

/// Short messages, and the words being dictated.
struct Notices: View {
    @Environment(Session.self) private var session
    #if os(visionOS)
    private static let asleep = "The computer's screen is asleep. Pinch it to wake it."
    #else
    private static let asleep = "The computer's screen is asleep. Tap it to wake it."
    #endif

    var body: some View {
        VStack(spacing: 10) {
            if case .connecting(let step) = session.phase { Label(step, systemImage: "wifi.exclamationmark").padding(.horizontal, 20).padding(.vertical, 12).notice() }
            if let notice = session.notice { Text(notice).padding(.horizontal, 20).padding(.vertical, 12).notice() }
            if session.struggling { Label("Slow connection", systemImage: "wifi.exclamationmark").padding(12).notice() }
            if session.isAsleep { Label(Self.asleep, systemImage: "moon.zzz").padding(.horizontal, 20).padding(.vertical, 12).notice() }
            if session.voice.isDictating {
                Label(session.voice.hearing.isEmpty ? "Listening" : session.voice.hearing, systemImage: "waveform")
                    .lineLimit(3).padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: 700).notice()
            }
        }
        .padding(20)
        .allowsHitTesting(false)
    }
}

struct ModifierKey: Identifiable {
    let name: String, value: Modifiers
    var id: String { name }
    static let all = [ModifierKey(name: "Super", value: .super), .init(name: "Ctrl", value: .control), .init(name: "Alt", value: .alt), .init(name: "Shift", value: .shift)]
}

/// Keys the on-screen keyboard lacks, and the Omarchy shortcuts used most.
struct Keys: View {
    @Environment(Session.self) private var session

    var body: some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow { key("Esc", Key.escape); key("Tab", Key.tab); key("Delete", Key.backspace); key("Return", Key.enter) }
            GridRow { key("←", Key.left); key("↓", Key.down); key("↑", Key.up); key("→", Key.right) }
            Divider()
            GridRow { key("Launch", Key.space, .super); key("Terminal", Key.enter, .super); key("Close", 0x57, .super); key("Full", 0x46, .super) }
            GridRow { ForEach(1..<5) { key("\($0)", 0x30 + UInt8($0), .super).accessibilityLabel("Workspace \($0)") } }
        }
        .padding(Self.margin)
    }

    #if os(visionOS)
    private static let margin = 24.0
    #else
    private static let margin = 16.0
    #endif

    private func key(_ name: String, _ code: UInt8, _ modifiers: Modifiers = []) -> some View {
        Button { session.tap(code, with: modifiers) } label: {
            #if os(visionOS)
            Text(name).frame(minWidth: 70)
            #else
            // The folded phone is narrow, so the keys share its width.
            Text(name).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
            #endif
        }
    }
}

struct Windows: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var close
    #if os(visionOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    var body: some View {
        let windows = session.scene?.windows ?? []
        VStack(alignment: .leading, spacing: 12) {
            Text("Windows").font(.title3)
            if windows.isEmpty { Text("Nothing is open on this computer.").foregroundStyle(.secondary) }
            ScrollView {
                ForEach(windows) { window in
                    HStack {
                        Button { session.focus(window.id) } label: {
                            VStack(alignment: .leading) {
                                Text(window.title.isEmpty ? window.app : window.title).lineLimit(1)
                                Text(window.app).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.borderless)
                        if session.canPopOut {
                            Button(window.out ? "Return" : "Pop Out") {
                                window.out ? putBack(window.id) : popOut(window.id)
                                close()
                            }
                            .accessibilityLabel("\(window.out ? "Return" : "Pop Out") \(window.title)")
                        }
                    }
                }
            }
            .frame(maxHeight: 420)
            if !session.preferences.separateWindows { Text("Turn on separate windows in Settings to pop these out.").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(24)
        .frame(idealWidth: 480, maxWidth: 480)
    }

    // The headset has room for a window each. The phone shows one at a time, in place of the desktop.
    #if os(visionOS)
    private func popOut(_ id: String) { openWindow(id: "window", value: id) }
    private func putBack(_ id: String) { dismissWindow(id: "window", value: id) }
    #else
    private func popOut(_ id: String) { session.alone = id }
    private func putBack(_ id: String) { session.alone = nil }
    #endif
}

struct StatisticsPanel: View {
    @Environment(Session.self) private var session

    var body: some View {
        let s = session.statistics
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
            row("Delay before display", String(format: "%.0f ms", s.total))
            row("Network, each way", String(format: "%.0f ms", s.roundTrip / 2))
            row("Capture and encode", String(format: "%.1f ms", s.host))
            row("Receive", String(format: "%.1f ms", s.receive))
            row("Decode", String(format: "%.1f ms", s.decode))
            Divider()
            row("New frames", "\(s.fps) per second")
            row("Data", String(format: "%.1f Mbps", s.megabits))
            row("Lost frames", "\(s.lost)")
            row("Video", session.codec)
            Text("A still screen sends almost nothing, so low numbers here are good.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(width: 320, alignment: .leading)
        }
        .monospacedDigit()
        .padding(24)
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary); Text(value) }
    }
}

extension View {
    /// The background behind a short message.
    func notice() -> some View {
        #if os(visionOS)
        glassBackgroundEffect()
        #else
        glassEffect()
        #endif
    }
}
