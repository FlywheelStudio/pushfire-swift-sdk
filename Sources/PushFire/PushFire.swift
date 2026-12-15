import Foundation
import PushFireAnalyticsCore
import UserNotifications

/// The PushFire SDK.
///
/// Configure once at launch, then use `PushFire.shared` for everything else.
///
/// ```swift
/// try await PushFire.configure(PushFireConfiguration(apiKey: "pf_pk_your_public_key"))
/// try await PushFire.shared.login(externalId: "user_123", name: "Jane")
/// ```
public final class PushFire: Sendable {
    /// This SDK's version, matching the released git tag.
    public static let sdkVersion = "0.5.0"

    private let core: PushFireCore

    private init(core: PushFireCore) {
        self.core = core
    }

    // MARK: - Singleton

    private static let lock = NSLock()
    nonisolated(unsafe) private static var instance: PushFire?
    /// The in-flight (or completed) configuration. Concurrent `configure()` callers
    /// await this same task rather than each building and starting their own core
    /// against the same `UserDefaults` suite — the same coalescing pattern
    /// `DeviceService.registerDevice()` uses for registration. A sequential second
    /// `configure()` call sees this already set and returns the first instance without
    /// starting a second core, which also avoids a wasted device registration.
    nonisolated(unsafe) private static var configureTask: Task<PushFire, any Error>?

    /// Configures the SDK and registers this device.
    ///
    /// Call once, before using `shared`. Calling it again while already configured is a
    /// no-op.
    ///
    /// - Parameters:
    ///   - configuration: API key and options.
    ///   - authProvider: Optional. Supply `FirebaseAuthProvider` or `SupabaseAuthProvider`
    ///     to log subscribers in and out automatically from your auth state.
    ///   - pushTokenProvider: Optional. Supply your own push-token acquisition instead of
    ///     the default FirebaseMessaging-backed implementation.
    public static func configure(
        _ configuration: PushFireConfiguration,
        authProvider: (any AuthProvider)? = nil,
        pushTokenProvider: (any PushTokenProvider)? = nil
    ) async throws {
        try configuration.validate()
        if configuration.trackNotificationOpens {
            installNotificationOpenTracking()
        }

        let task = lock.withLock { () -> Task<PushFire, any Error> in
            if let existing = Self.configureTask {
                return existing
            }
            let newTask = Task<PushFire, any Error> {
                let core = PushFireCore.live(
                    config: configuration,
                    authProvider: authProvider,
                    pushTokenProvider: pushTokenProvider
                )
                await core.start()
                let pushFire = PushFire(core: core)
                await install(pushFire)
                return pushFire
            }
            Self.configureTask = newTask
            return newTask
        }

        _ = try await task.value
    }

    /// The configured SDK instance.
    ///
    /// - Throws: `PushFireError.notInitialized` if `configure` has not completed.
    public static var shared: PushFire {
        get throws {
            guard let instance = lock.withLock({ Self.instance }) else {
                throw PushFireError.notInitialized
            }
            return instance
        }
    }

    /// Whether `configure` has completed.
    public static var isConfigured: Bool {
        lock.withLock { Self.instance != nil }
    }

    /// Stops the SDK's observers and releases the instance.
    ///
    /// `configure(_:authProvider:pushTokenProvider:)` and `shutdown()` must not be called
    /// concurrently. Sequential use is safe. Calling them concurrently can leave the SDK
    /// reporting itself configured while its background observers are stopped.
    public static func shutdown() async {
        let existing = lock.withLock { () -> Task<PushFire, any Error>? in
            let existing = Self.configureTask
            Self.configureTask = nil
            Self.instance = nil
            Self.openedMessageIds.removeAll()
            Self.deliveredMessageIds.removeAll()
            return existing
        }

        guard let existing else { return }
        if let pushFire = try? await existing.value {
            await pushFire.core.shutdown()
        }
    }

