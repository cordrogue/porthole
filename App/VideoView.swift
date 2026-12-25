import PortholeKit
import SwiftUI
import UIKit

/// Shows part of the video and turns hands, pointers and keyboards into input for the computer.
struct VideoView: UIViewRepresentable {
    let region: Region
    let name: String
    var showsKeyboard = false
    /// Makes the picture as wide as the view, showing the part being used if it is then too tall.
    var fillsWidth = false
    @Environment(Session.self) private var session

    func makeUIView(context: Context) -> VideoSurface { VideoSurface(session: session) }
    func updateUIView(_ view: VideoSurface, context: Context) {
        view.region = region
        view.accessibilityLabel = name
        view.showsKeyboard = showsKeyboard
        view.fillsWidth = fillsWidth
    }
    static func dismantleUIView(_ view: VideoSurface, coordinator: ()) { view.finish() }
}

final class VideoSurface: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    private let session: Session
    private let video = VideoLayerView()
    private let renderer: Renderer
    private let keyboard: KeyboardField
    private var pinch = PinchPointer()
    private var finger: UITouch?
    private var pointerButton: PointerButton?
    private var coast: CADisplayLink?
    private var speed = CGVector.zero
    private var lastScroll = 0.0
    private var hold: Task<Void, Never>?
    private let ring = CAShapeLayer()

    private var viewport = Viewport()

    var region: Region { didSet { if region != oldValue { viewport.reset(); arrange() } } }
    var fillsWidth = false {
        didSet {
            guard fillsWidth != oldValue else { return }
            if fillsWidth { show(session.pointer) } else { setNeedsLayout() }
        }
    }
    var showsKeyboard = false {
        didSet {
            guard showsKeyboard != oldValue else { return }
            _ = showsKeyboard ? keyboard.becomeFirstResponder() : becomeFirstResponder()
        }
    }

    init(session: Session) {
        self.session = session
        renderer = Renderer(layer: video.metal)
        keyboard = KeyboardField(session: session)
        region = Region(x: 0, y: 0, width: 0, height: 0)
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = [.image, .allowsDirectInteraction]
        addSubview(video)
        addSubview(keyboard)
        ring.fillColor = nil
        ring.strokeColor = UIColor.white.cgColor
        ring.lineWidth = 3
        ring.opacity = 0
        ring.path = UIBezierPath(ovalIn: CGRect(x: -18, y: -18, width: 36, height: 36)).cgPath
        layer.addSublayer(ring)

        // A trackpad or mouse connected to the headset.
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        // The computer draws its own pointer.
        addInteraction(UIPointerInteraction(delegate: self))
        #if os(iOS)
        // Two fingers zoom and move the picture. One finger works the computer.
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(spread)))
        session.onNudge = { [weak self] in self?.show($0) }
        #endif
        session.picture.add(renderer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func finish() {
        coast?.invalidate()
        hold?.cancel()
        session.picture.remove(renderer)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

    // MARK: Layout

    private var least: Double { fillsWidth ? Viewport.filling(region, viewWidth: bounds.width, viewHeight: bounds.height) : 1 }
    private var placement: Placement {
        Placement(region: viewport.visible(region, viewWidth: bounds.width, viewHeight: bounds.height, least: least), viewWidth: bounds.width, viewHeight: bounds.height)
    }

    /// Moves a zoomed-in picture so that this place can be seen.
    private func show(_ place: PortholeKit.Point) {
        viewport.reveal(place, in: region, viewWidth: bounds.width, viewHeight: bounds.height, least: least)
        arrange()
    }

    #if os(iOS)
    private var between = PortholeKit.Point(0, 0)
    @objc private func spread(_ gesture: UIPinchGestureRecognizer) {
        let middle = gesture.location(in: self), now = PortholeKit.Point(middle.x, middle.y)
        // Lifting one finger moves the middle to the other one, which isn't a movement.
        if gesture.state == .changed, gesture.numberOfTouches == 2 {
            viewport.pinch(by: gesture.scale, from: between, to: now, in: region, viewWidth: bounds.width, viewHeight: bounds.height, least: least)
            arrange()
        }
        gesture.scale = 1
        between = now
    }
    private let tick = UIImpactFeedbackGenerator(style: .medium)
    /// Screen pixels for each point.
    private var sharpness: Double { traitCollection.displayScale }
    #else
    private let sharpness = 2.0
    #endif

    override func layoutSubviews() {
        super.layoutSubviews()
        arrange()
    }

    private func arrange() {
        let placement = placement, place = placement.picture, shown = placement.region
        guard place.width > 0, place.height > 0 else { return }
        video.frame = CGRect(x: place.x, y: place.y, width: place.width, height: place.height)
        // One drawn pixel for each video pixel, or fewer if the window is too small to show them all.
        // Making more here would only blur the picture twice, since the system scales it into the room anyway.
        let scale = min(placement.scale * sharpness, 1)
        let size = CGSize(width: max((shown.width * scale).rounded(), 1), height: max((shown.height * scale).rounded(), 1))
        if video.metal.drawableSize != size {
            video.metal.drawableSize = size
            renderer.redraw()
        }
        renderer.crop(to: shown)
    }

    // MARK: Hands

    private func place(_ touch: UITouch) -> PortholeKit.Point {
        let point = touch.location(in: self)
        return Point(point.x, point.y)
    }

    private func perform(_ actions: [PointerAction]) {
        for action in actions {
            switch action {
            case .move(let point): session.point(placement.video(point))
            case .button(let button, let down): session.button(button, down: down)
            case .scroll(let dx, let dy): scroll(dx: dx, dy: dy)
            }
        }
    }

    /// The content follows the hand: 40 points of movement make one notch of a mouse wheel.
    private func scroll(dx: Double, dy: Double) { session.scroll(dx: -dx * 3, dy: dy * 3) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopCoasting()
        if !showsKeyboard { becomeFirstResponder() }
        guard finger == nil, let touch = touches.first else { return }
        finger = touch
        if touch.type == .indirectPointer {
            let button: PointerButton = event?.buttonMask.contains(.secondary) == true ? .right : .left
            pointerButton = button
            session.point(placement.video(place(touch)))
            session.button(button, down: true)
            return
        }
        // With Super held, a pinch should grab the window at once, as Hyprland expects.
        pinch.alwaysDrags = !session.held.isEmpty
        perform(pinch.began(place(touch), at: touch.timestamp))
        hold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PinchPointer.hold))
            guard let self, !Task.isCancelled, pinch.isWaiting, let finger else { return }
            showRing(at: finger.location(in: self))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = finger, touches.contains(touch) else { return }
        if pointerButton != nil { return session.point(placement.video(place(touch))) }
        for part in event?.coalescedTouches(for: touch) ?? [touch] {
            let actions = pinch.moved(place(part), at: part.timestamp)
            if case .scroll(let dx, let dy)? = actions.first {
                let elapsed = max(part.timestamp - lastScroll, 0.001)
                lastScroll = part.timestamp
                if elapsed < 0.1 { speed = CGVector(dx: speed.dx * 0.6 + dx / elapsed * 0.4, dy: speed.dy * 0.6 + dy / elapsed * 0.4) }
            }
            perform(actions)
        }
        if !pinch.isWaiting { hideRing() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = finger, touches.contains(touch) else { return }
        release()
        if let button = pointerButton {
            pointerButton = nil
            return session.button(button, down: false)
        }
        let coasts = pinch.isScrolling && touch.timestamp - lastScroll < 0.08 && hypot(speed.dx, speed.dy) > 120
        perform(pinch.ended(at: touch.timestamp))
        if coasts { startCoasting() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = finger, touches.contains(touch) else { return }
        release()
        if let button = pointerButton { pointerButton = nil; session.button(button, down: false) }
        perform(pinch.cancelled())
    }

    private func release() {
        finger = nil
        hold?.cancel()
        hideRing()
    }

    /// A ring means the pinch has been held long enough to drag or right-click.
    private func showRing(at point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.position = point
        CATransaction.commit()
        ring.opacity = 0.9
        #if os(iOS)
        tick.impactOccurred()
        #endif
    }
    private func hideRing() { ring.opacity = 0 }

    // Scrolling carries on after a flick and slows down, as it does everywhere else on the headset.
    private func startCoasting() {
        let link = CADisplayLink(target: self, selector: #selector(coasted))
        link.add(to: .main, forMode: .common)
        coast = link
    }
    @objc private func coasted(_ link: CADisplayLink) {
        let step = link.targetTimestamp - link.timestamp
        scroll(dx: speed.dx * step, dy: speed.dy * step)
        let slowing = pow(0.05, step)
        speed = CGVector(dx: speed.dx * slowing, dy: speed.dy * slowing)
        if hypot(speed.dx, speed.dy) < 25 { stopCoasting() }
    }
    private func stopCoasting() {
        coast?.invalidate()
        coast = nil
        speed = .zero
    }

    // MARK: Trackpad and mouse

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed, finger == nil else { return }
        let point = gesture.location(in: self)
        session.point(placement.video(Point(point.x, point.y)))
    }

    @objc private func wheeled(_ gesture: UIPanGestureRecognizer) {
        let moved = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        scroll(dx: moved.x, dy: moved.y)
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !session.press(presses, down: true) { super.pressesBegan(presses, with: event) } }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !session.press(presses, down: false) { super.pressesEnded(presses, with: event) } }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { _ = session.press(presses, down: false) }
}

