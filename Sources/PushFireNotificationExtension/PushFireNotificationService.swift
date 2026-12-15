import Foundation
import PushFireAnalyticsCore
import UserNotifications

/// Reports push delivery to PushFire from a Notification Service Extension.
///
/// Use it when your app already has a notification service extension. Call
/// `reportDelivery(of:appGroup:apiKey:baseURL:timeout:)` in `didReceive(_:withContentHandler:)`,
/// then call the content handler yourself:
///
/// ```swift
/// import PushFireNotificationExtension
/// import UserNotifications
///
/// final class NotificationService: UNNotificationServiceExtension {
///     override func didReceive(
///         _ request: UNNotificationRequest,
///         withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
///     ) {
///         PushFireDelivery.reportDelivery(of: request, appGroup: "group.com.example.app") {
///             contentHandler(request.content)  // or your changed content
///         }
///     }
/// }
/// ```
///
/// Use the callback form from `didReceive`. In Swift 6 a `Task` there cannot capture the
/// request and the content handler, because they are not `Sendable`. The `async` form is
/// for code that is already async.
///
/// Without an extension of your own, subclass `PushFireNotificationService` instead.
public enum PushFireDelivery {
    /// The default and the longest useful wait, in seconds, for the report.
    public static let defaultTimeout: TimeInterval = 3

    /// Reports `delivered` for a PushFire push. Does nothing for a push that PushFire did
    /// not send, or when there is no API key.
    ///
    /// Never throws, and returns within about `timeout` seconds also when the network is
    /// slow or down, so your extension can always call its content handler. A failed
    /// report is kept in the App Group for the app to send later. When the project has
    /// push analytics off (`403 feature_disabled`), the event is dropped and the extension
    /// process sends no more reports.
    ///
    /// - Parameters:
    ///   - request: The request iOS passed to `didReceive(_:withContentHandler:)`.
    ///   - appGroup: The App Group you pass to `PushFireConfiguration(appGroup:)` in the
    ///     app. The app shares the API key, the base URL and the device id there.
    ///   - apiKey: Your public key, when the extension has no App Group. Wins over the
    ///     shared value.
    ///   - baseURL: Only for a base URL that is not the default and not shared.
    ///   - timeout: Seconds. Defaults to 3.
    public static func reportDelivery(
        of request: UNNotificationRequest,
        appGroup: String?,
        apiKey: String? = nil,
        baseURL: URL? = nil,
        timeout: TimeInterval = defaultTimeout
    ) async {
        await report(
            request,
            storage: appGroup.flatMap { ExtensionSharedStorage(appGroup: $0) },
            apiKey: apiKey,
            baseURL: baseURL,
            timeout: timeout,
            transport: URLSessionDeliveryTransport()
        )
    }

    /// Reports `delivered` for a PushFire push, then calls `completion` one time.
    ///
    /// Returns at once. `completion` runs after the report, within about `timeout` seconds,
    /// also when the push is not from PushFire, when there is no API key, or when the
    /// network is down. Call the content handler in it.
    ///
    /// Same parameters as the `async` form.
    public static func reportDelivery(
        of request: UNNotificationRequest,
        appGroup: String?,
        apiKey: String? = nil,
        baseURL: URL? = nil,
        timeout: TimeInterval = defaultTimeout,
        completion: @escaping () -> Void
    ) {
        report(
            messageId: PushPayload.messageId(from: request.content.userInfo),
            storage: appGroup.flatMap { ExtensionSharedStorage(appGroup: $0) },
            apiKey: apiKey,
            baseURL: baseURL,
            timeout: timeout,
            transport: URLSessionDeliveryTransport(),
            session: .shared,
            completion: completion
        )
    }

    /// The testable core of the callback form.
    static func report(
        messageId: String?,
        storage: ExtensionSharedStorage?,
        apiKey: String?,
        baseURL: URL?,
        timeout: TimeInterval,
        transport: any DeliveryTransport,
        session: DeliverySession,
        completion: @escaping () -> Void
    ) {
        let done = OneTimeCompletion(completion)
        guard let messageId else {
            done.call()
            return
        }
        Task {
            await report(
                messageId: messageId, storage: storage, apiKey: apiKey, baseURL: baseURL,
                timeout: timeout, transport: transport, session: session)
            done.call()
        }
    }

    /// The testable core of `reportDelivery`.
    @discardableResult
    static func report(
        _ request: UNNotificationRequest,
        storage: ExtensionSharedStorage?,
        apiKey: String?,
        baseURL: URL?,
        timeout: TimeInterval,
        transport: any DeliveryTransport,
        session: DeliverySession = .shared
    ) async -> DeliveryReporter.Outcome? {
        guard let messageId = PushPayload.messageId(from: request.content.userInfo) else {
            return nil
        }
        return await report(
            messageId: messageId, storage: storage, apiKey: apiKey, baseURL: baseURL,
            timeout: timeout, transport: transport, session: session)
    }

