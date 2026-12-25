import Foundation
import Network

/// A rectangle of the video, in video pixels.
public struct Region: Codable, Sendable, Equatable {
    public var x, y, width, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
}

/// A window on the computer.
public struct RemoteWindow: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var app: String
    /// Where the window is in the video.
    public var region: Region
    /// True when it has a place of its own in the video, outside the desktop.
    public var out: Bool
    public var focused: Bool
    public init(id: String, title: String, app: String, region: Region, out: Bool, focused: Bool) {
        (self.id, self.title, self.app, self.region, self.out, self.focused) = (id, title, app, region, out, focused)
    }
}

/// Everything the helper reports about the desktop, sent whenever it changes.
public struct RemoteScene: Codable, Sendable, Equatable {
    /// The tiled desktop. Anything below it is room for popped-out windows.
    public var desktop: Region
    public var width: Int
    public var height: Int
    public var windows: [RemoteWindow]
    public init(desktop: Region, width: Int, height: Int, windows: [RemoteWindow]) { (self.desktop, self.width, self.height, self.windows) = (desktop, width, height, windows) }
}

/// How the app would like the computer's virtual screen.
public struct ScreenRequest: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int
    /// Extra rows under the desktop where popped-out windows live.
    public var room: Int
    public var fps: Int
    public var scale: Double
    /// Turns off the computer's own screens and brings their windows along, as Mac Virtual Display does.
    public var takeOver: Bool
    public init(width: Int, height: Int, room: Int, fps: Int, scale: Double, takeOver: Bool) {
        (self.width, self.height, self.room, self.fps, self.scale, self.takeOver) = (width, height, room, fps, scale, takeOver)
    }
}

public enum HelperCommand: Sendable, Equatable {
    case screen(ScreenRequest)
    case text(String)
    case popOut(window: String, width: Int, height: Int)
    case resize(window: String, width: Int, height: Int)
    case popIn(window: String)
    case focus(window: String)
    case close(window: String)
    case microphone(Bool)
    case log(String)
}

public enum HelperEvent: Sendable, Equatable {
    /// The virtual screen is up at this size, so the stream can start.
    case ready(width: Int, height: Int)
    case scene(RemoteScene)
    case problem(String)
    /// Another device has opened this computer, so this one should let go.
    case moved
}

/// The bytes shared with Linux/wire.go. Each message is a four-byte length, a kind byte, then the body.
/// The length counts the kind byte.
public enum HelperWire {
    static let json: UInt8 = 0
    static let sound: UInt8 = 1
    static let limit = 1 << 20

    struct Outgoing: Encodable {
        var op: String
        var text: String?
        var window: String?
        var width: Int?
        var height: Int?
        var on: Bool?
        var screen: ScreenRequest?
    }

    struct Incoming: Decodable {
        var op: String
        var width: Int?
        var height: Int?
        var scene: RemoteScene?
        var text: String?
    }

    public static func encode(_ command: HelperCommand) -> Data {
        let message: Outgoing = switch command {
        case .screen(let request): Outgoing(op: "screen", screen: request)
        case .text(let text): Outgoing(op: "text", text: text)
        case .popOut(let window, let width, let height): Outgoing(op: "popout", window: window, width: width, height: height)
        case .resize(let window, let width, let height): Outgoing(op: "resize", window: window, width: width, height: height)
        case .popIn(let window): Outgoing(op: "popin", window: window)
        case .focus(let window): Outgoing(op: "focus", window: window)
        case .close(let window): Outgoing(op: "close", window: window)
        case .microphone(let on): Outgoing(op: "microphone", on: on)
        case .log(let line): Outgoing(op: "log", text: line)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return frame(json, (try? encoder.encode(message)) ?? Data())
    }

    /// Microphone sound: 48 kHz, one channel, 16-bit little-endian.
    public static func encode(sound pcm: Data) -> Data { frame(sound, pcm) }

    static func frame(_ kind: UInt8, _ body: Data) -> Data {
        withUnsafeBytes(of: UInt32(body.count + 1).bigEndian) { Data($0) } + [kind] + body
    }

    /// Takes one whole message off the front of `buffer`, or returns nil if more bytes are needed.
    static func next(_ buffer: inout Data) throws -> (kind: UInt8, body: Data)? {
        guard buffer.count >= 5 else { return nil }
        let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length >= 1, length <= limit else { throw LinkError.badReply("message length \(length)") }
        guard buffer.count >= 4 + length else { return nil }
        let start = buffer.startIndex
        let message = (buffer[start + 4], Data(buffer[(start + 5)..<(start + 4 + length)]))
        buffer = Data(buffer[(start + 4 + length)...])
        return message
    }

    /// Nil for a message this version doesn't know, so a newer helper still works.
    public static func decode(_ body: Data) throws -> HelperEvent? {
        let message = try JSONDecoder().decode(Incoming.self, from: body)
        switch message.op {
        case "ready": return .ready(width: message.width ?? 0, height: message.height ?? 0)
        case "scene": return message.scene.map(HelperEvent.scene)
        case "problem": return .problem(message.text ?? "The computer reported a problem.")
        case "moved": return .moved
        default: return nil
        }
    }
}

/// The control link to the Porthole helper: window layout, text and microphone.
/// Video and pointer input don't pass through here.
public actor HelperLink {
    private let connection: NWConnection
    public nonisolated let events: AsyncThrowingStream<HelperEvent, Error>
    private let feed: AsyncThrowingStream<HelperEvent, Error>.Continuation

    public init(host: Host, identity: Identity) throws {
        guard let port = host.helperPort, let certificate = host.certificate else { throw LinkError.failed("This computer has no Porthole helper.") }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        connection = NWConnection(host: .init(host.address), port: .init(rawValue: port)!, using: NWParameters(tls: try pinnedTLS(identity: identity, server: certificate), tcp: tcp))
        (events, feed) = AsyncThrowingStream.makeStream()
    }

    public func open() async throws {
        let connection = connection
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await connection.open() }
            group.addTask {
                try await Task.sleep(for: .seconds(6))
                connection.cancel()
                throw LinkError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
        Task { [connection, feed] in
            var buffer = Data()
            do {
                while let more = try await connection.receiveSome() {
                    buffer.append(more)
                    while let message = try HelperWire.next(&buffer) {
                        if message.kind == HelperWire.json, let event = try HelperWire.decode(message.body) { feed.yield(event) }
                    }
                }
                feed.finish()
            } catch {
                feed.finish(throwing: error)
            }
        }
    }

    public nonisolated func send(_ command: HelperCommand) { connection.send(content: HelperWire.encode(command), completion: .idempotent) }
    public nonisolated func send(sound: Data) { connection.send(content: HelperWire.encode(sound: sound), completion: .idempotent) }
    public nonisolated func close() { connection.cancel(); feed.finish() }
}
