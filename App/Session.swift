import Observation
import PortholeKit
import SwiftUI

/// What the person chose in Settings.
struct Preferences: Codable, Equatable {
    enum Size: String, Codable, CaseIterable, Identifiable {
        case fit, hd, qhd, uhd, fiveK, wide
        var id: Self { self }
        var name: String {
            switch self {
            case .fit: "Fit this iPhone"
            case .hd: "1080p"
            case .qhd: "1440p"
            case .uhd: "4K"
            case .fiveK: "5K"
            case .wide: "Ultrawide"
            }
        }
        /// Nil for the one that follows the size of this device's screen.
        var screen: ScreenSize? {
            switch self {
            case .fit: nil
            case .hd: ScreenSize(1920, 1080, 1)
            case .qhd: ScreenSize(2560, 1440, 1)
            case .uhd: ScreenSize(3840, 2160, 2)
            case .fiveK: ScreenSize(5120, 2880, 2)
            case .wide: ScreenSize(5120, 1440, 1)
            }
        }
        #if os(visionOS)
        /// A window in a room has no size of its own to follow.
        static let choices = allCases.filter { $0 != .fit }
        static let usual = Self.uhd
        #else
        static let choices = allCases
        static let usual = Self.fit
        #endif
    }
    var size = Size.usual
    var fps = 60
    var sharpText = true
    /// Nil follows the size and frame rate.
    var megabits: Int?
    /// Leaves room under the desktop for windows of their own.
    var separateWindows = true
    var takeOver = true

    func stream(_ screen: ScreenSize, helper: Bool) -> StreamSettings {
        var out = StreamSettings()
        out.width = screen.width
        out.height = screen.height + (helper && separateWindows ? screen.room : 0)
        out.fps = fps
        out.sharpText = sharpText
        out.megabits = megabits ?? StreamSettings.suggestedMegabits(width: out.width, height: screen.height, fps: fps, sharpText: sharpText)
        return out
    }

    func request(_ screen: ScreenSize) -> ScreenRequest {
        ScreenRequest(width: screen.width, height: screen.height, room: separateWindows ? screen.room : 0, fps: fps, scale: screen.scale, takeOver: takeOver)
    }
}

struct Statistics: Equatable {
    var fps = 0, megabits = 0.0, roundTrip = 0.0, host = 0.0, receive = 0.0, decode = 0.0, lost = 0
    /// Everything between the computer drawing a frame and it being ready to show here.
    var total: Double { roundTrip / 2 + host + receive + decode }
}

/// The app's one connection, and everything the windows show about it.
@MainActor @Observable
final class Session {
    enum Phase: Equatable { case idle, connecting(String), live }

    private(set) var phase = Phase.idle
    #if os(visionOS)
    /// True through a short drop as well, so the windows stay where they are while it reconnects.
    var showsDesktop: Bool { phase == .live || phase != .idle && retries > 0 && scene != nil }
    #else
    /// From the start, because the desktop's place on this screen decides how big to make it.
    var showsDesktop: Bool { phase != .idle }
    #endif
    private var computer: Computer?
    var host: Host? { computer?.host }
    private(set) var scene: RemoteScene?
    private(set) var statistics = Statistics()
    private(set) var struggling = false
    /// The computer is sending a black picture, which it does when it has turned its screens off.
    private(set) var isAsleep = false
    /// Something to tell the person. It clears itself.
    private(set) var notice: String?
    var held: Modifiers = []
    var showsKeyboard = false

    /// The same on all of the person's devices. See `Keyring`.
    private(set) var computers: [Computer] = []
    var preferences: Preferences { didSet { store(preferences, "preferences") } }

    let access = Access()
    private var limit = SessionLimit()
    private var warned = false
    let journal = Journal()
    let picture = Picture()
    let voice = Voice()