    /// Installs a core built with test doubles.
    ///
    /// Deliberately does not shut down an existing instance first, so tests can verify
    /// that configuring twice is a no-op. Call `shutdown()` explicitly to reset.
    static func configureForTesting(core: PushFireCore) async {
        let (task, isWinner) = lock.withLock { () -> (Task<PushFire, any Error>, Bool) in
            if let existing = Self.configureTask {
                return (existing, false)
            }
            let newTask = Task<PushFire, any Error> {
                await core.start()
                let pushFire = PushFire(core: core)
                await install(pushFire)
                return pushFire
            }
            Self.configureTask = newTask
            return (newTask, true)
        }

        if !isWinner {
            // Someone else already configured. Shut down the core we were handed
            // instead of leaking it or starting it needlessly.
            await core.shutdown()
        }
        _ = try? await task.value
    }

    // MARK: - Configuration

    /// The configuration this instance was built with.
    ///
    /// Useful for reading back the resolved `baseURL` or `timeout` when diagnosing an
    /// integration. The Flutter SDK exposes the same thing as
    /// `PushFireSDK.instance.config`.
    ///
    /// Printing this never reveals the API key — every printing path redacts it. Reading
    /// `.apiKey` directly does return it in full, so anything linked into the same
    /// process can read the project key off this. In-process secrets are extractable
    /// regardless; this is a note about what the redaction does and does not buy.
    public var configuration: PushFireConfiguration { core.config }

    // MARK: - Subscribers

    /// Logs a subscriber in, creating them if they do not exist.
    ///
    /// - Parameters:
    ///   - externalId: Your user id.
    ///   - identityHash: The identity hash for `externalId`, computed on your server as
    ///     HMAC-SHA256 of the external id with the project's identity secret, as 64 hex
    ///     characters. Required when the project has identity verification on. The SDK
    ///     stores it in the Keychain and sends it as `X-PushFire-Identity-Hash` on every
    ///     call for this subscriber until logout. Pass nil to reuse a hash stored for the
    ///     same `externalId`. Never ship the identity secret in the app. See
    ///     https://www.pushfire.app/docs/guides/identity-verification.
    /// - Throws: `PushFireError.identityVerificationRequired` or
    ///   `.identityVerificationFailed` when the API refuses the identity. The SDK does
    ///   not retry them. `PushFireError.configuration` when `identityHash` is not 64 hex
    ///   characters.
    @discardableResult
    public func login(
        externalId: String,
        identityHash: String? = nil,
        name: String? = nil,
        email: String? = nil,
        phone: String? = nil,
        metadata: [String: JSONValue]? = nil
    ) async throws -> Subscriber {
        try await core.login(
            externalId: externalId,
            identityHash: identityHash,
            name: name,
            email: email,
            phone: phone,
            metadata: metadata
        )
    }

    /// Updates the logged-in subscriber. `externalId` cannot be changed.
    @discardableResult
    public func updateSubscriber(
        name: String? = nil,
        email: String? = nil,
        phone: String? = nil,
        metadata: [String: JSONValue]? = nil
    ) async throws -> Subscriber {
        try await core.updateSubscriber(
            name: name,
            email: email,
            phone: phone,
            metadata: metadata
        )
    }

    /// Stores a new identity hash without a new login.
    ///
    /// Use it after you rotate the identity secret, or to give an auth provider
    /// (`FirebaseAuthProvider`, `SupabaseAuthProvider`) the hash before it logs the user
    /// in. Later calls for that subscriber send this hash.
    ///
    /// - Parameters:
    ///   - hash: The new hash, 64 hex characters. Nil removes the stored hash.
    ///   - externalId: The user the hash was issued for. Nil means the logged-in
    ///     subscriber.
    /// - Throws: `PushFireError.subscriber` when `externalId` is nil and no subscriber is
    ///   logged in. `PushFireError.configuration` when `hash` is not 64 hex characters.
    public func setIdentityHash(_ hash: String?, externalId: String? = nil) async throws {
        try await core.setIdentityHash(hash, externalId: externalId)
    }

