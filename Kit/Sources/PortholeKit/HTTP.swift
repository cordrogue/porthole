import Foundation
import Network
import Security

public enum LinkError: LocalizedError, Equatable {
    case unreachable(String)
    case timedOut
    case untrusted
    case refused(Int, String)
    case badReply(String)
    case wrongPIN
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): "Couldn't reach the computer. \(why)"
        case .timedOut: "The computer didn't answer in time."
        case .untrusted: "This computer isn't the one you paired with. Pair again if you reinstalled it."
        case .refused(_, let why): why.isEmpty ? "The computer refused the request." : why
        case .badReply(let why): "The computer sent something unexpected: \(why)"
        case .wrongPIN: "That PIN didn't match. Try again."
        case .failed(let why): why
        }
    }
}

/// TLS where each side is recognized by its exact certificate. No certificate authority is involved.
func pinnedTLS(identity: Identity, server: Data) throws -> NWProtocolTLS.Options {
    let options = NWProtocolTLS.Options()
    let security = options.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
    sec_protocol_options_set_local_identity(security, try identity.forTLS())
    sec_protocol_options_set_verify_block(security, { _, trust, done in
        let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
        done(chain?.first.map { SecCertificateCopyData($0) as Data } == server)
    }, .global(qos: .userInitiated))
    return options
}

/// One GET per connection. URLSession would need App Transport Security exceptions for this plain HTTP.
enum HTTP {
    static func get(_ address: String, port: UInt16, path: String, query: [(String, String)], tls: NWProtocolTLS.Options? = nil, timeout: Double = 6) async throws -> Data {
        var parts = URLComponents()
        parts.path = path
        parts.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        let target = parts.string ?? path
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(host: .init(address), port: .init(rawValue: port)!, using: NWParameters(tls: tls, tcp: tcp))
        defer { connection.cancel() }
        let request = Data("GET \(target) HTTP/1.1\r\nHost: \(address):\(port)\r\nConnection: close\r\n\r\n".utf8)

        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await connection.open()
                    try await connection.sendAll(request)
                    var reply = Data()
                    while let more = try await connection.receiveSome() { reply.append(more) }
                    return try body(of: reply)
                } onCancel: { connection.cancel() }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw LinkError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    static func body(of reply: Data) throws -> Data {
        guard let split = reply.range(of: Data("\r\n\r\n".utf8)) else { throw LinkError.badReply("no HTTP header") }
        let header = String(decoding: reply[..<split.lowerBound], as: UTF8.self).lowercased()
        let body = Data(reply[split.upperBound...])
        guard header.contains("transfer-encoding: chunked") else { return body }
        var out = Data(), rest = body
        while let end = rest.range(of: Data("\r\n".utf8)),
              let size = Int(String(decoding: rest[..<end.lowerBound], as: UTF8.self).prefix { $0.isHexDigit }, radix: 16), size > 0,
              rest.distance(from: end.upperBound, to: rest.endIndex) >= size + 2 {
            out.append(rest[end.upperBound..<(end.upperBound + size)])
            rest = Data(rest[(end.upperBound + size + 2)...])
        }
        return out
    }
}

extension NWConnection {
    func open() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { done.resume() }
                case .failed(let error): once.run { done.resume(throwing: Self.explain(error)) }
                case .cancelled: once.run { done.resume(throwing: CancellationError()) }
                // Refused and unreachable stay in "waiting", which would retry forever.
                case .waiting(let error): once.run { done.resume(throwing: Self.explain(error)) }
                default: break
                }
            }
            start(queue: .global(qos: .userInitiated))
        }
    }

    static func explain(_ error: NWError) -> LinkError {
        if case .tls(let status) = error {
            // Our own verify block turning the certificate down arrives as one of these.
            return [errSSLBadCert, errSSLPeerBadCert, errSSLXCertChainInvalid, errSSLUnknownRootCert].contains(status) ? .untrusted : .failed("Secure connection failed (\(status)).")
        }
        return .unreachable(error.localizedDescription)
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    /// The next bytes, or nil once the other side has finished.
    func receiveSome() async throws -> Data? {
        try await withCheckedThrowingContinuation { done in
            receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, ended, error in
                if let data, !data.isEmpty { done.resume(returning: data) }
                // Reading again after the end arrived with the last bytes gives this error.
                else if error == .posix(.ENODATA) { done.resume(returning: nil) }
                else if let error { done.resume(throwing: error) }
                else if ended { done.resume(returning: nil) }
                else { done.resume(returning: Data()) }
            }
        }
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var spent = false
    func run(_ action: () -> Void) {
        let first = lock.withLock { defer { spent = true }; return !spent }
        if first { action() }
    }
}
