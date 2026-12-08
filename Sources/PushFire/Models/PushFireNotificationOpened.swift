import Foundation

/// What the person opened: the push link and the notification data. Returned by
/// `PushFire.notificationOpened(from:)`.
///
/// Not `Sendable`: `data` holds the notification's `userInfo`, whose values are `Any`.
public struct PushFireNotificationOpened {
    /// The push link, from the `link` key of the push data: for example
    /// `myapp://workout/42` or an `https` universal link. Nil when the push has no link or
    /// the value is not a URL with a scheme. The SDK does not open it: your app decides.
    public let link: URL?

    /// The notification's whole `userInfo`: your custom data keys, `aps`, and the PushFire
    /// keys (`link`, `pf_mid`).
    public let data: [AnyHashable: Any]

    /// The PushFire message id (`pf_mid`). Nil when PushFire did not send the notification.
    public let messageId: String?

    /// True when PushFire sent the notification.
    public var isPushFireNotification: Bool { messageId != nil }

    public init(link: URL?, data: [AnyHashable: Any], messageId: String?) {
        self.link = link
        self.data = data
        self.messageId = messageId
    }
}
