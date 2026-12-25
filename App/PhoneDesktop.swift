#if os(iOS)
import PortholeKit
import SwiftUI

// What only the phone has: one screen that folds, with the system's own toolbar.

/// The computer's desktop. Half folded, the picture takes one half and the other becomes a trackpad.
struct Desktop: View {
    @Environment(Session.self) private var session
    @Environment(\.displayScale) private var displayScale
    @State private var panel: Panel?
    private enum Panel: Identifiable { case windows, keys, statistics; var id: Self { self } }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let halves = Halves(size: proxy.size, fold: proxy.reservedRegions(kind: .division).first?.frame)
                ZStack(alignment: .topLeading) {
                    screen(halves.screen.size).frame(width: halves.screen.width, height: halves.screen.height).offset(x: halves.screen.minX, y: halves.screen.minY)
                    if let pad = halves.pad {
                        Trackpad().frame(width: pad.width, height: pad.height).offset(x: pad.minX, y: pad.minY)
                    }
                    Notices().frame(width: halves.screen.width).offset(x: halves.screen.minX, y: halves.screen.minY)
                }
                .onChange(of: halves.screen.size, initial: true) { _, size in
                    // The keyboard only covers the desktop for a while, so it doesn't change its shape.
                    if !session.showsKeyboard { session.fit(width: size.width, height: size.height, pixelsPerPoint: displayScale) }
                }
            }
            .background(.black, ignoresSafeAreaEdges: .all)
            .safeAreaInset(edge: .bottom, spacing: 0) { if session.showsKeyboard { KeyRow() } }
            .toolbar { controls }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .sheet(item: $panel) { panel in
                Group {
                    switch panel {
                    case .windows: Windows()
                    case .keys: ScrollView { PhoneKeys() }
                    case .statistics: StatisticsPanel()
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    @ViewBuilder private func screen(_ size: CGSize) -> some View {
        if let scene = session.scene, let region = session.viewed {
            let window = session.alone.flatMap(session.window)
            VideoView(region: region, name: region == scene.desktop ? "Desktop of \(session.host?.name ?? "the computer")" : window?.title ?? "",
                      showsKeyboard: session.showsKeyboard, fillsWidth: session.showsKeyboard)
                // A window shown alone becomes the size of this screen, and does so again after a drop or a fold.
                .task(id: Alone(window: session.alone, size: session.showsKeyboard ? nil : size, live: session.phase == .live)) {
                    guard let id = session.alone, session.phase == .live, !session.showsKeyboard else { return }
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled { session.popOut(id, width: size.width, height: size.height) }
                }
                .onChange(of: session.phase == .live && session.alone != nil && window == nil) { _, closed in if closed { session.alone = nil } }
        }
    }
    private struct Alone: Equatable { var window: String?, size: CGSize?, live: Bool }

    @ToolbarContentBuilder private var controls: some ToolbarContent {
        @Bindable var session = session
        ToolbarItemGroup(placement: .bottomBar) {
            Toggle("Keyboard", systemImage: "keyboard", isOn: $session.showsKeyboard)
            Toggle("Dictate", systemImage: "mic", isOn: Binding { session.voice.isDictating } set: { $0 ? session.voice.dictate() : session.voice.stopDictating() })
            Button("Keys", systemImage: session.held.isEmpty ? "command.square" : "command.square.fill") { panel = .keys }
            if session.alone != nil {
                Button("Return to Desktop", systemImage: "arrow.down.right.and.arrow.up.left") { session.alone = nil }
            } else if session.hasHelper {
                Button("Windows", systemImage: "macwindow.on.rectangle") { panel = .windows }
            }
            Menu("More", systemImage: "ellipsis") {
                if session.alone != nil { Button("Windows", systemImage: "macwindow.on.rectangle") { panel = .windows } }
                if session.hasHelper {
                    Toggle("Use as Microphone", systemImage: "music.mic", isOn: Binding { session.voice.isSending } set: { $0 ? session.sendMicrophone() : session.stopMicrophone() })
                }
                Button("Statistics", systemImage: "speedometer") { panel = .statistics }
            }
            Button("Disconnect", systemImage: "xmark") { session.disconnect() }
        }
    }
}

/// Divides the screen at the fold while the phone is half open.
struct Halves: Equatable {
    var screen: CGRect
    /// The lower half when the phone stands like a laptop, or the right half when it's held like a book.
    var pad: CGRect?

    init(size: CGSize, fold: CGRect?) {
        screen = CGRect(origin: .zero, size: size)
        guard let fold, size.width > 0, size.height > 0 else { return }
        if fold.width >= fold.height {
            guard fold.minY > 100, size.height - fold.maxY > 100 else { return }
            screen.size.height = fold.minY
            pad = CGRect(x: 0, y: fold.maxY, width: size.width, height: size.height - fold.maxY)
        } else {
            guard fold.minX > 100, size.width - fold.maxX > 100 else { return }
            screen.size.width = fold.minX
            pad = CGRect(x: fold.maxX, y: 0, width: size.width - fold.maxX, height: size.height)
        }
    }
}

/// Everything the on-screen keyboard lacks, with the modifiers that the headset has room for in its toolbar.
private struct PhoneKeys: View {
    @Environment(Session.self) private var session

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { ForEach(ModifierKey.all) { ModifierToggle(modifier: $0) } }.padding(.top, 28)
            Text("Held for the next key, click or drag").font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            Keys()
        }
        .buttonStyle(.bordered)
    }
}

