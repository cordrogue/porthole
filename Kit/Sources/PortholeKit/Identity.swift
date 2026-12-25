import Foundation
import Security

/// This device's key and certificate. A computer that has paired recognizes the certificate,
/// so there is no password. Both the video host and the Linux helper check the same one.
public struct Identity: Codable, Sendable, Equatable {
    /// PKCS#1 RSA private key.
    let key: Data
    public let certificate: Data

    public enum Failure: Error { case keychain(OSStatus), crypto(String) }

    public init(name: String = "Porthole") throws {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        guard let secret = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let secretDER = SecKeyCopyExternalRepresentation(secret, &error) as Data?,
              let open = SecKeyCopyPublicKey(secret),
              let openDER = SecKeyCopyExternalRepresentation(open, &error) as Data? else {
            throw Failure.crypto("making a key: \(String(describing: error?.takeRetainedValue()))")
        }
        let sha256WithRSA = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B, 0x05, 0x00])
        let rsa = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        let commonName = Data([0x06, 0x03, 0x55, 0x04, 0x03])
        let subject = DER.sequence(DER.tlv(0x31, DER.sequence(commonName, DER.tlv(0x0C, Data(name.utf8)))))
        let serial = Data((0..<8).map { _ in UInt8.random(in: 1...0x7F) })
        // Backdated a day, in case the two clocks disagree.
        let validity = DER.sequence(DER.time(.now - 86_400), DER.time(.now + 20 * 365 * 86_400))
        let body = DER.sequence(
            DER.tlv(0xA0, DER.integer(Data([2]))), DER.integer(serial), DER.sequence(sha256WithRSA),
            subject, validity, subject, DER.sequence(DER.sequence(rsa), DER.bitString(openDER))
        )
        guard let signature = SecKeyCreateSignature(secret, .rsaSignatureMessagePKCS1v15SHA256, body as CFData, &error) as Data? else {
            throw Failure.crypto("signing the certificate")
        }
        key = secretDER
        certificate = DER.sequence(body, DER.sequence(sha256WithRSA), DER.bitString(signature))
    }

    private func secret() throws -> SecKey {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let secret = SecKeyCreateWithData(key as CFData, attributes as CFDictionary, nil) else {
            throw Failure.crypto("reading the stored key")
        }
        return secret
    }

    func sign(_ data: Data) throws -> Data {
        guard let signature = try SecKeyCreateSignature(secret(), .rsaSignatureMessagePKCS1v15SHA256, data as CFData, nil) as Data? else {
            throw Failure.crypto("signing")
        }
        return signature
    }

    func forTLS() throws -> sec_identity_t {
        guard let certificate = SecCertificateCreateWithData(nil, certificate as CFData),
              let identity = try SecIdentityCreate(nil, certificate, secret()),
              let wrapped = sec_identity_create(identity) else { throw Failure.crypto("building the TLS identity") }
        return wrapped
    }

    // MARK: Keychain

    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.cordrogue.porthole", kSecAttrAccount: "identity"]
    }

    /// Loads this device's identity, making it on first use.
    public static func stored() throws -> Identity {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, let identity = try? JSONDecoder().decode(Identity.self, from: data) {
            return identity
        }
        // A locked Keychain is not a missing identity. Replacing it would undo every pairing.
        guard status == errSecItemNotFound || status == errSecSuccess else { throw Failure.keychain(status) }
        let identity = try Identity()
        SecItemDelete(query as CFDictionary)
        let added = SecItemAdd(query.merging([
            kSecValueData: try JSONEncoder().encode(identity),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure.keychain(added) }
        return identity
    }
}
