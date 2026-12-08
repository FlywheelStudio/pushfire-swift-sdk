import Foundation

/// One push analytics event, in the wire format of `track-message-events`.
package struct MessageEvent: Codable, Sendable, Hashable {
    package enum Kind: String, Codable, Sendable {
        case opened
        case delivered
    }

    package enum Origin: String, Codable, Sendable {
        case app
        case `extension`
    }

    /// The `pf_mid` value from the push payload.
    package let messageId: String
    package let type: Kind
    /// ISO-8601, UTC.
    package let occurredAt: String
    package let origin: Origin

    package init(messageId: String, type: Kind, occurredAt: Date, origin: Origin) {
        self.messageId = messageId
        self.type = type
        self.occurredAt = Self.timestamp(occurredAt)
        self.origin = origin
    }

    /// Formats a date the way the backend expects it: `2026-12-02T10:00:00Z`.
    package static func timestamp(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Two events with the same message and type are the same event. The backend records
    /// only the first one, so the SDK does not send the second.
    package func isDuplicate(of other: MessageEvent) -> Bool {
        messageId == other.messageId && type == other.type
    }
}

/// What this installation can report. Stored on the device row.
package struct MessageCapabilities: Encodable, Sendable, Equatable {
    package let pushAnalytics: Bool
    package let notificationExtension: Bool

    package init(pushAnalytics: Bool = true, notificationExtension: Bool) {
        self.pushAnalytics = pushAnalytics
        self.notificationExtension = notificationExtension
    }
}

/// The `data` object of a `track-message-events` request. Nil fields are left out.
package struct TrackMessageEventsBody: Encodable, Sendable {
    package let deviceId: String?
    package let capabilities: MessageCapabilities?
    package let events: [MessageEvent]

    package init(deviceId: String?, capabilities: MessageCapabilities?, events: [MessageEvent]) {
        self.deviceId = deviceId
        self.capabilities = capabilities
        self.events = events
    }
}
