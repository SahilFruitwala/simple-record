import Foundation
import Security
import SimpleRecordKit

/// Stream keys live in the login keychain, never in settings files.
enum Keychain {
    private static let service = "com.heyfabrika.rec.native.stream"

    /// The key saved for a stream address.
    static func get(_ url: String) -> String? {
        let account = LegacySettings.account(for: url)
        // Keys saved before addresses were tidied are under what was typed.
        return read(service, account) ?? (account == url ? nil : read(service, url))
    }

    /// Saves the key for a stream address (an empty one removes it). False
    /// when the keychain refused; the key that was there then stays.
    @discardableResult
    static func set(_ value: String, for url: String) -> Bool {
        let account = LegacySettings.account(for: url)
        if value.isEmpty {
            for a in Set([account, url]) { SecItemDelete(item(service, a) as CFDictionary) }
            return true
        }
        let data: [CFString: Any] = [kSecValueData: Data(value.utf8)]
        let q = item(service, account)
        let status = SecItemUpdate(q as CFDictionary, data as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(q.merging(data) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    // MARK: The earlier app's keys

    /// Whether the earlier app has a key for this address. Looks at the
    /// item's name only, which macOS allows without asking the user.
    static func hasEarlierKey(for url: String) -> Bool {
        var q = item(LegacySettings.keychainService, LegacySettings.account(for: url))
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    /// Reads the earlier app's key for this address; its item stays as it
    /// is. macOS asks the user first and this waits for the answer, so never
    /// call it on the main thread, or without the user asking for the key.
    static func earlierKey(for url: String) -> String? {
        read(LegacySettings.keychainService, LegacySettings.account(for: url))
    }

    // MARK: Items

    private static func item(_ service: String, _ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    private static func read(_ service: String, _ account: String) -> String? {
        var q = item(service, account)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}
