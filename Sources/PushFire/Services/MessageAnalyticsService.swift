import Foundation
import PushFireAnalyticsCore

/// Reports push opens and deliveries to `track-message-events` (backend decision 049).
///
/// Events go to a persistent queue first, then to the backend in one request.
///
/// - `403 feature_disabled` is normal (push analytics is off for the project): the queue
///   is dropped and the SDK sends nothing more until the next launch. No error reaches the
///   app. The backend still records the capabilities, so they count as reported.
/// - A network error, 408, 429 or 5xx keeps the events for the next launch or the next
///   return to the foreground.
/// - Any other 4xx (a bad body, a bad key, a missing function answering 404) fails the same
///   way on every retry: the batch is dropped and the SDK stops until the next launch. The
///   endpoint never answers 404 for a message id, so there is no 404 retry loop.
actor MessageAnalyticsService {
    private let apiClient: APIClient
    private let config: PushFireConfiguration
    private let store: any KeyValueStore
    /// The App Group storage shared with the notification extension, when the app set
    /// `PushFireConfiguration.appGroup`.
    private let sharedStorage: ExtensionSharedStorage?
    /// Whether the app bundle contains a Notification Service Extension. Nil turns the
    /// capabilities report off.
    private let hasNotificationExtension: Bool?
    private let deviceId: @Sendable () async -> String?
    private let logger: PushFireLogger

    private var queue: MessageEventQueue
    /// Set when the backend says push analytics is off for the project, or refuses the
    /// request for good. Not persisted: the next launch tries again.
    private var isDisabled = false
    private var isFlushing = false
    private var flushRequested = false

    init(
        apiClient: APIClient,
        config: PushFireConfiguration,
        store: any KeyValueStore,
        sharedStorage: ExtensionSharedStorage?,
        hasNotificationExtension: Bool?,
        deviceId: @escaping @Sendable () async -> String?,
        logger: PushFireLogger
    ) {
        self.apiClient = apiClient
        self.config = config
        self.store = store
        self.sharedStorage = sharedStorage
        self.hasNotificationExtension = hasNotificationExtension
        self.deviceId = deviceId
        self.logger = logger
        self.queue = MessageEventQueue(encoded: store.string(forKey: StorageKey.messageEventQueue))
    }

    /// The events not sent yet.
    var pendingEvents: [MessageEvent] { queue.events }

    // MARK: - Recording

    /// Adds events to the queue, then sends the queue.
    func record(_ events: [MessageEvent]) async {
        guard !isDisabled else {
            logger.info("Push analytics is off for this project - event dropped")
            return
        }
        var added = false
        for event in events where isFirstReport(of: event) && queue.append(event) {
            added = true
        }
        guard added else { return }
        persist()
        await flush()
    }

    /// False for a `delivered` event of the app when the notification extension (or an
    /// earlier call in the app) already claimed the message in the App Group. Without an
    /// App Group there is nothing to compare, and the backend keeps the first receipt.
    private func isFirstReport(of event: MessageEvent) -> Bool {
        guard event.type == .delivered, event.origin == .app, let sharedStorage else {
            return true
        }
        guard sharedStorage.claimDelivery(of: event.messageId) else {
            logger.info("Push \(event.messageId) already reported as delivered - skipped")
            return false
        }
        return true
    }

    // MARK: - Sending

    /// Sends the queue and, when it changed, the capabilities of this installation.
    ///
    /// Concurrent calls join the one in progress, which then runs one more pass.
    func flush() async {
        guard !isDisabled else { return }
        if isFlushing {
            flushRequested = true
            return
        }
        isFlushing = true
        defer { isFlushing = false }

        var hasMore = true
        while hasMore {
            flushRequested = false
            hasMore = await sendNextBatch() && (!queue.isEmpty || flushRequested)
        }
    }

    /// Sends one request. Returns false when the loop must stop.
    private func sendNextBatch() async -> Bool {
        let currentDeviceId = await deviceId()
        syncSharedConfig(deviceId: currentDeviceId)
        absorbExtensionEvents()

        let batch = queue.nextBatch()
        let report = capabilitiesToReport(deviceId: currentDeviceId)
        guard !batch.isEmpty || report != nil else { return false }

        do {
            try await apiClient.send(
                .trackMessageEvents,
                body: TrackMessageEventsBody(
                    deviceId: currentDeviceId,
                    capabilities: report?.capabilities,
                    events: batch
                )
            )
        } catch {
            if Self.isFeatureDisabled(error) {
                logger.info("Push analytics is off for this project - queue dropped")
                isDisabled = true
                queue.removeAll()
                persist()
                _ = sharedStorage?.drainPendingEvents()
                // The backend records capabilities while the flag is off (decision 049).
                if let report {
                    store.setString(report.marker, forKey: StorageKey.reportedCapabilities)
                }
            } else if Self.isPermanentFailure(error) {
                logger.warning(
                    "The API refused the push analytics events - dropped, and no more "
                        + "reports until the next launch", error)
                isDisabled = true
                queue.remove(batch)
                persist()
            } else {
                logger.warning("Could not send push analytics events - kept for later", error)
            }
            return false
        }

        queue.remove(batch)
        persist()
        if let report {
            store.setString(report.marker, forKey: StorageKey.reportedCapabilities)
        }
        return true
    }

    /// A reply that a retry cannot change: a 4xx other than 408 and 429.
    private static func isPermanentFailure(_ error: any Error) -> Bool {
        guard case PushFireError.api(_, _, let statusCode?, _) = error else { return false }
        return (400..<500).contains(statusCode)
            && !TrackMessageEventsRequest.isRetryable(statusCode: statusCode)
    }

    private static func isFeatureDisabled(_ error: any Error) -> Bool {
        guard case PushFireError.api(_, let code, let statusCode, let body) = error else {
            return false
        }
        if statusCode == 403, code == "feature_disabled" { return true }
        return TrackMessageEventsRequest.isFeatureDisabled(
            statusCode: statusCode,
            body: body.map { Data($0.utf8) }
        )
    }

    // MARK: - Capabilities

    /// The capabilities to send, or nil when the backend already has this value for this
    /// device. The marker records what was sent and for which device.
    private func capabilitiesToReport(
        deviceId: String?
    ) -> (capabilities: MessageCapabilities, marker: String)? {
        guard let hasNotificationExtension, let deviceId else { return nil }
        let marker = "\(deviceId)|\(hasNotificationExtension)"
        guard store.string(forKey: StorageKey.reportedCapabilities) != marker else { return nil }
        return (MessageCapabilities(notificationExtension: hasNotificationExtension), marker)
    }

    // MARK: - Notification extension

    /// Writes what the notification extension needs to the App Group container.
    func syncSharedConfig() async {
        syncSharedConfig(deviceId: await deviceId())
    }

    private func syncSharedConfig(deviceId: String?) {
        sharedStorage?.writeConfig(
            ExtensionSharedConfig(
                apiKey: config.apiKey,
                baseURL: config.baseURL,
                deviceId: deviceId
            )
        )
    }

    /// Moves the events the extension could not send into the queue.
    private func absorbExtensionEvents() {
        guard let pending = sharedStorage?.drainPendingEvents(), !pending.isEmpty else { return }
        for event in pending {
            queue.append(event)
        }
        persist()
    }

    // MARK: - Storage

    private func persist() {
        if queue.isEmpty {
            store.remove(forKey: StorageKey.messageEventQueue)
        } else if let encoded = queue.encoded() {
            store.setString(encoded, forKey: StorageKey.messageEventQueue)
        }
    }

    /// Removes the queue and the capabilities marker. Part of `PushFire.reset()`.
    func clear() async {
        queue.removeAll()
        persist()
        store.remove(forKey: StorageKey.reportedCapabilities)
        _ = sharedStorage?.drainPendingEvents()
        await syncSharedConfig()
    }
}
