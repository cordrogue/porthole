import PortholeKit
import SwiftUI

/// The computer's desktop, with controls below it.
struct Desktop: View {
    @Environment(Session.self) private var session

    var body: some View {
        ZStack(alignment: .top) {
            if let scene = session.scene {
                VideoView(region: scene.desktop, name: "Desktop of \(session.host?.name ?? "the computer")", showsKeyboard: session.showsKeyboard)
                    .aspectRatio(scene.desktop.width / scene.desktop.height, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 10))
                    .windowShape(Shape.desktop(scene.desktop), keepsProportions: true)
            }
            Notices()
        }
        .persistentSystemOverlays(.hidden)
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) { Controls().padding(.top, 12) }
    }
}

/// One Linux window in a window of its own.
struct Popout: View {
    let id: String
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var size = CGSize.zero
    @State private var appeared = false

    var body: some View {
        let window = session.window(id)
        ZStack {
            if let window, window.out, !window.region.isEmpty {
                VideoView(region: window.region, name: window.title.isEmpty ? window.app : window.title).clipShape(.rect(cornerRadius: 10))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).glassBackgroundEffect()
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        // Resizing the window here resizes the real one, once the hand settles.
        .task(id: size) {
            guard size.width > 0 else { return }
            if appeared { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            appeared = true
            session.popOut(id, width: size.width, height: size.height)
        }
        .onChange(of: session.phase) { _, new in
            switch new {
            case .idle: dismiss()
            case .connecting: break
            case .live: session.popOut(id, width: size.width, height: size.height) // Back after a drop, so ask again.
            }
        }
        .onChange(of: window == nil) { _, gone in if gone { dismiss() } }
        .onAppear { if session.phase != .live { dismiss() } }
        .onDisappear { session.popIn(id) }
        .ornament(attachmentAnchor: .scene(.top), contentAlignment: .bottom) {
            HStack(spacing: 12) {
                Text(window?.title ?? "").lineLimit(1).frame(maxWidth: 360)
                Button("Return to Desktop", systemImage: "arrow.down.right.and.arrow.up.left") { dismiss() }
                Button("Close", systemImage: "xmark") { session.closeWindow(id) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.leading, 20).padding(.trailing, 8).padding(.vertical, 6)
            .glassBackgroundEffect()
            .padding(.bottom, 10)
        }
    }
}

/// Short messages, and the words being dictated.
private struct Notices: View {
    @Environment(Session.self) private var session

    var body: some View {
        VStack(spacing: 10) {
            if case .connecting(let step) = session.phase { Label(step, systemImage: "wifi.exclamationmark").padding(.horizontal, 20).padding(.vertical, 12).glassBackgroundEffect() }
            if let notice = session.notice { Text(notice).padding(.horizontal, 20).padding(.vertical, 12).glassBackgroundEffect() }
            if session.struggling { Label("Slow connection", systemImage: "wifi.exclamationmark").padding(12).glassBackgroundEffect() }
            if session.isAsleep { Label("The computer's screen is asleep. Pinch it to wake it.", systemImage: "moon.zzz").padding(.horizontal, 20).padding(.vertical, 12).glassBackgroundEffect() }
            if session.voice.isDictating {
                Label(session.voice.hearing.isEmpty ? "Listening" : session.voice.hearing, systemImage: "waveform")
                    .lineLimit(3).padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: 700).glassBackgroundEffect()
            }
        }
        .padding(20)
        .allowsHitTesting(false)
    }
}

private struct Controls: View {
    @Environment(Session.self) private var session
    @State private var shows: Panel?
    private enum Panel { case windows, keys, statistics }

    var body: some View {
        @Bindable var session = session
        HStack(spacing: 10) {
            Toggle("Keyboard", systemImage: "keyboard", isOn: $session.showsKeyboard)
            Toggle("Dictate", systemImage: "mic", isOn: Binding { session.voice.isDictating } set: { $0 ? session.voice.dictate() : session.voice.stopDictating() })
            Button("Return", systemImage: "return") { session.tap(Key.enter) }
            Divider().frame(height: 28)
            ForEach(ModifierKey.all) { modifier in
                Toggle(modifier.name, isOn: Binding { session.held.contains(modifier.value) } set: { on in
                    if on { session.held.insert(modifier.value) } else { session.held.remove(modifier.value) }
                })
                .labelStyle(.titleOnly)
                .help("Holds \(modifier.name) for the next key or click")
            }
            Button("Keys", systemImage: "command.square") { shows = .keys }.popover(isPresented: showing(.keys)) { Keys() }
            Divider().frame(height: 28)
            if session.hasHelper {
                Button("Windows", systemImage: "macwindow.on.rectangle") { shows = .windows }.popover(isPresented: showing(.windows)) { Windows() }
                Toggle("Use as Microphone", systemImage: "music.mic", isOn: Binding { session.voice.isSending } set: { $0 ? session.sendMicrophone() : session.stopMicrophone() })
            }
            Button("Statistics", systemImage: "speedometer") { shows = .statistics }.popover(isPresented: showing(.statistics)) { StatisticsPanel() }
            Button("Disconnect", systemImage: "xmark") { session.disconnect() }
        }
        .toggleStyle(.button)
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(12)
        .glassBackgroundEffect()
    }

    private func showing(_ panel: Panel) -> Binding<Bool> { Binding { shows == panel } set: { if !$0, shows == panel { shows = nil } } }
}

private struct ModifierKey: Identifiable {
    let name: String, value: Modifiers
    var id: String { name }
    static let all = [ModifierKey(name: "Super", value: .super), .init(name: "Ctrl", value: .control), .init(name: "Alt", value: .alt), .init(name: "Shift", value: .shift)]
}

/// Keys the headset's keyboard lacks, and the Omarchy shortcuts used most.
private struct Keys: View {
    @Environment(Session.self) private var session

    var body: some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow { key("Esc", Key.escape); key("Tab", Key.tab); key("Delete", Key.backspace); key("Return", Key.enter) }
            GridRow { key("←", Key.left); key("↓", Key.down); key("↑", Key.up); key("→", Key.right) }
            Divider()
            GridRow { key("Launch", Key.space, .super); key("Terminal", Key.enter, .super); key("Close", 0x57, .super); key("Full", 0x46, .super) }
            GridRow { ForEach(1..<5) { key("\($0)", 0x30 + UInt8($0), .super).accessibilityLabel("Workspace \($0)") } }
        }
        .padding(24)
    }

