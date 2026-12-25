import Foundation
import Network

/// What a streaming host says about itself.
public struct HostInfo: Sendable, Equatable {
    public var name = ""
    public var id = ""
    public var httpsPort: UInt16 = 47984
    public var paired = false
    public var busy = false
    public var appVersion = ""
    public var gfeVersion = ""
    /// Which codecs the host can encode, as SCM_ flags from Limelight.h.
    public var codecs = 0

    public var encodes444: Bool { codecs & 0x80000 != 0 }
    public var encodesHEVC: Bool { codecs & 0x100 != 0 }
}

/// A computer running a GameStream host such as Sunshine.
public struct Host: Codable, Hashable, Sendable, Identifiable {
    public var address: String
    public var port: UInt16
    public var name: String
    /// The host's certificate, learned while pairing. Nothing else is accepted afterward.
    public var certificate: Data?
    public var id: String { "\(address):\(port)" }

    /// The Porthole helper runs its own host here, beside any Sunshine already on the machine.
    public static let portholePort: UInt16 = 46989
    public static let sunshinePort: UInt16 = 47989
    /// The helper's own link sits next to its host's port.
    public var helperPort: UInt16? { port == Self.portholePort ? 46980 : nil }

    public init(address: String, port: UInt16, name: String, certificate: Data? = nil) {
        (self.address, self.port, self.name, self.certificate) = (address, port, name, certificate)
    }
}

/// Speaks the host's small HTTP interface: describe, list, launch, quit.
public struct HostClient: Sendable {
    public let host: Host
    public let identity: Identity

    public init(host: Host, identity: Identity) { (self.host, self.identity) = (host, identity) }

    /// Every Moonlight client sends this same ID, so that any of them can resume another's session.
    static let uniqueID = "0123456789ABCDEF"

    func request(_ command: String, _ arguments: [(String, String)] = [], secure port: UInt16? = nil, timeout: Double = 6) async throws -> Reply {
        let query = [("uniqueid", Self.uniqueID), ("uuid", UUID().uuidString.replacing("-", with: ""))] + arguments
        var tls: NWProtocolTLS.Options?
        if port != nil {
            guard let certificate = host.certificate else { throw LinkError.failed("Pair with this computer first.") }
            tls = try pinnedTLS(identity: identity, server: certificate)
        }
        let data = try await HTTP.get(host.address, port: port ?? host.port, path: "/\(command)", query: query, tls: tls, timeout: timeout)
        return try Reply(data)
    }

    public func info() async throws -> HostInfo {
        let open = HostInfo(try await request("serverinfo").checked())
        guard host.certificate != nil else { return open }
        // Only the secure answer says whether this device is still paired.
        return HostInfo(try await request("serverinfo", secure: open.httpsPort).checked())
    }

    /// Finds the helper's host first, then a plain Sunshine.
    public static func find(address: String, identity: Identity) async throws -> (Host, HostInfo) {
        var problem: Error = LinkError.timedOut
        for port in [Host.portholePort, Host.sunshinePort] {
            let client = HostClient(host: Host(address: address, port: port, name: address), identity: identity)
            do {
                let info = try await client.info()
                return (Host(address: address, port: port, name: info.name.isEmpty ? address : info.name), info)
            } catch { problem = error }
        }
        throw problem
    }

    /// Starts the host's first app, which is the desktop, and returns the address of the stream.
    public func launch(_ info: HostInfo, _ settings: StreamSettings, key: StreamKey) async throws -> String {
        let shared = [("rikey", key.key.hex), ("rikeyid", String(key.id)), ("surroundAudioInfo", "196610"), ("corever", "1")]
        let reply: Reply
        if info.busy {
            reply = try await request("resume", shared, secure: info.httpsPort, timeout: 30)
        } else {
            let apps = try await request("applist", secure: info.httpsPort).checked()
            guard let app = apps.apps.first(where: { $0.name == "Desktop" }) ?? apps.apps.first else {
                throw LinkError.failed("The computer has nothing set up to stream.")
            }
            reply = try await request("launch", [
                ("appid", app.id), ("mode", "\(settings.width)x\(settings.height)x\(settings.fps)"),
                ("additionalStates", "1"), ("sops", "0"), ("localAudioPlayMode", "0"),
                ("remoteControllersBitmap", "0"), ("gcmap", "0"),
            ] + shared, secure: info.httpsPort, timeout: 60)
        }
        guard let session = try reply.checked().values["sessionUrl0"] else { throw LinkError.badReply("no session address") }
        return session
    }

    /// Ends the session on the host, so the next launch can choose a new size.
    public func quit(_ info: HostInfo) async throws { _ = try await request("cancel", secure: info.httpsPort).checked() }
}

/// The per-session key that protects input and audio.
public struct StreamKey: Sendable {
    let key: Data
    let id: Int32
    public init() {
        key = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        id = .random(in: 1...Int32.max)
    }
    /// The host rebuilds this from the ID.
    var iv: Data { withUnsafeBytes(of: id.bigEndian) { Data($0) } + Data(count: 12) }
}

/// The host answers in a flat XML document, plus a list of apps.
final class Reply: NSObject, XMLParserDelegate {
    private(set) var values: [String: String] = [:]
    private(set) var apps: [(id: String, name: String)] = []
    private(set) var status = 0
    private(set) var message = ""
    private var text = ""
    private var app: [String: String]?

    init(_ data: Data) throws {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw LinkError.badReply(String(decoding: data.prefix(80), as: UTF8.self)) }
    }

    func checked() throws -> Reply {
        guard status == 200 else { throw LinkError.refused(status, message) }
        return self
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        text = ""
        if name == "root" {
            // Hosts have sent this as both 401 and 4294967295.
            status = Int(attributes["status_code"] ?? "") ?? 0
            message = attributes["status_message"] ?? ""
        }
        if name == "App" { app = [:] }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "App", let done = app {
            if let id = done["ID"] { apps.append((id, done["AppTitle"] ?? "")) }
            app = nil
        } else if app != nil {
            app?[name] = value
        } else {
            values[name] = value
        }
        text = ""
    }
}

extension HostInfo {
    init(_ reply: Reply) {
        let values = reply.values
        name = values["hostname"] ?? ""
        id = values["uniqueid"] ?? ""
        httpsPort = values["HttpsPort"].flatMap(UInt16.init) ?? 47984
        paired = values["PairStatus"] == "1"
        busy = values["currentgame"].flatMap(Int.init) ?? 0 != 0
        appVersion = values["appversion"] ?? ""
        gfeVersion = values["GfeVersion"] ?? ""
        codecs = values["ServerCodecModeSupport"].flatMap(Int.init) ?? 0
    }
}