private final class VideoLayerView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metal: CAMetalLayer { layer as! CAMetalLayer }
    override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
    required init?(coder: NSCoder) { fatalError() }
}

/// An invisible text field. While it has focus, the system shows its keyboard.
private final class KeyboardField: UIView, UIKeyInput {
    private let session: Session
    init(session: Session) { self.session = session; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool {
        let gone = super.resignFirstResponder()
        if gone { session.showsKeyboard = false }
        return gone
    }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    func insertText(_ text: String) { session.type(text) }
    func deleteBackward() { session.tap(Key.backspace) }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !session.press(presses, down: true) { super.pressesBegan(presses, with: event) } }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { if !session.press(presses, down: false) { super.pressesEnded(presses, with: event) } }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { _ = session.press(presses, down: false) }
}

private extension Session {
    /// Passes on hardware keys. Returns false if none of these presses came from a keyboard.
    func press(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var used = false
        for press in presses {
            guard let pressed = press.key, let code = Key.virtual(usage: pressed.keyCode.rawValue) else { continue }
            var modifiers: Modifiers = []
            if pressed.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if pressed.modifierFlags.contains(.control) { modifiers.insert(.control) }
            if pressed.modifierFlags.contains(.alternate) { modifiers.insert(.alt) }
            if pressed.modifierFlags.contains(.command) { modifiers.insert(.super) }
            key(code, down: down, modifiers: modifiers)
            used = true
        }
        return used
    }
}