private struct ModifierToggle: View {
    let modifier: ModifierKey
    @Environment(Session.self) private var session

    var body: some View {
        Toggle(modifier.name, isOn: Binding { session.held.contains(modifier.value) } set: { on in
            if on { session.held.insert(modifier.value) } else { session.held.remove(modifier.value) }
        })
        .toggleStyle(.button)
    }
}

/// Sits on top of the on-screen keyboard, for the keys a terminal needs.
private struct KeyRow: View {
    @Environment(Session.self) private var session

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    Button("Esc") { session.tap(Key.escape) }
                    Button("Tab") { session.tap(Key.tab) }
                    ForEach(ModifierKey.all.prefix(3)) { ModifierToggle(modifier: $0) }
                    Button("Left", systemImage: "arrow.left") { session.tap(Key.left) }
                    Button("Down", systemImage: "arrow.down") { session.tap(Key.down) }
                    Button("Up", systemImage: "arrow.up") { session.tap(Key.up) }
                    Button("Right", systemImage: "arrow.right") { session.tap(Key.right) }
                }
            }
            .scrollIndicators(.hidden)
            Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { session.showsKeyboard = false }.labelStyle(.iconOnly)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }
}

/// Moves the computer's pointer from wherever it is, unlike a finger on the picture, which goes straight to a place.
private struct Trackpad: UIViewRepresentable {
    @Environment(Session.self) private var session
    func makeUIView(context: Context) -> TrackpadSurface { TrackpadSurface(session: session) }
    func updateUIView(_ view: TrackpadSurface, context: Context) {}
}

private final class TrackpadSurface: UIView {
    private let session: Session
    private var held = CGPoint.zero
    private let tick = UIImpactFeedbackGenerator(style: .medium)
    /// Says what this is until it's first touched.
    private let hint = UILabel()

    init(session: Session) {
        self.session = session
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        hint.text = "Drag to move the pointer\nTap to click\nTwo fingers to scroll or right-click\nHold, then drag, to drag"
        hint.font = .preferredFont(forTextStyle: .callout)
        hint.textColor = .secondaryLabel
        hint.textAlignment = .center
        hint.numberOfLines = 0
        addSubview(hint)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 24
        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityTraits = .allowsDirectInteraction

        let move = UIPanGestureRecognizer(target: self, action: #selector(moved))
        move.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
        scroll.minimumNumberOfTouches = 2
        let click = UITapGestureRecognizer(target: self, action: #selector(clicked))
        let secondary = UITapGestureRecognizer(target: self, action: #selector(rightClicked))
        secondary.numberOfTouchesRequired = 2
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragged))
        drag.minimumPressDuration = PinchPointer.hold
        [move, scroll, click, secondary, drag].forEach(addGestureRecognizer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        hint.frame = bounds.insetBy(dx: 24, dy: 24)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        UIView.animate(withDuration: 0.3) { self.hint.alpha = 0 }
    }

    /// Crossing the pad crosses about the whole picture, and quick movements go further.
    private func nudge(_ delta: CGPoint, speed: Double) {
        let reach = (session.viewed?.width ?? 0) / max(bounds.width, 1) * (0.8 + min(speed / 1000, 1.2))
        session.nudge(dx: delta.x * reach, dy: delta.y * reach)
    }

    @objc private func moved(_ gesture: UIPanGestureRecognizer) {
        let velocity = gesture.velocity(in: self)
        nudge(gesture.translation(in: self), speed: hypot(velocity.x, velocity.y))
        gesture.setTranslation(.zero, in: self)
    }
    @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        session.scroll(dx: -delta.x * 3, dy: delta.y * 3)
    }
    private func click(_ button: PointerButton) {
        session.nudge(dx: 0, dy: 0)
        session.button(button, down: true)
        session.button(button, down: false)
    }
    @objc private func clicked() { click(.left) }
    @objc private func rightClicked() { click(.right) }
    @objc private func dragged(_ gesture: UILongPressGestureRecognizer) {
        let place = gesture.location(in: self)
        switch gesture.state {
        case .began:
            tick.impactOccurred()
            session.nudge(dx: 0, dy: 0)
            session.button(.left, down: true)
        case .changed: nudge(CGPoint(x: place.x - held.x, y: place.y - held.y), speed: 200)
        case .ended, .cancelled, .failed: session.button(.left, down: false)
        default: break
        }
        held = place
    }
}
#endif
