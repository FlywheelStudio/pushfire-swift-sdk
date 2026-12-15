import Foundation
import PushFireAnalyticsCore

/// Holds the SDK's services and state, and owns the background observers.
actor PushFireCore {
    let config: PushFireConfiguration

    private let deviceService: DeviceService
    private let subscriberService: SubscriberService
    private let tagService: TagService
    private let workflowService: WorkflowService
    private let messageAnalytics: MessageAnalyticsService
    private let broadcaster = EventBroadcaster()
    private let tokens: any PushTokenProvider
    private let lifecycle: any AppLifecycleObserver
    private let authProvider: (any AuthProvider)?
    private let logger: PushFireLogger
    /// Retained so `shutdown()` can release it. A `URLSession` outlives the objects that
    /// use it until explicitly invalidated.
    private let transport: any HTTPTransport

    private var device: Device?
    private var observers: [Task<Void, Never>] = []
    /// The in-flight permission check. Concurrent callers await this one rather than
    /// starting a second check — the Swift equivalent of the Dart's `_isCheckingPermission`
    /// flag, without the race.
    private var permissionCheck: Task<Device?, Never>?

    init(
        config: PushFireConfiguration,
        transport: any HTTPTransport,
        store: any KeyValueStore,
        secureStore: any SecureStore,
        deviceInfo: any DeviceInfoProvider,
        permissions: any NotificationPermissionProvider,
        tokens: any PushTokenProvider,
        lifecycle: any AppLifecycleObserver,
        authProvider: (any AuthProvider)?,
        // Nil turns the capabilities report off. Tests that do not exercise push analytics
        // leave it nil, so their request counts stay exact.
        hasNotificationExtension: Bool? = nil,
        sharedStorage: ExtensionSharedStorage? = nil,
        // Deliberately the same constants `DeviceService` defaults to, not copies of the
        // numbers. Duplicating the literals here made this the value production actually
        // used while a test could only pin the other one, so the poll window could drift
        // back with the suite still green.
        apnsPollInterval: PollInterval = DeviceService.defaultAPNSPollInterval,
        apnsPollAttempts: Int = DeviceService.defaultAPNSPollAttempts,
        logSink: any LogSink = OSLogSink()
    ) {
        let logger = PushFireLogger(enabled: config.enableLogging, sink: logSink)
        let apiClient = APIClient(config: config, transport: transport, logger: logger)

        self.config = config
        self.logger = logger
        self.tokens = tokens
        self.lifecycle = lifecycle
        self.authProvider = authProvider
        self.transport = transport

        self.deviceService = DeviceService(
            apiClient: apiClient,
            config: config,
            store: store,
            deviceInfo: deviceInfo,
            permissions: permissions,
            tokens: tokens,
            logger: logger,
            apnsPollInterval: apnsPollInterval,
            apnsPollAttempts: apnsPollAttempts
        )
        self.subscriberService = SubscriberService(
            apiClient: apiClient,
            deviceService: deviceService,
            store: store,
            secureStore: secureStore,
            logger: logger
        )
        self.tagService = TagService(
            apiClient: apiClient,
            subscriberService: subscriberService,
            logger: logger
        )
        self.workflowService = WorkflowService(apiClient: apiClient, logger: logger)
        self.messageAnalytics = MessageAnalyticsService(
            apiClient: apiClient,
            config: config,
            store: store,
            sharedStorage: sharedStorage,
            hasNotificationExtension: hasNotificationExtension,
            deviceId: { [deviceService] in await deviceService.deviceId() },
            logger: logger
        )
    }

    /// Builds a core wired to the live platform implementations.
    ///
    /// A static factory rather than a delegating initialiser: `self.init` delegation is
    /// not available in an actor.
    static func live(
        config: PushFireConfiguration,
        authProvider: (any AuthProvider)?,
        pushTokenProvider: (any PushTokenProvider)? = nil
    ) -> PushFireCore {
        PushFireCore(
            config: config,
            transport: URLSessionTransport(timeout: config.timeout),
            store: UserDefaultsStore(suiteName: config.userDefaultsSuiteName),
            secureStore: KeychainStore(suiteName: config.userDefaultsSuiteName),
            deviceInfo: SystemDeviceInfoProvider(),
            permissions: UserNotificationsPermissionProvider(),
            tokens: pushTokenProvider ?? FirebasePushTokenProvider(),
            lifecycle: NotificationCenterLifecycleObserver(),
            authProvider: authProvider,
            hasNotificationExtension: NotificationExtensionDetector.hasNotificationServiceExtension(
                plugInsURL: Bundle.main.builtInPlugInsURL
            ),
            sharedStorage: config.appGroup.flatMap { ExtensionSharedStorage(appGroup: $0) }
        )
    }

    // MARK: - Lifecycle

    /// Registers the device and starts the background observers.
    func start() async {
        await observeRegisteredSubscriber()
        // Before registration, so the notification extension has the API key also when
        // registration fails.
        await messageAnalytics.syncSharedConfig()
        await autoRegisterDevice()
        observeTokenRefresh()
        observeForeground()
        observeAuth()
        // A cold launch is an app open too, and the first didBecomeActive can fire
        // before the foreground observer is listening. Off the critical path, so a slow
        // ping never holds up configure; shutdown() cancels it with the observers.
        observers.append(
            Task { [deviceService, subscriberService] in
                // A logout that failed in an earlier session (issue #16, case 2).
                await subscriberService.retryPendingLogout()
                await deviceService.sendSessionPingIfDue()
            }
        )
        // Push receipts a previous launch could not send, and the capabilities report.
        // A task of its own: a slow network must not delay `configure`.
        observers.append(
            Task { [messageAnalytics] in
                await messageAnalytics.flush()
            }
        )
    }

    /// Cancels the observers and closes the event stream.
    func shutdown() async {
        for observer in observers {
            observer.cancel()
        }
        observers.removeAll()
        permissionCheck?.cancel()
        permissionCheck = nil
        await broadcaster.finish()
        // Cancels in-flight requests and releases the session, mirroring the Flutter
        // SDK's dispose() closing its http client.
        transport.close()
        logger.info("SDK shut down")
    }

    /// Clears a cached subscriber that register-device says this device no longer
    /// belongs to, and tells the app with `.subscriberLoggedOut`. A reply from before the
    /// latest login or logout is ignored. When the server still links the device to the
    /// subscriber of a failed logout, the logout is sent again.
    func observeRegisteredSubscriber() async {
        let subscriberService = self.subscriberService
        let broadcaster = self.broadcaster
        await deviceService.setSessionGeneration {
            await subscriberService.currentGeneration()
        }
        await deviceService.setRegisteredSubscriberObserver { subscriberId, generation in
            if await subscriberService.handleRegisteredSubscriber(
                subscriberId, requestGeneration: generation)
            {
                await broadcaster.emit(.subscriberLoggedOut)
            }
            if let subscriberId,
                await subscriberService.pendingLogoutSubscriberId() == subscriberId
            {
                // Not awaited: this runs inside a registration, and the retry waits for
                // the session queue, which can wait for the registration.
                Task { await subscriberService.retryPendingLogout() }
            }
        }
    }

    private func autoRegisterDevice() async {
        do {
            if let registered = try await deviceService.registerDevice() {
                device = registered
                await broadcaster.emit(.deviceRegistered(registered))
            }
        } catch {
            // Registration failing must not stop the SDK from working; the token-refresh
            // and foreground observers will retry.
            logger.warning("Device auto-registration failed", error)
        }
        await reconcileAdoptedDevice()
    }

    /// After a registration that adopted another device row (409 `device_token_exists`,
    /// decision 005), logs the cached subscriber in again or detaches the device. Runs
    /// after the registration, never inside it: login and logout wait for it.
    private func reconcileAdoptedDevice() async {
        guard let adopted = await deviceService.takeAdoptedDevice() else { return }
        switch await subscriberService.reconcileAdoptedDevice(adopted) {
        case .loggedIn(let subscriber):
            await broadcaster.emit(.subscriberLoggedIn(subscriber))
        case .loggedOut:
            await broadcaster.emit(.subscriberLoggedOut)
        case .unchanged, .detached, .notDetached:
            break
        }
    }

    private func observeTokenRefresh() {
        let stream = tokens.tokenRefreshes
        observers.append(
            Task { [weak self] in
                for await token in stream {
                    guard let self else { return }
                    await self.handleTokenRefresh(token)
                }
            }
        )
    }

    private func handleTokenRefresh(_ token: String) async {
        logger.info("Push token refreshed")
        // Coalesced by the same permissionCheck guard as the foreground observer, but
        // deliberately does not emit: the registerDevice() below already emits
        // .deviceRegistered for this refresh. Emitting here too would produce two
        // events for one logical change whenever a token rotation coincides with a
        // permission change. The Flutter SDK emits exactly one.
        _ = await coalescedPermissionCheck()
        do {
            if let registered = try await deviceService.registerDevice() {
                device = registered
                await broadcaster.emit(.deviceRegistered(registered))
            }
            await broadcaster.emit(.pushTokenRefreshed(token))
            // The device can be registered for the first time here. The capabilities
            // report needs the device id.
            await messageAnalytics.flush()
        } catch {
            logger.warning("Could not update the device with the new push token", error)
        }
        await reconcileAdoptedDevice()
    }

    private func observeForeground() {
        let stream = lifecycle.didBecomeActive
        observers.append(
            Task { [weak self] in
                for await _ in stream {
                    guard let self else { return }
                    await self.handleForeground()
                }
            }
        )
    }

    /// Syncs the permission (and the daily re-register), then sends a session ping if no
    /// device call went out in the last 30 minutes. The ping lives here, not in the
    /// public `syncNotificationPermission()`, so an app calling that method gets no
    /// extra request.
    ///
    /// A device with no stored id registers first: its first registration failed or had
    /// no token (issue #16, case 3). Then a failed logout is sent again.
    private func handleForeground() async {
        if await deviceService.deviceId() == nil {
            await autoRegisterDevice()
        } else {
            _ = await syncNotificationPermission()
        }
        await subscriberService.retryPendingLogout()
        await deviceService.sendSessionPingIfDue()
        await messageAnalytics.flush()
    }

    private func observeAuth() {
        guard let authProvider else { return }
        let stream = authProvider.events
        observers.append(
            Task { [weak self] in
                for await event in stream {
                    guard let self else { return }
                    await self.handleAuthEvent(event)
                }
            }
        )
    }

    private func handleAuthEvent(_ event: AuthEvent) async {
        switch event {
        case .signedIn(let user):
            let current = await subscriberService.currentSubscriber()
            if current?.externalId == user.id {
                logger.info(
                    "Already logged in as \(user.id, privacy: .private) - skipping auto-login")
                return
            }
            // No identity hash here: login sends the hash stored for user.id, if the
            // app set one with setIdentityHash(_:externalId:).
            do {
                _ = try await login(
                    externalId: user.id,
                    name: user.name,
                    email: user.email,
                    phone: user.phone,
                    metadata: nil
                )
            } catch {
                logger.warning("Auto-login failed", error)
            }
        case .signedOut:
            do {
                try await logout()
            } catch {
                logger.warning("Auto-logout failed", error)
            }
        }
    }

    // MARK: - Events and state

    func eventStream() async -> AsyncStream<PushFireEvent> {
        await broadcaster.stream()
    }

    func currentDevice() -> Device? { device }

    func currentSubscriber() async -> Subscriber? {
        await subscriberService.currentSubscriber()
    }

    func isSubscriberLoggedIn() async -> Bool {
        await subscriberService.isLoggedIn()
    }

    func deviceId() async -> String? { await deviceService.deviceId() }

    func subscriberId() async -> String? { await subscriberService.subscriberId() }

    // MARK: - Subscribers

    @discardableResult
    func login(
        externalId: String,
        identityHash: String? = nil,
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        let subscriber = try await subscriberService.login(
            externalId: externalId,
            identityHash: identityHash,
            name: name,
            email: email,
            phone: phone,
            metadata: metadata
        )
        await broadcaster.emit(.subscriberLoggedIn(subscriber))
        return subscriber
    }

    @discardableResult
    func updateSubscriber(
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        try await subscriberService.updateSubscriber(
            name: name,
            email: email,
            phone: phone,
            metadata: metadata
        )
    }

    func setIdentityHash(_ hash: String?, externalId: String?) async throws {
        try await subscriberService.setIdentityHash(hash, externalId: externalId)
    }

    func logout() async throws {
        do {
            try await subscriberService.logout()
        } catch {
            // The service clears local state even when the server call fails, so mirror
            // that cleared session by emitting the event regardless. The error still
            // propagates.
            await broadcaster.emit(.subscriberLoggedOut)
            throw error
        }
        await broadcaster.emit(.subscriberLoggedOut)
    }

    // MARK: - Tags

    @discardableResult
    func addTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await tagService.addTag(tagId, value: value)
    }

    @discardableResult
    func updateTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await tagService.updateTag(tagId, value: value)
    }

    func removeTag(_ tagId: String) async throws {
        try await tagService.removeTag(tagId)
    }

    func addTag(key: String, value: String) async throws {
        try await tagService.addTag(key: key, value: value)
    }

    func updateTag(key: String, value: String) async throws {
        try await tagService.updateTag(key: key, value: value)
    }

    func removeTag(key: String) async throws {
        try await tagService.removeTag(key: key)
    }

    func addTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await tagService.addTags(tags)
    }

    func updateTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await tagService.updateTags(tags)
    }

    func removeTags(_ tagIds: [String]) async throws -> BulkTagResult {
        try await tagService.removeTags(tagIds)
    }

    // MARK: - Workflows

    @discardableResult
    func runWorkflow(
        _ workflowId: String,
        target: WorkflowRunTarget,
        at date: Date?
    ) async throws -> WorkflowExecutionResponse {
        try await workflowService.run(workflowId, target: target, at: date)
    }

    @discardableResult
    func createWorkflowExecution(
        _ request: WorkflowExecutionRequest
    ) async throws -> WorkflowExecutionResponse {
        try await workflowService.createWorkflowExecution(request)
    }

    // MARK: - Notifications

    func requestNotificationPermission() async throws -> Bool {
        let result = try await deviceService.requestNotificationPermission()
        if let registered = result.device {
            device = registered
            await broadcaster.emit(.deviceRegistered(registered))
        }
        await reconcileAdoptedDevice()
        return result.granted
    }

    func notificationStatus() async -> NotificationStatus {
        await deviceService.notificationStatus()
    }

    func setNotificationEnabled(_ enabled: Bool) async throws -> SetNotificationResult {
        let result = try await deviceService.setNotificationEnabled(enabled)
        if result == .success, let current = device {
            let updated = current.with(pushNotificationEnabled: enabled)
            device = updated
            await broadcaster.emit(.deviceRegistered(updated))
        }
        return result
    }

    /// Runs the permission check, coalescing concurrent callers, and updates `device`.
    ///
    /// Returns the refreshed device only to the caller that owns the check, so one
    /// permission change produces one state update no matter how many callers are
    /// waiting. Emits nothing — the caller decides whether this change warrants an
    /// event.
    private func coalescedPermissionCheck() async -> Device? {
        if let existing = permissionCheck {
            _ = await existing.value
            return nil
        }

        let task = Task { [deviceService] in
            await deviceService.checkAndHandlePermissionStatusChange()
        }
        permissionCheck = task
        let updated = await task.value
        permissionCheck = nil

        if let updated {
            device = updated
        }
        return updated
    }

    /// Re-checks the OS permission and syncs any change, then reports the current status.
    @discardableResult
    func syncNotificationPermission() async -> NotificationStatus {
        if let updated = await coalescedPermissionCheck() {
            await broadcaster.emit(.deviceRegistered(updated))
        } else if await deviceService.deviceId() != nil,
            await deviceService.isRegistrationDue()
        {
            // An app can stay alive for days. Run the daily re-register on foreground
            // too, not only at start and on token refresh.
            logger.info("Daily device re-registration is due on foreground")
            do {
                if let registered = try await deviceService.registerDevice() {
                    device = registered
                    await broadcaster.emit(.deviceRegistered(registered))
                }
            } catch {
                logger.warning("Daily device re-registration failed", error)
            }
        }
        await reconcileAdoptedDevice()
        return await deviceService.notificationStatus()
    }

    func openNotificationSettings() async -> Bool {
        await deviceService.openNotificationSettings()
    }

    // MARK: - Push analytics

    /// Queues push receipts and sends the queue.
    func recordMessageEvents(_ events: [MessageEvent]) async {
        await messageAnalytics.record(events)
    }

    /// Sends the queued push receipts.
    func flushMessageEvents() async {
        await messageAnalytics.flush()
    }

    func pendingMessageEvents() async -> [MessageEvent] {
        await messageAnalytics.pendingEvents
    }

    // MARK: - Reset

    /// Logs out and clears all local state.
    func reset() async throws {
        logger.info("Resetting SDK")
        if await subscriberService.isLoggedIn() {
            try? await logout()
        }
        // Unconditional: a stored subscriber with a nil id would survive the
        // `isLoggedIn()`-gated logout above, leaving data behind after a reset that
        // claims to clear all local state.
        await subscriberService.clearLocalData()
        await deviceService.clearDeviceData()
        await messageAnalytics.clear()
        device = nil
        logger.info("SDK reset completed")
    }
}
