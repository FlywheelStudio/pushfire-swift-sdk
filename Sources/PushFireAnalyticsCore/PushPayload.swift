import Foundation

/// Reads PushFire fields from a notification payload.
package enum PushPayload {
    /// The payload key that carries the message ID. The backend puts it in the FCM `data`
    /// object, so it is a top-level key of the APNs `userInfo`.
    package static let messageIdKey = "pf_mid"

    /// Longer values are not PushFire message IDs. A real one is about 45 characters.
    private static let maximumLength = 200

    /// The payload key that carries the push link (backend PR #253, decision 051). Like `pf_mid` it is a
    /// key of the FCM `data` object, so a top-level key of the APNs `userInfo`.
    package static let linkKey = "link"

    /// The push link of a payload: a URL with a scheme, such as `myapp://workout/42` or
    /// `https://example.com/offer`. Nil when the key is missing or is not such a URL.
    package static func link(from userInfo: [AnyHashable: Any]) -> URL? {
        guard let raw = userInfo[linkKey] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let url = URL(string: value), url.scheme?.isEmpty == false else {
            return nil
        }
        return url
    }

    /// The PushFire message ID of a payload, or nil when PushFire did not send it.
    package static func messageId(from userInfo: [AnyHashable: Any]) -> String? {
        guard let raw = userInfo[messageIdKey] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= maximumLength else { return nil }
        return value
    }
}