    @ObservationIgnored private var stream: PortholeKit.Stream?
    /// Observed, because the toolbar offers more once the helper answers.
    private var link: HelperLink?
    @ObservationIgnored private var settings = StreamSettings()
    @ObservationIgnored private let keyring: Keyring
    /// The virtual screen in use, or being asked for.
    @ObservationIgnored private var screen = ScreenSize(3840, 2160, 2)
    /// What would fill the place the desktop has on this device, once that is known.
    @ObservationIgnored private var fitting: ScreenSize?
    @ObservationIgnored private var refit: Task<Void, Never>?
    /// True while the same session starts again in a new shape.
    private var isRefitting = false
    /// Changes with every connection, so late news from an old one is ignored.
    @ObservationIgnored private var attempt = 0
    private var retries = 0
    @ObservationIgnored private var resumes: (computer: Computer, since: Date)?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var heldButtons: [PointerButton: Modifiers] = [:]
    /// How much input went out since the last note about it. Only counts, and never of keys.
    @ObservationIgnored private var sent = (moves: 0, clicks: 0, scrolls: 0)
    @ObservationIgnored private(set) var pointer = PortholeKit.Point(0, 0)

    init() {
        // Tests name a keyring of their own.
        keyring = UserDefaults.standard.string(forKey: "keyring").map(Keyring.init) ?? Keyring()
        preferences = Self.stored("preferences") ?? Preferences()
        let journal = journal
        PortholeKit.Stream.setLog { line in Task { @MainActor in journal.note(line) } }
        journal.onLine = { [weak self] line in self?.link?.send(.log(line)) }
        voice.onText = { [weak self] in self?.type($0) }
        voice.onProblem = { [weak self] in self?.show($0) }
        adoptOldList()
        reload()
    }