    /// Logs the current subscriber out.
    public func logout() async throws {
        try await core.logout()
    }

    /// The logged-in subscriber, read from local storage.
    public var currentSubscriber: Subscriber? {
        get async { await core.currentSubscriber() }
    }

    /// Whether a subscriber is logged in.
    public var isSubscriberLoggedIn: Bool {
        get async { await core.isSubscriberLoggedIn() }
    }

    /// The PushFire subscriber id, if logged in.
    public func subscriberId() async -> String? {
        await core.subscriberId()
    }

    // MARK: - Tags

    @discardableResult
    public func addTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await core.addTag(tagId, value: value)
    }

    @discardableResult
    public func updateTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await core.updateTag(tagId, value: value)
    }

    public func removeTag(_ tagId: String) async throws {
        try await core.removeTag(tagId)
    }

    /// Adds a tag to the logged-in subscriber, naming the tag by its key instead of its id.
    ///
    /// A tag key is the readable name you gave the tag in the console, unique per project,
    /// for example `plan`. You do not need to look up the tag's id first.
    ///
    /// - Throws: `PushFireError.tag` when no subscriber is logged in.
    ///   `PushFireError.configuration` when `key` is empty or longer than 64 characters.
    ///   `PushFireError.api` when the API refuses the call, for example for an unknown key.
    public func addTag(key: String, value: String) async throws {
        try await core.addTag(key: key, value: value)
    }

    /// Changes the value of a tag on the logged-in subscriber, naming the tag by its key.
    public func updateTag(key: String, value: String) async throws {
        try await core.updateTag(key: key, value: value)
    }

    /// Removes a tag from the logged-in subscriber, naming the tag by its key.
    public func removeTag(key: String) async throws {
        try await core.removeTag(key: key)
    }

    /// Adds several tags in order, reporting successes and failures separately.
    @discardableResult
    public func addTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await core.addTags(tags)
    }

    @discardableResult
    public func updateTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await core.updateTags(tags)
    }

    @discardableResult
    public func removeTags(_ tagIds: [String]) async throws -> BulkTagResult {
        try await core.removeTags(tagIds)
    }

    // MARK: - Workflows

    /// Runs a workflow. Pass `at:` to schedule it instead of running immediately.
    ///
    /// Deprecated: create-workflow-execution needs the secret key, which must never ship
    /// in an app. Call it from your server. Removal comes in the next major version.
    @available(
        *, deprecated,
        message:
            "Starting a workflow needs the secret key (pf_sk_). Call create-workflow-execution from your server."
    )
    @discardableResult
    public func runWorkflow(
        _ workflowId: String,
        for target: WorkflowRunTarget,
        at date: Date? = nil
    ) async throws -> WorkflowExecutionResponse {
        try await core.runWorkflow(workflowId, target: target, at: date)
    }

    /// Sends a fully-formed workflow execution request.
    ///
    /// `runWorkflow(_:for:at:)` covers the common cases. This is the escape hatch for a
    /// request built directly, and the counterpart to the Flutter SDK's
    /// `createWorkflowExecution`. Without it `WorkflowExecutionRequest` is public but
    /// unreachable, and any future request field not expressible through
    /// `WorkflowRunTarget`/`at:` would have no caller.
    ///
    /// Deprecated for the same reason as `runWorkflow(_:for:at:)`.
    @available(
        *, deprecated,
        message:
            "Starting a workflow needs the secret key (pf_sk_). Call create-workflow-execution from your server."
    )
    @discardableResult
    public func createWorkflowExecution(
        _ request: WorkflowExecutionRequest
    ) async throws -> WorkflowExecutionResponse {
        try await core.createWorkflowExecution(request)
    }

    // MARK: - Notifications

    /// Prompts for the notification permission. Returns whether it was granted.
    @discardableResult
    public func requestNotificationPermission() async throws -> Bool {
        try await core.requestNotificationPermission()
    }

    /// The OS permission state and the PushFire preference.
    public func notificationStatus() async -> NotificationStatus {
        await core.notificationStatus()
    }

    /// Turns PushFire notifications on or off for this device.
    ///
    /// This is separate from the OS permission: enabling while the OS permission is
    /// denied returns `.systemPermissionDenied` and changes nothing.
    @discardableResult
    public func setNotificationEnabled(_ enabled: Bool) async throws -> SetNotificationResult {
        try await core.setNotificationEnabled(enabled)
    }

    /// Re-checks the OS permission and syncs any change to PushFire.
    ///
    /// The SDK does this automatically when the app returns to the foreground. Call it to
    /// force an immediate sync — typically right after the user comes back from
    /// `openNotificationSettings()`.
    @discardableResult
    public func syncNotificationPermission() async -> NotificationStatus {
        await core.syncNotificationPermission()
    }

    /// Opens this app's page in Settings so the user can grant the permission manually.
    ///
    /// Useful once the permission is permanently denied and
    /// `requestNotificationPermission()` no longer shows a prompt.
    @discardableResult
    public func openNotificationSettings() async -> Bool {
        await core.openNotificationSettings()
    }

    // MARK: - Device and events

    /// The registered device, if registration has completed.
    public var currentDevice: Device? {
        get async { await core.currentDevice() }
    }

    /// The PushFire device id, if registered.
    public func deviceId() async -> String? {
        await core.deviceId()
    }

    /// A stream of SDK events. Each call returns an independent stream.
    public var events: AsyncStream<PushFireEvent> {
        get async { await core.eventStream() }
    }

    /// Logs out and clears all local SDK state.
    public func reset() async throws {
        try await core.reset()
    }

    // MARK: - Notification taps

    /// Handles a tap on a notification: reports `opened` to PushFire and returns the push
    /// link and the data.
    ///
    /// Call it from your `UNUserNotificationCenterDelegate` to get the link. The SDK does
    /// not open the link: your app decides what to do. With
    /// `PushFireConfiguration.trackNotificationOpens` on (the default), the SDK already
    /// records the `opened` receipt for the tap; this call then does not count it again.
    ///
    /// ```swift
    /// func userNotificationCenter(
    ///     _ center: UNUserNotificationCenter,
    ///     didReceive response: UNNotificationResponse
    /// ) async {
    ///     guard let opened = PushFire.notificationOpened(from: response) else { return }
    ///     if let link = opened.link {
    ///         await UIApplication.shared.open(link)  // or route inside your app
    ///     }
    /// }
    /// ```
    ///
    /// Static, and safe to call before `configure` completes: a tap that starts the app
    /// reaches the delegate first. The `opened` receipt waits and goes out when the SDK is
    /// ready. It returns at once and never throws. The receipt is sent only for a push that
    /// PushFire sent (it carries `pf_mid`), and only when the project has push analytics on.
    ///
    /// - Returns: Nil for the dismiss action (`UNNotificationDismissActionIdentifier`).
    ///   Otherwise the link and the data, also for a notification PushFire did not send
    ///   (`messageId` is then nil).
    public static func notificationOpened(
        from response: UNNotificationResponse
    ) -> PushFireNotificationOpened? {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else {
            return nil
        }
        return notificationOpened(userInfo: response.notification.request.content.userInfo)
    }

    /// Handles a tap from the notification's `userInfo`. Use it when your code has the
    /// payload and not the `UNNotificationResponse`. Same behavior as
    /// `notificationOpened(from:)`.
    @discardableResult
    public static func notificationOpened(
        userInfo: [AnyHashable: Any]
    ) -> PushFireNotificationOpened {
        recordMessageEvent(.opened, userInfo: userInfo)
        return PushFireNotificationOpened(
            link: PushPayload.link(from: userInfo),
            data: userInfo,
            messageId: PushPayload.messageId(from: userInfo)
        )
    }

    // MARK: - Push delivery

    /// Reports `delivered` for a push your app received. Returns at once and never throws.
    ///
    /// You rarely need it. With `PushFireConfiguration.trackNotificationOpens` on (the
    /// default), the SDK already reports every push iOS shows in the foreground through
    /// your `userNotificationCenter(_:willPresent:withCompletionHandler:)`. When your
    /// notification delegate has no `willPresent`, iOS sends a foreground push to
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` instead: call it
    /// there. It also counts a data push, should you send one (PushFire does not send data
    /// pushes today):
    ///
    /// ```swift
    /// func application(
    ///     _ application: UIApplication,
    ///     didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    /// ) async -> UIBackgroundFetchResult {
    ///     PushFire.notificationReceived(userInfo: userInfo)
    ///     return .noData
    /// }
    /// ```
    ///
    /// Each message is reported delivered one time: a second call for the same push, and a
    /// push the Notification Service Extension already reported (with the same
    /// `PushFireConfiguration.appGroup`), send nothing. Safe to call before `configure`
    /// completes. Does nothing for a push PushFire did not send (no `pf_mid`).
    public static func notificationReceived(userInfo: [AnyHashable: Any]) {
        recordMessageEvent(.delivered, userInfo: userInfo)
    }

    // MARK: - Push receipts

    /// Puts the tap proxy in front of the app's notification delegate. On the main thread
    /// it runs before `configure` reaches its first `await`, so a tap that starts the app
    /// finds the proxy when `configure` runs during launch.
    private static func installNotificationOpenTracking() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { NotificationOpenTracker.installOnCurrentCenter() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { NotificationOpenTracker.installOnCurrentCenter() }
            }
        }
    }

    /// Message ids already recorded as opened in this process. One tap reaches both the
    /// tap proxy and the app's own `notificationOpened(from:)` call: count it once.
    nonisolated(unsafe) private static var openedMessageIds = Set<String>()

    /// Message ids already recorded as delivered in this process. One push can reach both
    /// the proxy's `willPresent` and the app's own `notificationReceived(userInfo:)` call.
    nonisolated(unsafe) private static var deliveredMessageIds = Set<String>()

    /// Forgets the opened and delivered message ids. For tests.
    static func resetOpenedMessageIds() {
        lock.withLock {
            openedMessageIds.removeAll()
            deliveredMessageIds.removeAll()
        }
    }

    /// Events handled before `configure` completed. A tap that starts the app reaches the
    /// notification delegate before the SDK is ready, so the event waits here.
    nonisolated(unsafe) private static var eventsBeforeConfigure = MessageEventQueue()

    /// Makes the instance available and records the events that waited for it.
    private static func install(_ pushFire: PushFire) async {
        let waiting = lock.withLock { () -> [MessageEvent] in
            Self.instance = pushFire
            let waiting = eventsBeforeConfigure.events
            eventsBeforeConfigure.removeAll()
            return waiting
        }
        if !waiting.isEmpty {
            await pushFire.core.recordMessageEvents(waiting)
        }
    }

    /// Queues a push receipt for a PushFire payload and returns at once. Returns false for
    /// a payload without a PushFire message id (`pf_mid`).
    @discardableResult
    static func recordMessageEvent(
        _ type: MessageEvent.Kind,
        userInfo: [AnyHashable: Any]
    ) -> Bool {
        guard let messageId = PushPayload.messageId(from: userInfo) else { return false }
        let event = MessageEvent(
            messageId: messageId,
            type: type,
            occurredAt: Date(),
            origin: .app
        )
        let (configured, isDuplicate) = lock.withLock { () -> (PushFire?, Bool) in
            switch type {
            case .opened:
                if !openedMessageIds.insert(messageId).inserted { return (nil, true) }
            case .delivered:
                if !deliveredMessageIds.insert(messageId).inserted { return (nil, true) }
            }
            if let instance = Self.instance { return (instance, false) }
            eventsBeforeConfigure.append(event)
            return (nil, false)
        }
        guard !isDuplicate else { return true }
        if let configured {
            Task { await configured.core.recordMessageEvents([event]) }
        }
        return true
    }
}
