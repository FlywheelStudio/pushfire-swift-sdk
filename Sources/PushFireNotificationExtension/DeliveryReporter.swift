import Foundation
import PushFireAnalyticsCore

/// Sends one HTTP request. Injected so tests do not need a network.
protocol DeliveryTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

/// The live transport. It builds a session for each request and releases it after,
/// because a notification extension handles one notification and then stops.
struct URLSessionDeliveryTransport: DeliveryTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        // `timeoutIntervalForResource` is a wall-clock limit for the whole request, so a
        // slow server cannot hold the notification back past the timeout.
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// State that lasts as long as the extension process.
final class DeliverySession: @unchecked Sendable {
    static let shared = DeliverySession()

    private let lock = NSLock()
    private var disabled = false

    /// True after the backend answered `403 feature_disabled` in this process. Later
    /// pushes send nothing until iOS starts a new extension process.
    var isDisabled: Bool { lock.withLock { disabled } }

    func disable() { lock.withLock { disabled = true } }
}

/// Reports a `delivered` event from the notification extension.
struct DeliveryReporter: Sendable {
    /// Where the extension sends the event.
    struct Target: Sendable, Equatable {
        let apiKey: String
        let baseURL: URL
        let deviceId: String?
    }

    enum Outcome: Sendable, Equatable {
        case sent
        /// Push analytics is off for the project. The event is dropped, and the process
        /// sends nothing more.
        case featureDisabled
        /// Push analytics was already off in this process. No request.
        case skipped
        /// The app already reported this message as delivered. No request.
        case alreadyReported
        /// The request failed. The event is kept for the app when storage is available.
        case failed
        /// The API refused the request for a reason a retry cannot fix. Dropped.
        case rejected
    }

    let transport: any DeliveryTransport
    /// The App Group storage, when the extension has one.
    let storage: ExtensionSharedStorage?
    let timeout: TimeInterval
    var session: DeliverySession = .shared

    /// The API key and base URL to use: the explicit values first, then the values the app
    /// shared, then the default base URL. Nil when there is no API key.
    static func target(
        apiKey: String?,
        baseURL: URL?,
        storage: ExtensionSharedStorage?
    ) -> Target? {
        let shared = storage?.readConfig()
        guard let key = apiKey ?? shared?.apiKey, !key.isEmpty else { return nil }
        return Target(
            apiKey: key,
            baseURL: baseURL ?? shared?.baseURL ?? TrackMessageEventsRequest.defaultBaseURL,
            deviceId: shared?.deviceId
        )
    }

    /// Never throws: a failed report must not affect the notification.
    @discardableResult
    func report(_ event: MessageEvent, to target: Target) async -> Outcome {
        guard !session.isDisabled else { return .skipped }
        do {
            let request = try TrackMessageEventsRequest.make(
                baseURL: target.baseURL,
                apiKey: target.apiKey,
                body: TrackMessageEventsBody(
                    deviceId: target.deviceId,
                    capabilities: nil,
                    events: [event]
                ),
                timeout: timeout
            )
            let (data, statusCode) = try await transport.send(request)
            if (200..<300).contains(statusCode) {
                return .sent
            }
            if TrackMessageEventsRequest.isFeatureDisabled(statusCode: statusCode, body: data) {
                session.disable()
                return .featureDisabled
            }
            if !TrackMessageEventsRequest.isRetryable(statusCode: statusCode) {
                return .rejected
            }
        } catch {
            // Fall through: a network failure or a timeout.
        }
        storage?.appendPendingEvent(event)
        return .failed
    }
}
