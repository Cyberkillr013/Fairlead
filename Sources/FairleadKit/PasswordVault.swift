import Foundation
import Security

/// Where passwords live. Keyed by item id; nothing else in the app stores one.
public protocol PasswordVault: Sendable {
    func password(for id: String) throws -> String?
    func setPassword(_ password: String, for id: String) throws
    /// Succeeds if there was nothing to delete.
    func deletePassword(for id: String) throws
    /// The ids that have a password, without reading any password.
    func storedIDs() throws -> Set<String>
}

public struct KeychainError: Error, Equatable {
    public let status: OSStatus
    public init(status: OSStatus) { self.status = status }

    public var message: String {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return "The Keychain refused the request: \(reason)"
    }
}

/// Passwords in the user's login keychain, on this Mac only (never iCloud).
///
/// This uses the login keychain because the newer data protection keychain needs
/// an app signed with an Apple developer team. macOS ties each entry to
/// Fairlead's signature and asks before any other app reads it.
public struct KeychainVault: PasswordVault {
    let service: String

    public init(service: String = "local.fairlead.Fairlead.password") { self.service = service }

    private func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id]
    }

    public func password(for id: String) throws -> String? {
        var query = query(id)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: errSecDecode)
        }
        return text
    }

    public func setPassword(_ password: String, for id: String) throws {
        let data = Data(password.utf8)
        var status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(id)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Fairlead connection password"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func storedIDs() throws -> Set<String> {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let entries = result as? [[CFString: Any]] else { throw KeychainError(status: status) }
        return Set(entries.compactMap { $0[kSecAttrAccount] as? String })
    }

    public func deletePassword(for id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
