import Foundation
import Security

public protocol PasswordStore {
    func password(for accountKey: String) -> String?
    func setPassword(_ password: String, for accountKey: String) throws
    func deletePassword(for accountKey: String) throws
}

public struct KeychainError: Error, LocalizedError {
    public let status: OSStatus

    public var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return "Keychain: \(message)"
    }
}

/// Passwords live in the user's login keychain, one item per account.
///
/// macOS lets an app read an item silently only if the app's code signature matches the one that
/// created it. Builds signed with the same certificate match each other, so a password saved by
/// one release is readable by the next. What a later build may *not* do silently is delete an
/// item an earlier build created, so nothing here relies on deleting: a password is changed in
/// place, and forgetting one blanks it.
public struct KeychainStore: PasswordStore {
    public let service: String

    /// Marks an item whose password has been forgotten.
    private static let forgotten = "forgotten"

    public init(service: String = "io.github.superfastmart.ergordp") {
        self.service = service
    }

    private func query(_ accountKey: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
        ]
    }

    public func password(for accountKey: String) -> String? {
        guard contains(accountKey) else { return nil }
        var query = query(accountKey)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              !data.isEmpty else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Whether a password is saved, without reading it (so macOS never asks for permission here).
    public func contains(_ accountKey: String) -> Bool {
        var query = query(accountKey)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return false }
        let comment = (result as? [String: Any])?[kSecAttrComment as String] as? String
        return comment != Self.forgotten
    }

    /// Every account with a saved password, without reading any of them (so macOS never asks).
    public func savedAccountKeys() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard item[kSecAttrComment as String] as? String != Self.forgotten else { return nil }
            return item[kSecAttrAccount as String] as? String
        }.sorted()
    }

    public func setPassword(_ password: String, for accountKey: String) throws {
        try write(Data(password.utf8), comment: "", for: accountKey)
    }

    public func deletePassword(for accountKey: String) throws {
        // Deleting is tried first; a build other than the one that saved the item is refused,
        // and then the password is blanked instead so nothing secret is left behind.
        if SecItemDelete(query(accountKey) as CFDictionary) == errSecSuccess { return }
        guard contains(accountKey) else { return }
        try write(Data(), comment: Self.forgotten, for: accountKey, addIfMissing: false)
    }

    private func write(_ data: Data, comment: String, for accountKey: String, addIfMissing: Bool = true) throws {
        let changes: [String: Any] = [kSecValueData as String: data, kSecAttrComment as String: comment]
        var status = SecItemUpdate(query(accountKey) as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound, addIfMissing {
            var item = query(accountKey).merging(changes) { $1 }
            item[kSecAttrLabel as String] = "ErgoRDP: \(accountKey)"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess || (status == errSecItemNotFound && !addIfMissing) else {
            throw KeychainError(status: status)
        }
    }
}

/// Keeps passwords in memory only. Used for "don't save" and in tests.
public final class MemoryPasswordStore: PasswordStore {
    private var passwords: [String: String] = [:]

    public init() {}

    public func password(for accountKey: String) -> String? { passwords[accountKey] }
    public func setPassword(_ password: String, for accountKey: String) { passwords[accountKey] = password }
    public func deletePassword(for accountKey: String) { passwords[accountKey] = nil }
}