    private func key(_ name: String, _ code: UInt8, _ modifiers: Modifiers = []) -> some View {
        Button { session.tap(code, with: modifiers) } label: { Text(name).frame(minWidth: 70) }
    }
}

private struct Windows: View {
    @Environment(Session.self) private var session
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismiss) private var close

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
                                if window.out { dismissWindow(id: "window", value: window.id) } else { openWindow(id: "window", value: window.id) }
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
        .frame(width: 480)
    }
}

private struct StatisticsPanel: View {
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

/// Window sizes, in points.
enum Shape {
    static let list = CGSize(width: 760, height: 640)
    static func desktop(_ region: Region) -> CGSize {
        let width = region.width / region.height > 2 ? 2200.0 : 1600.0
        return CGSize(width: width, height: width * region.height / max(region.width, 1))
    }
}

extension View {
    /// Asks the headset to give this view's window a size. The person can still change it.
    func windowShape(_ size: CGSize, keepsProportions: Bool) -> some View { background(WindowShape(size: size, keepsProportions: keepsProportions)) }
}

private struct WindowShape: UIViewRepresentable {
    let size: CGSize
    let keepsProportions: Bool

    final class Probe: UIView {
        var wanted: (CGSize, Bool)? { didSet { apply() } }
        private var applied: CGSize?
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        private func apply() {
            guard let scene = window?.windowScene, let (size, keeps) = wanted, applied != size else { return }
            applied = size
            scene.requestGeometryUpdate(.Vision(size: size, resizingRestrictions: keeps ? .uniform : .freeform))
        }
    }
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.wanted = (size, keepsProportions) }
}
