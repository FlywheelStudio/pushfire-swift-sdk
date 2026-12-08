import Foundation

/// Every error the PushFire SDK throws.
public enum PushFireError: Error, Sendable {
    /// The system error underneath a `PushFireError`.
    ///
    /// A snapshot rather than the error itself: `any Error` is not `Sendable`, and
    /// `PushFireError` crosses actor boundaries throughout the SDK. `domain` and `code`
    /// are the parts worth branching on — for a transport failure they are
    /// `NSURLErrorDomain` and one of the `NSURLError*` constants.
    ///
    /// Nested inside `PushFireError` rather than sitting at the top level because the
    /// module also exports a `PushFire` class, which shadows the module name: a consumer
    /// with their own `UnderlyingError` could not have written `PushFire.UnderlyingError`
    /// to disambiguate.
    ///
    /// Always check `domain` before branching on `code`. The two are only meaningful for
    /// an error that has an `NSError` representation, which every `URLSession` failure
    /// does. A plain Swift error thrown by a custom `HTTPTransport` bridges to a domain
    /// naming its type and a `code` that is a runtime layout detail, not a stable
    /// identifier.
    ///
    /// `userInfo` is not carried, so a chained `NSUnderlyingErrorKey` — the nested
    /// `NSOSStatusErrorDomain` error behind a TLS failure, for instance — is lost. When
    /// you need that depth, log the error at the call site instead.
    public struct Underlying: Sendable, Hashable, CustomStringConvertible {
        public let domain: String
        public let code: Int
        public let message: String

        public init(_ error: any Error) {
            let bridged = error as NSError
            self.domain = bridged.domain
            self.code = bridged.code
            self.message = bridged.localizedDescription
        }

        /// Builds one directly, for tests and for callers wrapping their own transport.
        public init(domain: String, code: Int, message: String) {
            self.domain = domain
            self.code = code
            self.message = message
        }

        public var description: String { "\(domain) \(code): \(message)" }
    }

    /// `PushFire.shared` was accessed before `configure` completed.
    case notInitialized

    /// Invalid configuration or invalid arguments to an SDK call.
    ///
    /// `underlying` is populated only when the failure came from the system — encoding
    /// caller-supplied `metadata` that `JSONEncoder` rejects, for instance. It is nil for
    /// the SDK's own validation.
    case configuration(String, underlying: Underlying? = nil)

    /// Device registration or notification-preference failure.
    case device(String)

    /// Subscriber login, update, or logout failure.
    case subscriber(String)

    /// Tag operation failure.
    case tag(String)

    /// Transport-level failure: timeout, offline, DNS.
    ///
    /// `underlying` carries the system error's domain and code so you can tell these
    /// apart without string-matching the message:
    ///
    /// ```swift
    /// do {
    ///     try await PushFire.shared.login(externalId: "user_123")
    /// } catch PushFireError.network(_, let underlying) {
    ///     if underlying?.code == NSURLErrorNotConnectedToInternet { queueForLater() }
    /// }
    /// ```
    case network(String, underlying: Underlying? = nil)

    /// A non-2xx response from the PushFire API, or a 2xx whose body could not be
    /// decoded.
    case api(message: String, code: String?, statusCode: Int?, responseBody: String?)

    /// The project requires identity verification and the call carried no identity hash
    /// (HTTP 401 `identity_verification_required`), or the project has no identity secret
    /// yet.
    ///
    /// Terminal: the SDK does not retry. Get a hash for this user from your server and
    /// pass it to `login(externalId:identityHash:)` or `setIdentityHash(_:externalId:)`.
    /// See https://www.pushfire.app/docs/guides/identity-verification.
    case identityVerificationRequired(message: String)

    /// The identity hash did not match the external id (HTTP 401
    /// `identity_verification_failed`). The API refuses a wrong hash even while
    /// verification is off.
    ///
    /// Terminal: the SDK does not retry. Check that your server hashes the same external
    /// id with the current identity secret, then pass the new hash to the SDK.
    case identityVerificationFailed(message: String)
}

extension PushFireError {
    /// True when the server says the device does not exist: HTTP 404 with code
    /// `device_not_found`, or a 404 whose message names a missing device.
    ///
    /// The message check keeps recovery working on backends without error codes and on
    /// `login-subscriber`, which answers `not_found` with the message "Device not
    /// found". "Subscriber device not found" (logout) is a different case: see
    /// `isSubscriberDeviceNotFound`. A gateway 404 such as "Requested function was not
    /// found" does not match.
    public var isDeviceNotFound: Bool {
        guard case .api(let message, let code, let statusCode, _) = self, statusCode == 404
        else { return false }
        if code == "device_not_found" { return true }
        if isSubscriberDeviceNotFound { return false }
        let text = message.lowercased()
        return text.contains("device")
            && (text.contains("not found") || text.contains("does not exist"))
    }

    /// True when the device exists but is not attached to the subscriber: HTTP 404 with
    /// code `subscriber_device_not_found`, or the message "Subscriber device not found".
    public var isSubscriberDeviceNotFound: Bool {
        guard case .api(let message, let code, let statusCode, _) = self, statusCode == 404
        else { return false }
        return code == "subscriber_device_not_found"
            || message.lowercased().contains("subscriber device not found")
    }
}

extension PushFireError {
    /// True for HTTP 404 with code `subscriber_not_found`.
    var isSubscriberNotFound: Bool {
        guard case .api(_, let code, let statusCode, _) = self, statusCode == 404 else {
            return false
        }
        return code == "subscriber_not_found"
    }

    /// True for HTTP 409 with code `device_token_exists`: another device in the project
    /// has the push token that update-device tried to set.
    var isDeviceTokenExists: Bool {
        guard case .api(_, let code, let statusCode, _) = self, statusCode == 409 else {
            return false
        }
        return code == "device_token_exists"
    }
}

extension PushFireError {
    /// True for `identityVerificationRequired` and `identityVerificationFailed`.
    public var isIdentityVerificationError: Bool {
        switch self {
        case .identityVerificationRequired, .identityVerificationFailed:
            return true
        default:
            return false
        }
    }
}

extension PushFireError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notInitialized:
            return "PushFire SDK is not initialized. Call PushFire.configure() first."
        case .configuration(let message, let underlying):
            return Self.describe("PushFire configuration error", message, underlying)
        case .device(let message):
            return "PushFire device error: \(message)"
        case .subscriber(let message):
            return "PushFire subscriber error: \(message)"
        case .tag(let message):
            return "PushFire tag error: \(message)"
        case .network(let message, let underlying):
            return Self.describe("PushFire network error", message, underlying)
        case .api(let message, let code, let statusCode, _):
            var text = "PushFire API error"
            if let code { text += "(\(code))" }
            if let statusCode { text += " [HTTP \(statusCode)]" }
            return text + ": \(message)"
        case .identityVerificationRequired(let message):
            return "PushFire identity verification required: \(message)"
        case .identityVerificationFailed(let message):
            return "PushFire identity verification failed: \(message)"
        }
    }

    private static func describe(
        _ prefix: String,
        _ message: String,
        _ underlying: Underlying?
    ) -> String {
        guard let underlying else { return "\(prefix): \(message)" }
        return "\(prefix): \(message) (\(underlying.domain) \(underlying.code))"
    }
}

// Without this, `error.localizedDescription` — the property most Swift code reaches for,
// and the one that reaches crash reporters — renders as
// "The operation couldn't be completed. (PushFire.PushFireError error 5.)", discarding
// every message above.
extension PushFireError: LocalizedError {
    public var errorDescription: String? { description }
}
