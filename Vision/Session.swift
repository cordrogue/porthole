import Observation
import PortholeKit
import SwiftUI

/// What the person chose in Settings.
struct Preferences: Codable, Equatable {
    enum Size: String, Codable, CaseIterable, Identifiable {
        case hd, qhd, uhd, fiveK, wide
        var id: Self { self }
        var name: String {
            switch self {
            case .hd: "1080p"
            case .qhd: "1440p"
            case .uhd: "4K"
            case .fiveK: "5K"
            case .wide: "Ultrawide"
            }
        }
        /// Pixels, and how many of them make up one of Hyprland's layout units.
        var screen: (width: Int, height: Int, scale: Double) {
            switch self {
            case .hd: (1920, 1080, 1)
            case .qhd: (2560, 1440, 1)
            case .uhd: (3840, 2160, 2)
            case .fiveK: (5120, 2880, 2)
            case .wide: (5120, 1440, 1)
            }
        }
    }
    var size = Size.uhd
    var fps = 60
    var sharpText = true
    /// Nil follows the size and frame rate.
    var megabits: Int?
    /// Leaves room under the desktop for windows of their own.
    var separateWindows = true
    var takeOver = true

    /// Rows are even, as video needs, and stay within what the decoder keeps up with.
    var room: Int { separateWindows ? min(size.screen.height * 2 / 3, 4096 - size.screen.height) & ~1 : 0 }

    func stream(helper: Bool) -> StreamSettings {
        var out = StreamSettings()
        out.width = size.screen.width
        out.height = size.screen.height + (helper ? room : 0)
        out.fps = fps
        out.sharpText = sharpText
        out.megabits = megabits ?? StreamSettings.suggestedMegabits(width: out.width, height: size.screen.height, fps: fps, sharpText: sharpText)
        return out
    }

