import Foundation
import Security

/// The live `SecureStore`: generic-password items in the Keychain.
///
/// Items are readable after the first unlock, so a login that runs in the background
/// (an auth-state change, a push) can read them. They are not copied to another device
/// through a backup.
struct KeychainStore: SecureStore {
    /// The Keychain service. A configured `userDefaultsSuiteName` is appended, so two
    /// SDK configurations in one app do not share an identity.
    let service: String

    init(suiteName: String?) {
        if let suiteName, !suiteName.isEmpty {
            service = "app.pushfire.sdk.\(suiteName)"
        } else {
            service = "app.pushfire.sdk"
        }
    }

    /// The item's identity: class, service and account.
    func query(forKey key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    func string(forKey key: String) -> String? {
        var query = query(forKey: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The value and its accessibility.
    static func attributes(for value: String) -> [String: Any] {
        [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }

    func setString(_ value: String, forKey key: String) {
        let attributes = Self.attributes(for: value)
        let status = SecItemUpdate(query(forKey: key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(forKey: key)
            item.merge(attributes) { _, new in new }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    func remove(forKey key: String) {
        SecItemDelete(query(forKey: key) as CFDictionary)
    }
}
