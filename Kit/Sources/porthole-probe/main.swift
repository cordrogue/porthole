// A headless client for checking a computer from the Mac, with no headset involved.
//
//   porthole-probe info <address>
//   porthole-probe pair <address>
//   porthole-probe stream <address> [seconds] [WxH] [fps] [room] [--window=<app>] [--microphone] [--take-over] [--still] [--scale=2] [--sound] [--save-frame] [--standard-color]
//
// --window pops out that app's window, resizes it, then puts it back. --microphone sends a 440 Hz tone.
// --sound reports the loudness and pitch of what the computer plays.
import CoreImage
import Foundation
import PortholeKit

// Foundation on the Mac has a Host of its own.
typealias Host = PortholeKit.Host

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// The probe pairs as its own device and keeps its key and known computers in one private file.
struct Saved: Codable {
    var identity: Identity
    var hosts: [String: Host] = [:]

    static let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".porthole-probe.json")
    static func load() throws -> Saved {
        if let data = try? Data(contentsOf: file) { return try JSONDecoder().decode(Saved.self, from: data) }
        return Saved(identity: try Identity(name: "Porthole probe"))
    }
    func save() throws {
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
    }
}

final class Measurements: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var latest: CVPixelBuffer?
    private(set) var ended = false

    func add(_ frame: Frame) { lock.withLock { frames.append(frame); latest = frame.picture } }
    func end() { lock.withLock { ended = true } }
    var picture: CVPixelBuffer? { lock.withLock { latest } }
    func take() -> [Frame] { lock.withLock { defer { frames = [] }; return frames } }
}

/// What the computer played since the last look.
final class Sound: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func add(_ new: [Float]) { lock.withLock { samples += new } }
    func take() -> String {
        let heard = lock.withLock { defer { samples = [] }; return samples }
        let loudest = heard.reduce(0) { max($0, abs($1)) }
        let cycles = zip(heard, heard.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        let pitch = heard.isEmpty ? 0 : Double(cycles) * 48000 / Double(heard.count)
        return String(format: "  sound %.2f s, loudest %.3f, about %.0f Hz", Double(heard.count) / 48000, loudest, loudest > 0.001 ? pitch : 0)
    }
}

func middle(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[values.count / 2] }
func high(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.sorted()[min(values.count - 1, values.count * 95 / 100)] }

