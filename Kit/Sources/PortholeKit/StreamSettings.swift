import CMoonlight
import Foundation

public struct StreamSettings: Codable, Sendable, Equatable {
    public var width = 3840
    public var height = 2160
    public var fps = 60
    /// Megabits per second, including error correction. A still desktop uses a small fraction of this.
    public var megabits = 80
    /// Full color resolution (4:4:4). Colored text stays crisp, at roughly a third more data in motion.
    public var sharpText = true

    public init() {}

    /// A ceiling that keeps fast motion clean without letting it flood the network.
    /// Bits grow more slowly than pixels, because larger pictures have more flat area.
    public static func suggestedMegabits(width: Int, height: Int, fps: Int, sharpText: Bool) -> Int {
        let pixels = Double(width * height) / 8_294_400
        let motion = pow(Double(fps) / 60, 0.6)
        let megabits = 65 * pow(pixels, 0.75) * motion * (sharpText ? 1.3 : 1)
        return min(max(Int((megabits / 5).rounded()) * 5, 10), 300)
    }

    /// The formats to offer, given what each end can do.
    static func formats(sharpText: Bool, host: HostInfo) -> Int32 {
        var formats = VIDEO_FORMAT_H264
        if host.encodesHEVC { formats |= VIDEO_FORMAT_H265 }
        if sharpText, host.encodes444 { formats |= VIDEO_FORMAT_H265_REXT8_444 }
        return formats
    }
}

/// How the path to a computer changes the way video is packed.
public enum Route: Sendable, Equatable {
    case local, tailscale, internet

    /// Tailscale gives every device an address in 100.64.0.0/10 or its own IPv6 range.
    public init(address: String) {
        let bare = address.split(separator: "%").first.map(String.init) ?? address
        let parts = bare.split(separator: ".").compactMap { UInt8($0) }
        if parts.count == 4 {
            switch (parts[0], parts[1]) {
            case (100, 64...127): self = .tailscale
            case (10, _), (127, _), (172, 16...31), (192, 168), (169, 254): self = .local
            default: self = .internet
            }
        } else if bare.lowercased().hasPrefix("fd7a:115c:a1e0:") {
            self = .tailscale
        } else if bare.lowercased().hasPrefix("fe80:") || bare.lowercased().hasPrefix("fd") {
            self = .local
        } else {
            self = .internet
        }
    }

    /// Tailscale carries at most 1280 bytes per packet. Anything larger is split in two and doubles the loss.
    var packetSize: Int32 {
        switch self {
        case .local: 1392
        case .tailscale: 1200
        case .internet: 1024
        }
    }

    /// Tailscale has already encrypted everything, so doing it again only costs time.
    var encryption: UInt32 { self == .tailscale ? 0 : 0xFFFF_FFFF }
    var isRemote: Bool { self != .local }

    /// Turns a name such as "workstation" into an address.
    static func resolve(_ name: String) async -> String? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo(), found: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(name, nil, &hints, &found) == 0, let first = found else { return done.resume(returning: nil) }
                defer { freeaddrinfo(first) }
                var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST)
                done.resume(returning: String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
        }
    }
}