    var request: ScreenRequest {
        ScreenRequest(width: size.screen.width, height: size.screen.height, room: room, fps: fps, scale: size.screen.scale, takeOver: takeOver)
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
    /// True through a short drop as well, so the windows stay where they are while it reconnects.
    var showsDesktop: Bool { phase == .live || phase != .idle && retries > 0 && scene != nil }
    private(set) var host: Host?
    private(set) var scene: RemoteScene?
    private(set) var statistics = Statistics()
    private(set) var struggling = false
    /// The computer is sending a black picture, which it does when it has turned its screens off.
    private(set) var isAsleep = false
    /// Something to tell the person. It clears itself.
    private(set) var notice: String?
    var held: Modifiers = []
    var showsKeyboard = false

    var hosts: [Host] { didSet { store(hosts, "hosts") } }
    var preferences: Preferences { didSet { store(preferences, "preferences") } }

    let journal = Journal()
    let picture = Picture()
    let voice = Voice()

    @ObservationIgnored private var stream: PortholeKit.Stream?
    @ObservationIgnored private var link: HelperLink?
    @ObservationIgnored private var settings = StreamSettings()
    /// Changes with every connection, so late news from an old one is ignored.
    @ObservationIgnored private var attempt = 0
    private var retries = 0
    @ObservationIgnored private var resumes: Host?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var heldButtons: [PointerButton: Modifiers] = [:]
    /// How much input went out since the last note about it. Only counts, and never of keys.
    @ObservationIgnored private var sent = (moves: 0, clicks: 0, scrolls: 0)
    @ObservationIgnored private var pointer = PortholeKit.Point(0, 0)

    init() {
        hosts = Self.stored("hosts") ?? []
        preferences = Self.stored("preferences") ?? Preferences()
        let journal = journal
        PortholeKit.Stream.setLog { line in Task { @MainActor in journal.note(line) } }
        journal.onLine = { [weak self] line in self?.link?.send(.log(line)) }
        voice.onText = { [weak self] in self?.type($0) }
        voice.onProblem = { [weak self] in self?.show($0) }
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

    /// Pairs with a computer and adds it to the list. `showPIN` gets the digits to type there.
    func pair(address: String, showPIN: (String) -> Void) async throws {
        let identity = try Identity.stored()
        let (host, info) = try await HostClient.find(address: address, identity: identity)
        journal.note("pairing on port \(host.port)")
        let pin = Pairing.makePIN()
        showPIN(pin)
        let paired = try await Pairing(HostClient(host: host, identity: identity)).run(pin: pin, info: info)
        hosts.removeAll { $0.address == paired.address }
        hosts.append(paired)
        journal.note("paired")
    }

    // MARK: Connecting

    func connect(_ host: Host) {
        retries = 0
        begin(host)
    }

    private func begin(_ host: Host) {
        work?.cancel()
        attempt += 1
        let mine = attempt
        self.host = host
        phase = .connecting("Finding \(host.name)")
        work = Task {
            do {
                await close(keepingWindows: retries > 0)
                try await open(host, mine)
            } catch {
                guard mine == attempt, !Task.isCancelled else { return }
                await lost(error.localizedDescription)
            }
        }
    }

    private func open(_ host: Host, _ mine: Int) async throws {
        let client = HostClient(host: host, identity: try Identity.stored())
        let before = try await client.info()
        guard before.paired else { throw LinkError.failed("\(host.name) no longer recognizes this headset. Remove it and pair again.") }
        settings = preferences.stream(helper: host.helperPort != nil)

        if host.helperPort != nil {
            phase = .connecting("Preparing the screen")
            let link = try HelperLink(host: host, identity: client.identity)
            self.link = link
            try await link.open()
            link.send(.screen(preferences.request))
            try await ready(link, mine)
        } else {
            let whole = Region(x: 0, y: 0, width: Double(settings.width), height: Double(settings.height))
            scene = RemoteScene(desktop: whole, width: settings.width, height: settings.height, windows: [])
        }
        try Task.checkCancellation()

        phase = .connecting("Starting the stream")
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
            journal.note("streaming")
            phase = .live
            retries = 0
            measure(mine)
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
        guard let host, phase != .idle else { return }
        let wasLive = phase == .live || retries > 0
        guard wasLive, retries < 4 else { return await end(why) }
        retries += 1
        attempt += 1
        let mine = attempt
        phase = .connecting("Reconnecting to \(host.name)")
        await close(keepingWindows: true)
        try? await Task.sleep(for: .seconds(Double(retries)))
        if mine == attempt { begin(host) }
    }

    private func end(_ why: String?) async {
        attempt += 1
        phase = .idle
        retries = 0
        host = nil
        if let why { show(why) }
        await close()
    }

    private func close(keepingWindows: Bool = false) async {
        noteInput()
        voice.stop()
        (held, heldButtons, showsKeyboard, struggling, isAsleep) = ([], [:], false, false, false)
        if !keepingWindows { scene = nil }
        let (oldStream, oldLink) = (stream, link)
        (stream, link) = (nil, nil)
        await oldStream?.stop()
        oldLink?.close()
        picture.clear()
    }

    func disconnect() {
        work?.cancel()
        guard let host else { return }
        journal.note("disconnect")
        Task {
            await end(nil)
            // Closes the session there too, so the next one can choose a new size.
            if let identity = try? Identity.stored() {
                let client = HostClient(host: host, identity: identity)
                if let info = try? await client.info() { try? await client.quit(info) }
            }
        }
    }

    /// The system stops the network when the headset comes off, so leave cleanly and come back later.
    func sleep() {
        guard let host, phase != .idle else { return }
        resumes = host
        work?.cancel()
        Task { await end(nil) }
    }

    func wake() {
        guard let host = resumes else { return }
        resumes = nil
        connect(host)
    }

    private func measure(_ mine: Int) {
        Task {
            var bytes: UInt32 = 0, lost: UInt32 = 0, tick = 0
            while mine == attempt, let stream {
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

    var hasHelper: Bool { link != nil }
    var canPopOut: Bool { hasHelper && preferences.separateWindows }
    /// Video pixels for each point of a popped-out window, which keeps text the size Linux meant it to be.
    var density: Double { max(preferences.size.screen.scale, 1) }

    func window(_ id: String) -> RemoteWindow? { scene?.windows.first { $0.id == id } }

    /// Gives a window its own place in the video at this size in points. Again to resize it.
    func popOut(_ id: String, width: Double, height: Double) {
        link?.send(.popOut(window: id, width: Int(width * density) & ~1, height: Int(height * density) & ~1))
    }
    func popIn(_ id: String) { link?.send(.popIn(window: id)) }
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
        guard let stream else { return }
        sent.moves += 1
        pointer = place
        stream.point(x: place.x, y: place.y, width: settings.width, height: settings.height)
    }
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
