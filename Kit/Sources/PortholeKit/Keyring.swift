import Foundation
import Security

/// A paired computer, with the key it knows this app by.
///
/// The key travels with the computer, so a device that receives one through iCloud can connect at once.
public struct Computer: Codable, Sendable, Equatable, Identifiable {
    public let host: Host
    public let identity: Identity
    public var id: String { host.id }
    public init(host: Host, identity: Identity) { (self.host, self.identity) = (host, identity) }
}

/// The paired computers, kept in iCloud Keychain. Pairing on one device pairs all of the person's devices,
/// and Apple can't read what's stored. Without iCloud Keychain they simply stay on this device.
///
/// Each computer is an item of its own, so changes made on two devices don't overwrite each other.
public struct Keyring: Sendable {
    private let service: String
    public init(service: String = "com.cordrogue.porthole.computers") { self.service = service }

    private var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: true] }
    private func item(_ id: String) -> [CFString: Any] { query.merging([kSecAttrAccount: id]) { $1 } }

    public func all() throws -> [Computer] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitAll]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        // A locked Keychain is not an empty one.
        guard status == errSecSuccess, let items = found as? [Data] else { throw Identity.Failure.keychain(status) }
        return items.compactMap { try? JSONDecoder().decode(Computer.self, from: $0) }
            .sorted { ($0.host.name.lowercased(), $0.id) < ($1.host.name.lowercased(), $1.id) }
    }

    public func save(_ computer: Computer) throws {
        let contents = [kSecValueData: try JSONEncoder().encode(computer), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock] as [CFString: Any]
        var status = SecItemUpdate(item(computer.id) as CFDictionary, contents as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item(computer.id).merging(contents) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Identity.Failure.keychain(status) }
    }

    public func remove(_ id: String) throws {
        let status = SecItemDelete(item(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Identity.Failure.keychain(status) }
    }
}
