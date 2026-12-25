#if os(visionOS)
import PortholeKit
import SwiftUI

// What only the headset has: windows placed around the room, with controls floating beside them.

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
#endif
