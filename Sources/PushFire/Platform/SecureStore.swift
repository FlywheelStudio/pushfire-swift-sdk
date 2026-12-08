import Foundation

/// Persistent storage for values that must not sit in `UserDefaults`.
///
/// The live store is the Keychain. It holds the identity hash, which proves to the API
/// which user the app is acting for.
protocol SecureStore: Sendable {
    func string(forKey key: String) -> String?
    func setString(_ value: String, forKey key: String)
    func remove(forKey key: String)
}

/// Secure storage keys.
enum SecureStorageKey {
    /// The identity hash and the external id it was issued for, as JSON. See
    /// `IdentityCredential`.
    static let identity = "pushfire_identity"
    /// A logout the server has not confirmed, as JSON. See `PendingLogout`. It holds the
    /// identity hash, so it lives here and not in `UserDefaults` (decision 002).
    static let pendingLogout = "pushfire_pending_logout"
}

/// A logout-subscriber call that failed and that the SDK sends again later.
struct PendingLogout: Codable, Sendable, Equatable {
    let deviceId: String
    let subscriberId: String
    let hash: String?
}

/// An identity hash and the external id it belongs to.
///
/// The two are stored together so the SDK sends a hash only for the user it was issued
/// for. The API refuses a wrong hash even while verification is off, and the Keychain
/// keeps its items after the app is deleted, so a hash for another user must never go
/// out.
struct IdentityCredential: Codable, Sendable, Equatable {
    let externalId: String
    let hash: String

    /// True when `value` has the shape the API accepts: 64 hexadecimal characters.
    static func isValidHash(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
            }
    }
}
