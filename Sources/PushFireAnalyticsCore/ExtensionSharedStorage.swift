import Foundation

/// What the notification extension needs to call the PushFire API. The app writes it to
/// the App Group container; the extension reads it.
package struct ExtensionSharedConfig: Codable, Sendable, Equatable {
    package let apiKey: String
    package let baseURL: URL
    package let deviceId: String?

    package init(apiKey: String, baseURL: URL, deviceId: String?) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.deviceId = deviceId
    }
}

/// The App Group `UserDefaults` that the app and the notification extension share.
///
/// The extension is a separate process, so this is the only channel between the two.
package struct ExtensionSharedStorage: Sendable {
    package static let configKey = "pushfire_extension_config"
    package static let pendingEventsKey = "pushfire_extension_pending_events"

    // `UserDefaults` is thread-safe but not marked `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults

    /// Returns nil when the system cannot open the suite.
    package init?(appGroup: String) {
        guard !appGroup.isEmpty, let defaults = UserDefaults(suiteName: appGroup) else {
            return nil
        }
        self.defaults = defaults
    }

    // MARK: - Config

    package func readConfig() -> ExtensionSharedConfig? {
        guard let data = defaults.data(forKey: Self.configKey) else { return nil }
        return try? JSONDecoder().decode(ExtensionSharedConfig.self, from: data)
    }

    /// Writes the config when it differs from the stored one.
    package func writeConfig(_ config: ExtensionSharedConfig) {
        guard readConfig() != config, let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: Self.configKey)
    }

    // MARK: - Events the extension could not send

    /// Keeps an event for the app to send. The extension calls this when its request fails.
    package func appendPendingEvent(_ event: MessageEvent) {
        var queue = MessageEventQueue(encoded: defaults.string(forKey: Self.pendingEventsKey))
        guard queue.append(event), let encoded = queue.encoded() else { return }
        defaults.set(encoded, forKey: Self.pendingEventsKey)
    }

    /// Returns the kept events and removes them. The app calls this before it sends.
    package func drainPendingEvents() -> [MessageEvent] {
        guard let encoded = defaults.string(forKey: Self.pendingEventsKey) else { return [] }
        defaults.removeObject(forKey: Self.pendingEventsKey)
        return MessageEventQueue(encoded: encoded).events
    }

    // MARK: - Delivered message ids

    package static let deliveredMessageIdsKey = "pushfire_delivered_message_ids"
    /// The newest ids kept. A push is reported within seconds, so a short list is enough.
    package static let deliveredMessageIdsCapacity = 100

    /// Claims the `delivered` receipt of a message for this process. Returns false when
    /// the app or the extension already claimed it, so each message is reported delivered
    /// one time.
    ///
    /// The extension runs before iOS shows the push, so for a push shown in the foreground
    /// the extension claims first and the app skips. Not atomic across processes: in a
    /// rare race both send, and the backend keeps the first receipt.
    package func claimDelivery(of messageId: String) -> Bool {
        var ids = defaults.stringArray(forKey: Self.deliveredMessageIdsKey) ?? []
        guard !ids.contains(messageId) else { return false }
        ids.append(messageId)
        if ids.count > Self.deliveredMessageIdsCapacity {
            ids.removeFirst(ids.count - Self.deliveredMessageIdsCapacity)
        }
        defaults.set(ids, forKey: Self.deliveredMessageIdsKey)
        return true
    }
}