    private static func stored<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func store(_ value: some Encodable, _ key: String) { UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key) }

    func show(_ text: String) {
        journal.note("shown: \(text)")
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if notice == text { notice = nil }
        }
    }

    // MARK: Computers

    /// Reads the list again. Computers paired or removed on another device arrive without notice.
    func reload() {
        do {
            let new = Self.usesSample ? [Self.sample] : try keyring.all()
            if new != computers { computers = new }
        } catch { journal.note("computers: \(error)") }
    }

    func remove(_ computer: Computer) {
        do { try keyring.remove(computer.id) } catch { show("Couldn't remove \(computer.host.name).") }
        reload()
    }

    /// Versions before 0.2 kept the list on the device alone.
    private func adoptOldList() {
        guard let old: [Host] = Self.stored("hosts") else { return }
        do {
            let identity = try Identity.stored()
            for host in old { try keyring.save(Computer(host: host, identity: identity)) }
            UserDefaults.standard.removeObject(forKey: "hosts")
        } catch { journal.note("old list: \(error)") }
    }

    /// Pairs with a computer and adds it to the list. `showPIN` gets the digits to type there.
    func pair(address: String, showPIN: (String) -> Void) async throws {
        let identity = try Identity.stored()
        let (host, info) = try await HostClient.find(address: address, identity: identity)
        journal.note("pairing on port \(host.port)")
        let pin = Pairing.makePIN()
        showPIN(pin)
        let paired = try await Pairing(HostClient(host: host, identity: identity)).run(pin: pin, info: info)
        try keyring.save(Computer(host: paired, identity: identity))
        for old in computers where old.host.address == paired.address && old.id != paired.id { try keyring.remove(old.id) }
        reload()
        journal.note("paired")
    }

    // MARK: Connecting

    func connect(_ computer: Computer) {
        limit = SessionLimit()
        warned = false
        resumes = nil
        resumeSession(computer)
    }

    private func resumeSession(_ computer: Computer) {
        (retries, isRefitting) = (0, false)
        begin(computer)
    }

    private func begin(_ computer: Computer) {
        work?.cancel()
        attempt += 1
        let mine = attempt
        self.computer = computer
        phase = .connecting(isRefitting ? "Fitting the screen" : "Finding \(computer.host.name)")
        work = Task {
            do {
                await close(keepingWindows: retries > 0 || isRefitting)
                try await open(computer, mine)
            } catch {
                guard mine == attempt, !Task.isCancelled else { return }
                await lost(error.localizedDescription)
            }
        }
    }

    private func open(_ computer: Computer, _ mine: Int) async throws {
        let host = computer.host
        let client = HostClient(host: host, identity: computer.identity)
        if !isSample {
            let before = try await client.info()
            guard before.paired else { throw LinkError.failed("\(host.name) no longer recognizes Porthole. Remove it and pair again.") }
        }
        try Task.checkCancellation()
        // The desktop's place is known as soon as it has been laid out, a moment after connecting begins.
        for _ in 0..<20 where preferences.size == .fit && fitting == nil { try await Task.sleep(for: .milliseconds(50)) }
        screen = preferences.size.screen ?? fitting ?? ScreenSize(1920, 1080, 1)
        settings = preferences.stream(screen, helper: host.helperPort != nil)

        if isSample {
            settings.height = screen.height + screen.room
            return try await openSample(mine)
        }

        if host.helperPort != nil {
            if !isRefitting { phase = .connecting("Preparing the screen") }
            let link = try HelperLink(host: host, identity: client.identity)
            self.link = link
            try await link.open()
            link.send(.screen(preferences.request(screen)))
            try await ready(link, mine)
            // Another device's session, or this one's in its old shape. A plain Sunshine might be running a game, so it keeps its own.
            let now = try await client.info()
            if now.busy { try? await client.quit(now) }
        } else {
            let whole = Region(x: 0, y: 0, width: Double(settings.width), height: Double(settings.height))
            scene = RemoteScene(desktop: whole, width: settings.width, height: settings.height, windows: [])
        }
        try Task.checkCancellation()

        if !isRefitting { phase = .connecting("Starting the stream") }
        let stream = PortholeKit.Stream(onFrame: { [picture] in picture.show($0) }, onEvent: { [weak self] event in
            Task { @MainActor in self?.heard(event, mine) }
        })
        self.stream = stream
        let key = StreamKey()
        let address = try await client.launch(try await client.info(), settings, key: key)
        // The computer tests its encoder during launch, so what it can do is only certain now.
        await stream.start(client: client, info: try await client.info(), settings: settings, key: key, session: address)
    }

    /// Waits for the virtual screen, then keeps listening for as long as the link lasts.
    private func ready(_ link: HelperLink, _ mine: Int) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            var waiting: CheckedContinuation<Void, Error>? = done
            func finish(_ result: Result<Void, Error>) { waiting?.resume(with: result); waiting = nil }
            Task {
                try? await Task.sleep(for: .seconds(12))
                finish(.failure(LinkError.timedOut))
            }
            Task {
                do {
                    for try await event in link.events {
                        guard mine == attempt else { break }
                        switch event {
                        case .ready: finish(.success(()))
                        case .scene(let new): scene = new
                        case .problem(let text): waiting == nil ? show(text) : finish(.failure(LinkError.failed(text)))
                        case .moved:
                            // Reconnecting would only take it back.
                            journal.note("moved")
                            finish(.failure(CancellationError()))
                            await end("\(host?.name ?? "The computer") is open on another device now.")
                        }
                    }
                    finish(.failure(CancellationError()))
                } catch { finish(.failure(error)) }
                // Without this link the windows can't be followed, so start over.
                if mine == attempt, phase == .live { await lost("The connection to \(host?.name ?? "the computer") dropped.") }
            }
        }
    }

    private func heard(_ event: StreamEvent, _ mine: Int) {
        guard mine == attempt else { return }
        switch event {
        case .stage(let name): journal.note("stage \(name)")
        case .started:
            let app = Bundle.main.infoDictionary
            journal.note("streaming, Porthole \(app?["CFBundleShortVersionString"] ?? "") (\(app?["CFBundleVersion"] ?? ""))")
            phase = .live
            limit.started()
            if isSample {
                show("Sample workspace · Choose Windows to pop out the terminal.")
            } else if !access.unlimited && retries == 0 && !isRefitting {
                show("Free session · One hour")
            }
            (retries, isRefitting) = (0, false)
            measure(mine)
            fitAgain()
        case .failed(let why): Task { if mine == attempt { await lost(why) } }
        case .ended(let clean): Task { await ended(clean, mine) }
        case .struggling(let now): struggling = now
        }
    }

    /// A computer that is restarting also says goodbye properly, but its helper goes away with it.
    /// Only when the helper stays did somebody end the session on purpose.
    private func ended(_ clean: Bool, _ mine: Int) async {
        if clean, link != nil { try? await Task.sleep(for: .seconds(1)) }
        guard mine == attempt else { return } // The helper's link dropped too, and that is being dealt with.
        clean ? await end("\(host?.name ?? "The computer") ended the session.") : await lost("The connection dropped.")
    }

    /// Tries again a few times before giving up, since most drops are brief.
    private func lost(_ why: String) async {
        journal.note("lost: \(why)")
        guard let computer, phase != .idle else { return }
        let wasLive = phase == .live || retries > 0 || isRefitting
        guard wasLive, retries < 4 else { return await end(why) }
        retries += 1
        attempt += 1
        let mine = attempt
        phase = .connecting("Reconnecting to \(computer.host.name)")
        await close(keepingWindows: true)
        try? await Task.sleep(for: .seconds(Double(retries)))
        if mine == attempt { begin(computer) }
    }

    private func end(_ why: String?) async {
        attempt += 1
        phase = .idle
        (retries, isRefitting) = (0, false)
        computer = nil
        if let why { show(why) }
        await close()
    }

    private func close(keepingWindows: Bool = false) async {
        noteInput()
        voice.stop()
        (held, heldButtons, showsKeyboard, struggling, isAsleep) = ([], [:], false, false, false)
        if !keepingWindows { (scene, alone) = (nil, nil) }
        let (oldStream, oldLink) = (stream, link)
        (stream, link) = (nil, nil)
        await oldStream?.stop()
        oldLink?.close()
        picture.clear()
    }

    func disconnect() {
        work?.cancel()
        guard let computer else { return }
        journal.note("disconnect")
        Task {
            await end(nil)
            guard computer.host != Self.sample.host else { return }
            // Closes the session there too, so the next one can choose a new size.
            let client = HostClient(host: computer.host, identity: computer.identity)
            if let info = try? await client.info() { try? await client.quit(info) }
        }
    }

    /// The system stops the network when the headset comes off or the phone locks, so leave cleanly and come back later.
    func sleep() {
        guard let computer, phase != .idle else { return }
        resumes = (computer, .now)
        work?.cancel()
        Task { await end(nil) }
    }

    func wake() {
        reload()
        guard let (computer, since) = resumes else { return }
        resumes = nil
        #if os(iOS)
        // Looking at the phone much later shouldn't take the desktop away from the headset.
        guard since.timeIntervalSinceNow > -120 else { return }
        #endif
        resumeSession(computer)
    }

    // MARK: Fitting this device

    /// The place the desktop has on this device, which changes as the phone turns, folds and unfolds.
    func fit(width: Double, height: Double, pixelsPerPoint: Double) {
        guard width > 0, height > 0 else { return }
        fitting = .fitting(width: width, height: height, pixelsPerPoint: pixelsPerPoint)
        fitAgain()
    }

    /// Starts the session again in the new shape, once the phone has settled into it.
    private func fitAgain() {
        refit?.cancel()
        guard phase == .live, preferences.size == .fit, let fitting, fitting != screen else { return }
        refit = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, phase == .live, let computer else { return }
            journal.note("fitting \(fitting.width)x\(fitting.height)")
            isRefitting = true
            begin(computer)
        }
    }

    private func measure(_ mine: Int) {
        Task {
            var bytes: UInt32 = 0, lost: UInt32 = 0, tick = 0
            while mine == attempt, let stream {
                if let remaining = limit.remaining(unlimited: access.unlimited, sample: isSample) {
                    if remaining == .zero {
                        await end("Your free hour ended. Start another session or choose Unlimited.")
                        return
                    }
                    if remaining <= .seconds(300), !warned {
                        warned = true
                        show("Less than five minutes left in this free session. Save your work.")
                    }
                }
                let network = stream.network(), sample = picture.sample()
                func average(_ value: (PortholeKit.Frame) -> Double) -> Double { sample.isEmpty ? 0 : sample.map(value).reduce(0, +) / Double(sample.count) }
                statistics = Statistics(fps: sample.count, megabits: Double(network.bytes &- bytes) * 8 / 1_000_000, roundTrip: network.roundTrip,
                                        host: average(\.hostTime), receive: average(\.receiveTime), decode: average(\.decodeTime), lost: Int(network.lost &- lost))
                (bytes, lost) = (network.bytes, network.lost)
                let brightness = picture.brightness()
                if isAsleep != (brightness == 0) { isAsleep.toggle() }
                tick += 1
                if tick == 3 || tick % 10 == 0 {
                    noteInput()
                    let s = statistics
                    journal.note(String(format: "%d fps %.1f Mbps rtt %.0f host %.1f receive %.1f decode %.1f lost %d brightness %d", s.fps, s.megabits, s.roundTrip, s.host, s.receive, s.decode, s.lost, brightness ?? -1))
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    var codec: String { stream?.decoder.summary ?? "" }

    // MARK: Windows

    var hasHelper: Bool { link != nil || isSample }
    var canPopOut: Bool { isSample || (hasHelper && preferences.separateWindows) }
    /// Video pixels for each point of a popped-out window, which keeps text the size Linux meant it to be.
    var density: Double { max(screen.scale, 1) }

    /// The one window shown in place of the desktop, on a device with room for only one.
    var alone: String? { didSet { if let oldValue, oldValue != alone { popIn(oldValue) } } }
    /// What this device is showing: that window once it has its own place in the video, and until then the desktop.
    var viewed: Region? {
        if let alone, let window = window(alone), window.out, !window.region.isEmpty { return window.region }
        return scene?.desktop
    }

    func window(_ id: String) -> RemoteWindow? { scene?.windows.first { $0.id == id } }

    /// Gives a window its own place in the video at this size in points. Again to resize it.
    func popOut(_ id: String, width: Double, height: Double) {
        if isSample { return moveSample(out: true, width: width * density, height: height * density) }
        link?.send(.popOut(window: id, width: Int(width * density) & ~1, height: Int(height * density) & ~1))
    }
    func popIn(_ id: String) {
        if isSample { return moveSample(out: false) }
        link?.send(.popIn(window: id))
    }
    func focus(_ id: String) { link?.send(.focus(window: id)) }
    func closeWindow(_ id: String) { link?.send(.close(window: id)) }

    /// Makes the headset's microphone one of the computer's own.
    func sendMicrophone() {
        guard let link else { return }
        Task {
            do {
                try await voice.startSending { link.send(sound: $0) }
                link.send(.microphone(true))
            } catch is CancellationError {
            } catch { show(error.localizedDescription) }
        }
    }
    func stopMicrophone() {
        voice.stopSending()
        link?.send(.microphone(false))
    }

    // MARK: Input

    private func noteInput() {
        guard sent != (0, 0, 0) else { return }
        let desktop = scene?.desktop
        let x = pointer.x / max(desktop?.width ?? 1, 1) * 100, y = pointer.y / max(desktop?.height ?? 1, 1) * 100
        journal.note(String(format: "sent %d moves, %d clicks, %d scrolls, pointer at %.0f%% %.0f%%", sent.moves, sent.clicks, sent.scrolls, x, y))
        sent = (0, 0, 0)
    }

    func point(_ place: PortholeKit.Point) {
        sent.moves += 1
        pointer = place
        stream?.point(x: place.x, y: place.y, width: settings.width, height: settings.height)
    }
    /// Moves the pointer from where it is, as a trackpad does.
    func nudge(dx: Double, dy: Double) {
        guard let area = viewed else { return }
        var from = pointer
        if from.x < area.x || from.y < area.y || from.x > area.x + area.width || from.y > area.y + area.height {
            from = Point(area.x + area.width / 2, area.y + area.height / 2)
        }
        point(Point(min(max(from.x + dx, area.x), area.x + area.width - 1), min(max(from.y + dy, area.y), area.y + area.height - 1)))
        onNudge?(pointer)
    }
    /// Lets a zoomed-in picture follow the pointer.
    @ObservationIgnored var onNudge: ((PortholeKit.Point) -> Void)?

    func scroll(dx: Double, dy: Double) {
        sent.scrolls += 1
        stream?.scroll(dx: dx, dy: dy)
    }

    func button(_ button: PointerButton, down: Bool) {
        if down {
            heldButtons[button] = held
            for key in held.keys { stream?.key(key, down: true, modifiers: held) }
            stream?.button(button, down: true)
            sent.clicks += 1
        } else {
            stream?.button(button, down: false)
            guard let used = heldButtons.removeValue(forKey: button), !used.isEmpty else { return }
            for key in used.keys.reversed() { stream?.key(key, down: false) }
            held = []
        }
    }

    /// A key from a hardware keyboard, passed on exactly as it's pressed.
    func key(_ key: UInt8, down: Bool, modifiers: Modifiers) { stream?.key(key, down: down, modifiers: modifiers) }

    /// Presses and releases one key along with whatever modifiers are switched on in the toolbar.
    func tap(_ key: UInt8, with extra: Modifiers = []) {
        let all = held.union(extra)
        for modifier in all.keys { stream?.key(modifier, down: true, modifiers: all) }
        stream?.key(key, down: true, modifiers: all)
        stream?.key(key, down: false, modifiers: all)
        for modifier in all.keys.reversed() { stream?.key(modifier, down: false) }
        held = []
    }

    /// Enters text. Single plain characters go as keys, which is quickest and works with shortcuts.
    func type(_ text: String) {
        if text.count == 1, let character = text.first, let stroke = Key.stroke(for: character) {
            tap(stroke.key, with: stroke.shift ? .shift : [])
        } else if let link {
            link.send(.text(text))
        } else {
            stream?.text(text)
        }
    }
}

// MARK: Sample

/// A local workspace available before pairing. Debug builds can also isolate it for UI tests.
extension Session {
    #if DEBUG
    static let usesSample = UserDefaults.standard.bool(forKey: "sample")
    #else
    static let usesSample = false
    #endif
    static let sample = Computer(host: Host(address: "sample.invalid", port: Host.portholePort, name: "Sample"), identity: try! Identity())
    var isSample: Bool { host == Self.sample.host }

    private func openSample(_ mine: Int) async throws {
        let whole = Region(x: 0, y: 0, width: Double(screen.width), height: Double(screen.height))
        scene = RemoteScene(desktop: whole, width: settings.width, height: settings.height, windows: [])
        moveSample(out: false)
        try await Task.sleep(for: .milliseconds(300)) // About as long as a real one takes to appear.
        guard mine == attempt else { return }
        journal.note("sample \(screen.width)x\(screen.height)")
        heard(.started, mine)
    }

    private func moveSample(out: Bool, width: Double = 800, height: Double = 400) {
        let room = Double(settings.height - screen.height)
        let place = out ? Region(x: 0, y: Double(screen.height), width: min(width, Double(screen.width)), height: min(height, room)) : Region(x: Double(screen.width) * 0.08, y: Double(screen.height) * 0.22, width: Double(screen.width) * 0.56, height: Double(screen.height) * 0.54)
        picture.show(.sample(width: settings.width, height: settings.height, desktop: screen.height, popped: out, region: place))
        scene?.windows = [RemoteWindow(id: "0x1", title: "Sample window", app: "sample", region: place, out: out, focused: true)]
    }
}
