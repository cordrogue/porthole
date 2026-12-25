import CommonCrypto
import CryptoKit
import Foundation
import Security

/// GameStream pairing. The four-digit PIN proves both devices are being used by the same person,
/// and each side leaves holding the other's certificate.
public struct Pairing: Sendable {
    let client: HostClient

    public init(_ client: HostClient) { self.client = client }

    public static func makePIN() -> String { String(format: "%04d", Int.random(in: 0...9999)) }

    /// Shows its PIN on this device and waits for it to be typed on the computer. Returns the host with its certificate.
    public func run(pin: String, info: HostInfo) async throws -> Host {
        do {
            return try await handshake(pin: pin, info: info)
        } catch {
            // Clear the half-finished attempt so the next one can start.
            _ = try? await client.request("unpair")
            throw error
        }
    }

    private func step(_ arguments: [(String, String)], timeout: Double = 8) async throws -> [String: String] {
        let reply = try await client.request("pair", [("devicename", "Porthole"), ("updateState", "1")] + arguments, timeout: timeout).checked()
        guard reply.values["paired"] == "1" else { throw LinkError.failed("The computer turned down the pairing request.") }
        return reply.values
    }

    private func handshake(pin: String, info: HostInfo) async throws -> Host {
        let identity = client.identity
        let salt = Self.random(16)
        let key = Self.key(salt: salt, pin: pin)

        // Doesn't answer until the PIN has been typed on the computer.
        let first = try await step([
            ("phrase", "getservercert"), ("salt", salt.hex), ("clientcert", Data(PEM.encode(identity.certificate).utf8).hex),
        ], timeout: 180)
        guard let hex = first["plaincert"], let pem = Data(hex: hex), let theirs = PEM.decode(String(decoding: pem, as: UTF8.self)) else {
            throw LinkError.failed("The computer is already pairing with something else. Try again in a moment.")
        }

        let challenge = Self.random(16)
        let second = try await step([("clientchallenge", Self.aes(challenge, key: key, kCCEncrypt).hex)])
        guard let answer = second["challengeresponse"].flatMap({ Data(hex: $0) }).map({ Self.aes($0, key: key, kCCDecrypt) }), answer.count >= 48,
              let ourSignature = DER.signature(ofCertificate: identity.certificate) else { throw LinkError.badReply("challenge") }
        let theirHash = answer.prefix(32), theirChallenge = answer.dropFirst(32).prefix(16)

        let secret = Self.random(16)
        let proof = Data(SHA256.hash(data: theirChallenge + ourSignature + secret))
        let third = try await step([("serverchallengeresp", Self.aes(proof, key: key, kCCEncrypt).hex)])
        guard let reveal = third["pairingsecret"].flatMap({ Data(hex: $0) }), reveal.count > 16 else { throw LinkError.badReply("secret") }
        let theirSecret = Data(reveal.prefix(16)), signed = Data(reveal.dropFirst(16))

        // The certificate really belongs to whoever answered, and they knew the PIN.
        guard let certificate = SecCertificateCreateWithData(nil, theirs as CFData), let open = SecCertificateCopyKey(certificate),
              SecKeyVerifySignature(open, .rsaSignatureMessagePKCS1v15SHA256, theirSecret as CFData, signed as CFData, nil),
              let theirSignature = DER.signature(ofCertificate: theirs) else { throw LinkError.untrusted }
        guard Data(SHA256.hash(data: challenge + theirSignature + theirSecret)) == theirHash else { throw LinkError.wrongPIN }

        _ = try await step([("clientpairingsecret", (secret + identity.sign(secret)).hex)])

        var host = client.host
        host.certificate = theirs
        host.name = info.name.isEmpty ? host.name : info.name
        let last = try await HostClient(host: host, identity: identity)
            .request("pair", [("devicename", "Porthole"), ("updateState", "1"), ("phrase", "pairchallenge")], secure: info.httpsPort).checked()
        guard last.values["paired"] == "1" else { throw LinkError.failed("The computer didn't finish pairing.") }
        return host
    }

    static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    static func key(salt: Data, pin: String) -> Data { Data(SHA256.hash(data: salt + Data(pin.utf8)).prefix(16)) }

    /// The protocol fixes this to single AES blocks with no chaining. Every input here is random or a hash.
    static func aes(_ data: Data, key: Data, _ operation: Int) -> Data {
        var out = Data(count: data.count)
        var moved = 0
        let size = data.count
        _ = out.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { data in
                key.withUnsafeBytes { key in
                    CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            key.baseAddress, 16, nil, data.baseAddress, size, out.baseAddress, size, &moved)
                }
            }
        }
        return out.prefix(moved)
    }
}