func stream(_ address: String, saved: Saved, _ options: [String]) async throws {
    let plain = options.filter { !$0.hasPrefix("--") }
    guard let host = saved.hosts[address] else { fail("Pair first: porthole-probe pair \(address)") }
    let seconds = plain.first.flatMap(Int.init) ?? 10
    let size = (plain.count > 1 ? plain[1] : "2560x1440").split(separator: "x").compactMap { Int($0) }
    guard size.count == 2, size.allSatisfy({ (1...8192).contains($0) }), (1...3600).contains(seconds) else {
        fail("Use 1–3600 seconds and a size such as 1920x1080.")
    }
    let fps = plain.count > 2 ? Int(plain[2]) ?? 60 : 60
    let room = plain.count > 3 ? Int(plain[3]) ?? 0 : 0
    let scale = options.first { $0.hasPrefix("--scale=") }.flatMap { Double($0.dropFirst(8)) } ?? 1
    var settings = StreamSettings()
    (settings.width, settings.height, settings.fps) = (size[0], size[1] + room, fps)
    settings.sharpText = !options.contains("--standard-color")
    // Keep the same bandwidth ceiling in both arms of a text quality comparison.
    settings.megabits = StreamSettings.suggestedMegabits(width: settings.width, height: settings.height, fps: fps, sharpText: true)

    let client = HostClient(host: host, identity: saved.identity)
    var link: HelperLink?
    if host.helperPort != nil {
        let helper = try HelperLink(host: host, identity: saved.identity)
        try await helper.open()
        // Leaves the computer's own screens on unless asked, since somebody may be sitting there.
        helper.send(.screen(ScreenRequest(width: size[0], height: size[1], room: room, fps: fps, scale: scale, takeOver: options.contains("--take-over"))))
        waiting: for try await event in helper.events {
            switch event {
            case .ready(let width, let height): print("screen ready \(width)x\(height)"); break waiting
            case .problem(let text): fail(text)
            case .moved: fail("Another device opened this computer.")
            case .scene: continue
            }
        }
        link = helper
        let app = options.first { $0.hasPrefix("--window=") }?.dropFirst(9)
        _ = Task {
            var step = 0
            for try await event in helper.events {
                guard case .scene(let scene) = event else { print(event); continue }
                guard let app, let window = scene.windows.first(where: { $0.app == app }) else { continue }
                print("window: out \(window.out), at \(window.region)")
                switch (step, window.out) {
                case (0, _): helper.send(.popOut(window: window.id, width: 1000, height: 700))
                case (1, true): helper.send(.resize(window: window.id, width: 1400, height: 800))
                default: break
                }
                step += 1
            }
        }
        if options.contains("--microphone") {
            helper.send(.microphone(true))
            _ = Task {
                // Paced by the clock, as a real microphone is. Sleeping between sends alone would run slow.
                var at = 0, next = ContinuousClock.now
                while !Task.isCancelled {
                    let samples = (0..<960).map { Int16(12000 * sin(Double(at + $0) * 2 * .pi * 440 / 48000)).littleEndian }
                    at += 960
                    helper.send(sound: samples.withUnsafeBytes { Data($0) })
                    next += .milliseconds(20)
                    try await Task.sleep(until: next, tolerance: .milliseconds(1))
                }
            }
        }
    }

    Stream.setLog { print("  \($0)") }
    let measured = Measurements()
    let stream = Stream(onFrame: measured.add) { event in
        print("event: \(event)")
        switch event {
        case .failed, .ended: measured.end()
        default: break
        }
    }
    let sound = options.contains("--sound") ? Sound() : nil
    if let sound { stream.measureSound(sound.add) }
    let key = StreamKey()
    let session = try await client.launch(try await client.info(), settings, key: key)
    // The computer checks its encoder during launch, so what it can do is only certain now.
    await stream.start(client: client, info: try await client.info(), settings: settings, key: key, session: session)
    var previous: UInt32 = 0
    for second in 1...seconds where !measured.ended {
        try await Task.sleep(for: .seconds(1))
        let frames = measured.take(), network = stream.network()
        let megabits = Double(network.bytes &- previous) * 8 / 1_000_000
        previous = network.bytes
        print(String(format: "%3ds %3d fps  %6.1f Mbps  rtt %.0f ms  host %.1f/%.1f  receive %.1f/%.1f  decode %.1f/%.1f  lost %d of %d",
                     second, frames.count, megabits, network.roundTrip,
                     middle(frames.map(\.hostTime)), high(frames.map(\.hostTime)), middle(frames.map(\.receiveTime)), high(frames.map(\.receiveTime)),
                     middle(frames.map(\.decodeTime)), high(frames.map(\.decodeTime)), network.lost, network.packets) + (sound?.take() ?? ""))
        // Keeps something on screen changing. Without it, a sleeping computer stays asleep.
        if !options.contains("--still") { stream.point(x: Double(200 + second * 40 % 800), y: 300, width: settings.width, height: settings.height) }
    }
    print(stream.decoder.summary)
    if options.contains("--save-frame"), let picture = measured.picture {
        let image = CIImage(cvPixelBuffer: picture)
        let file = FileManager.default.temporaryDirectory.appending(path: "porthole-probe.png")
        try CIContext().writePNGRepresentation(of: image, to: file, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        print("picture: \(file.path)")
    }
    await stream.stop()
    try? await client.quit(try await client.info())
    link?.close()
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count >= 2, let command = arguments.first else { fail("porthole-probe info|pair|stream <address>") }
let address = arguments[arguments.startIndex + 1]
setvbuf(stdout, nil, _IOLBF, 0)
do {
    var saved = try Saved.load()
    switch command {
    case "info":
        print(try await HostClient.find(address: address, identity: saved.identity))
    case "pair":
        let (host, info) = try await HostClient.find(address: address, identity: saved.identity)
        let pin = Pairing.makePIN()
        print("PIN \(pin). On the computer run: porthole pair \(pin)")
        saved.hosts[address] = try await Pairing(HostClient(host: host, identity: saved.identity)).run(pin: pin, info: info)
        try saved.save()
        print("Paired.")
    case "stream": try await stream(address, saved: saved, Array(arguments.dropFirst(2)))
    default: fail("Unknown command \(command)")
    }
} catch { fail(error.localizedDescription) }