    /// Reports `delivered` for one message id. Nil when there is no API key.
    @discardableResult
    static func report(
        messageId: String,
        storage: ExtensionSharedStorage?,
        apiKey: String?,
        baseURL: URL?,
        timeout: TimeInterval,
        transport: any DeliveryTransport,
        session: DeliverySession
    ) async -> DeliveryReporter.Outcome? {
        guard
            let target = DeliveryReporter.target(
                apiKey: apiKey, baseURL: baseURL, storage: storage)
        else { return nil }
        guard !session.isDisabled else { return .skipped }
        // The app reports `delivered` for a push it receives in the foreground. Whichever
        // process claims the message first reports it.
        if let storage, !storage.claimDelivery(of: messageId) {
            return .alreadyReported
        }

        let event = MessageEvent(
            messageId: messageId,
            type: .delivered,
            occurredAt: Date(),
            origin: .extension
        )
        let reporter = DeliveryReporter(
            transport: transport, storage: storage, timeout: timeout, session: session)
        return await reporter.report(event, to: target)
    }
}

/// The base class for a Notification Service Extension that reports push delivery to
/// PushFire.
///
/// iOS runs the extension for each push that carries `mutable-content: 1`, also when the
/// app is closed. PushFire sets it on every push. The extension reports `delivered` for a
/// PushFire push, then shows the notification. The content handler is always called, once:
/// after the report, or when iOS says time is up. A failed report never blocks or drops
/// the notification.
///
/// Subclass it in the extension target. The subclass is the whole file:
///
/// ```swift
/// import PushFireNotificationExtension
///
/// final class NotificationService: PushFireNotificationService {
///     override var appGroup: String? { "group.com.example.app" }
/// }
/// ```
///
/// Pass the same App Group to `PushFireConfiguration(appGroup:)` in the app. The app
/// writes the API key and the base URL to the group container, and the extension reads
/// them. Without an App Group, override `apiKey` (and `baseURL` when it is not the
/// default).
///
/// If your app already has an extension, call `PushFireDelivery.reportDelivery` from it
/// instead.
///
/// This target uses only extension-safe API. It does not link Firebase.
open class PushFireNotificationService: UNNotificationServiceExtension {
    /// The Info.plist key the default `appGroup` reads.
    public static let appGroupInfoPlistKey = "PushFireAppGroup"

    /// The App Group identifier the app passes to `PushFireConfiguration(appGroup:)`.
    ///
    /// The default reads the `PushFireAppGroup` key of the extension's Info.plist.
    open var appGroup: String? {
        infoBundle.object(forInfoDictionaryKey: Self.appGroupInfoPlistKey) as? String
    }

    /// The PushFire public key. Override it when the extension has no App Group. A value
    /// here wins over the one the app shares.
    open var apiKey: String? { nil }

    /// The PushFire API base URL. Override it only for a base URL that is not the default
    /// and that the app does not share through the App Group.
    open var baseURL: URL? { nil }

    /// The longest time, in seconds, the report can delay the notification. Default 3.
    open var deliveryReportTimeout: TimeInterval { PushFireDelivery.defaultTimeout }

    /// Test seams. Production code does not set them.
    var transport: any DeliveryTransport = URLSessionDeliveryTransport()
    var storageOverride: ExtensionSharedStorage?
    var session: DeliverySession = .shared
    var infoBundle: Bundle = .main

    private let delivery = PendingDelivery()

    public override init() {
        super.init()
    }

    open override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let delivery = self.delivery
        delivery.begin(content: request.content, handler: contentHandler)

        let storage = sharedStorage()
        guard let messageId = PushPayload.messageId(from: request.content.userInfo),
            reportTarget(storage: storage) != nil
        else {
            // Not a PushFire push, or no API key: show the notification unchanged.
            delivery.finish()
            return
        }

        let apiKey = self.apiKey
        let baseURL = self.baseURL
        let timeout = deliveryReportTimeout
        let transport = self.transport
        let session = self.session
        Task {
            await PushFireDelivery.report(
                messageId: messageId,
                storage: storage,
                apiKey: apiKey,
                baseURL: baseURL,
                timeout: timeout,
                transport: transport,
                session: session
            )
            delivery.finish()
        }
    }

    open override func serviceExtensionTimeWillExpire() {
        delivery.finish()
    }

    // MARK: - Config

    private func sharedStorage() -> ExtensionSharedStorage? {
        if let storageOverride { return storageOverride }
        guard let appGroup else { return nil }
        return ExtensionSharedStorage(appGroup: appGroup)
    }

    /// The API key and base URL to use: the subclass's values first, then the values the
    /// app shared, then the default base URL. Nil when there is no API key.
    func reportTarget(storage: ExtensionSharedStorage?) -> DeliveryReporter.Target? {
        DeliveryReporter.target(apiKey: apiKey, baseURL: baseURL, storage: storage)
    }
}

/// Holds the system's content handler and calls it one time only.
///
/// The report task and `serviceExtensionTimeWillExpire` can both finish the delivery, on
/// different threads. iOS expects one call.
private final class PendingDelivery: @unchecked Sendable {
    private typealias Handler = (UNNotificationContent) -> Void

    private let lock = NSLock()
    private var handler: Handler?
    private var content: UNNotificationContent?

    func begin(content: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        // A delivery that is still open must not lose its notification.
        finish()
        lock.withLock {
            self.content = content
            self.handler = handler
        }
    }

    func finish() {
        let pending = lock.withLock { () -> (Handler, UNNotificationContent)? in
            guard let handler, let content else { return nil }
            self.handler = nil
            self.content = nil
            return (handler, content)
        }
        if let (handler, content) = pending {
            handler(content)
        }
    }
}

/// Holds a completion that is not `Sendable` and calls it one time only.
private final class OneTimeCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (() -> Void)?

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func call() {
        let pending = lock.withLock { () -> (() -> Void)? in
            defer { completion = nil }
            return completion
        }
        pending?()
    }
}
