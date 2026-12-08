import Foundation

/// A duration in milliseconds for the APNs poll loop.
///
/// This predates the package's iOS 16 floor: it was originally a stand-in for
/// `Duration` (Swift's standard type, iOS 16+) before the floor was raised. It is kept
/// as-is because it works and there's no value in churning it: a minimal type exposing
/// only the `.milliseconds(_:)` factory the poll loop needs, so call sites read the
/// same as they would with `Duration`.
struct PollInterval: Sendable, Equatable {
    let nanoseconds: UInt64

    static func milliseconds(_ value: Int) -> PollInterval {
        PollInterval(nanoseconds: UInt64(value) * 1_000_000)
    }
}

/// The result of a manual `requestNotificationPermission()` call: whether the OS
/// permission was granted, and the device registration it produced, if any.
struct NotificationPermissionRequest: Sendable {
    let granted: Bool
    let device: Device?
}

/// The device that register-device returned after update-device refused a new push token
/// with 409 `device_token_exists` (decision 005). `PushFireCore` hands it to
/// `SubscriberService.reconcileAdoptedDevice(_:)` after the registration ends.
struct AdoptedDevice: Sendable, Equatable {
    let deviceId: String
    /// The subscriber the server has for that device. It can be another app user.
    let subscriberId: String?
    /// The session generation read before register-device went out.
    let generation: Int
}

/// Registers this device with PushFire and keeps its notification state in sync.
actor DeviceService {
    private let apiClient: APIClient
    private let config: PushFireConfiguration
    private let store: any KeyValueStore
    private let deviceInfo: any DeviceInfoProvider
    private let permissions: any NotificationPermissionProvider
    private let tokens: any PushTokenProvider
    private let logger: PushFireLogger
    private let apnsPollInterval: PollInterval
    private let apnsPollAttempts: Int
    /// How the poll loop waits between checks. Injectable only so a test can count the
    /// gaps: the number of sleeps is what makes the window 5.0s rather than 5.5s, and it
    /// is not observable from the number of token checks.
    private let sleeper: @Sendable (PollInterval) async -> Void

    /// How long a late APNs token has to arrive, matched to the Flutter SDK.
    ///
    /// Flutter checks once, then retries up to 10 times with a 500ms delay before each
    /// retry — 11 checks, and 10 gaps totalling 5.0 seconds. Counting only the retries
    /// here would give a device on a slow network half a second less grace on iOS than
    /// the same device gets through the Flutter SDK.
    static let defaultAPNSPollInterval = PollInterval.milliseconds(500)
    static let defaultAPNSPollAttempts = 11
    /// The in-flight registration. Concurrent callers await this one rather than
    /// starting a second registration — the Swift equivalent of
    /// `PushFireCore.permissionCheck`, applied to `registerDevice()`. Without this,
    /// two concurrent calls can both observe no stored device id and both POST
    /// register-device, creating two device rows with one permanently orphaned.
    private var registrationTask: Task<Device?, any Error>?

    /// The longest time between two register-device calls. The backend marks a device
    /// whose push token fails as invalidated; register-device clears the mark, so a
    /// device that calls it daily is not purged as dead while the app is in use.
    static let reRegisterInterval: TimeInterval = 24 * 60 * 60
    /// The first wait after a failed device recovery. It doubles on each further
    /// failure, up to `maxRecoveryBackoff`.
    static let initialRecoveryBackoff: TimeInterval = 30
    static let maxRecoveryBackoff: TimeInterval = 60 * 60
    /// How far in the future a stored registration time may be before it counts as a
    /// clock change.
    static let futureTolerance: TimeInterval = 60
    /// The shortest time between two session pings. Every successful register-device
    /// and update-device call counts as one, because the server records an activity
    /// sample for each (at most one per UTC hour).
    static let sessionPingInterval: TimeInterval = 30 * 60

    private let now: @Sendable () -> Date
    private let recoveryDelay: PollInterval
    private var recoveryFailures = 0
    private var recoveryBlockedUntil: Date?

    /// Called after every successful register-device call with the subscriber id the
    /// server returned for this device, and the session generation read before the
    /// request went out. `PushFireCore` uses it to drop a cached subscriber that the device
    /// no longer belongs to. The observer runs inside a registration, so it must not wait
    /// for login, logout or the pending-logout retry: they wait for the registration.
    private var registeredSubscriberObserver: (@Sendable (String?, Int) async -> Void)?

    /// The subscriber session generation. Login and logout change it, so a register-device
    /// reply to a request sent before them is not used to clear the new session.
    private var sessionGeneration: @Sendable () async -> Int = { 0 }

    func setRegisteredSubscriberObserver(
        _ observer: (@Sendable (String?, Int) async -> Void)?
    ) {
        registeredSubscriberObserver = observer
    }

    func setSessionGeneration(_ provider: @escaping @Sendable () async -> Int) {
        sessionGeneration = provider
    }

    /// Push tokens that already had one 409 recovery in this session. A second 409 for the
    /// same token is not recovered again, so a recovery can never loop.
    private var tokenConflictAttempts: Set<String> = []
    private var adoptedDevice: AdoptedDevice?

    /// Returns the device adopted after a 409, once, and forgets it.
    func takeAdoptedDevice() -> AdoptedDevice? {
        defer { adoptedDevice = nil }
        return adoptedDevice
    }

    /// Waits for the registration in flight, if any. Never throws: the caller only needs
    /// the registration to be over.
    func waitForRegistration() async {
        if let running = registrationTask {
            _ = try? await running.value
        }
    }

    init(
        apiClient: APIClient,
        config: PushFireConfiguration,
        store: any KeyValueStore,
        deviceInfo: any DeviceInfoProvider,
        permissions: any NotificationPermissionProvider,
        tokens: any PushTokenProvider,
        logger: PushFireLogger,
        apnsPollInterval: PollInterval = DeviceService.defaultAPNSPollInterval,
        apnsPollAttempts: Int = DeviceService.defaultAPNSPollAttempts,
        sleeper: @escaping @Sendable (PollInterval) async -> Void = {
            try? await Task.sleep(nanoseconds: $0.nanoseconds)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        recoveryDelay: PollInterval = .milliseconds(1000)
    ) {
        self.now = now
        self.recoveryDelay = recoveryDelay
        self.apiClient = apiClient
        self.config = config
        self.store = store
        self.deviceInfo = deviceInfo
        self.permissions = permissions
        self.tokens = tokens
        self.logger = logger
        self.apnsPollInterval = apnsPollInterval
        self.apnsPollAttempts = apnsPollAttempts
        self.sleeper = sleeper
    }

    /// Registers the device, or updates it if something changed.
    ///
    /// Returns nil when no push token is available yet. This is not an error: on iOS the
    /// APNs token arrives asynchronously, and the token-refresh stream re-drives
    /// registration once it lands.
    @discardableResult
    func registerDevice() async throws -> Device? {
        if let existing = registrationTask {
            return try await existing.value
        }

        let task = Task { try await self.performRegistration() }
        registrationTask = task
        defer { registrationTask = nil }
        return try await task.value
    }

    private func performRegistration() async throws -> Device? {
        logger.info("Starting device registration")

        guard let fcmToken = await resolveToken() else {
            logger.warning(
                "No push token available - skipping registration. "
                    + "The device will register once the token arrives."
            )
            return nil
        }

        let info = await deviceInfo.deviceInfo()
        let osPermission = await permissions.authorizationStatus().isEnabled
        let savedPreference = store.bool(forKey: StorageKey.notificationPreference)
        let effectiveEnabled = osPermission && (savedPreference ?? true)

        let device = Device(
            fcmToken: fcmToken,
            os: info.os,
            osVersion: info.osVersion,
            language: info.language,
            manufacturer: info.manufacturer,
            model: info.model,
            appVersion: info.appVersion,
            pushNotificationEnabled: effectiveEnabled,
            timezone: info.timezone
        )

        let existingId = store.string(forKey: StorageKey.deviceId)
        let lastToken = store.string(forKey: StorageKey.fcmToken)
        let lastPermission = store.bool(forKey: StorageKey.lastPermissionStatus)

        var registered: Device
        if let existingId {
            if lastToken == fcmToken {
                var calledRegister = false
                // Compare raw OS permission against raw OS permission. The Dart compares
                // the saved raw value against the *effective* value, so a device whose
                // developer turned notifications off PATCHes on every launch forever.
                if let lastPermission, lastPermission != osPermission {
                    logger.info("Permission status changed - updating device \(existingId)")
                    (registered, calledRegister) = try await updateRecoveringInPlace(
                        device.with(id: existingId))
                } else {
                    logger.info("Device already registered with id \(existingId)")
                    registered = device.with(id: existingId)
                }
                // Daily re-register: register-device is idempotent for the same token and
                // clears the server's invalidated mark. Only when the token is unchanged:
                // a POST with a new token would create a second device row.
                if !calledRegister && isRegistrationDue() {
                    logger.info("Daily device re-registration is due")
                    registered = try await create(device)
                }
            } else {
                logger.info("Push token changed - updating device \(existingId)")
                do {
                    (registered, _) = try await updateRecoveringInPlace(
                        device.with(id: existingId))
                } catch let error as PushFireError where error.isDeviceTokenExists {
                    registered = try await adoptDevice(holding: fcmToken, device, original: error)
                }
            }
        } else {
            logger.info("Registering new device")
            registered = try await create(device)
            // Write the default preference on first registration only. A recovery also
            // lands here, and must keep an existing opt-out.
            if savedPreference == nil {
                store.setBool(true, forKey: StorageKey.notificationPreference)
            }
        }

        guard let id = registered.id else {
            throw PushFireError.device("Device registration returned no device id")
        }

        store.setString(id, forKey: StorageKey.deviceId)
        store.setString(fcmToken, forKey: StorageKey.fcmToken)
        // The raw OS permission, not the effective value.
        store.setBool(osPermission, forKey: StorageKey.lastPermissionStatus)

        logger.info("Device registration completed: \(id)")
        return registered
    }

    /// The stored device id, if this device has been registered.
    func deviceId() -> String? {
        store.string(forKey: StorageKey.deviceId)
    }

    /// Clears all device state from local storage.
    func clearDeviceData() {
        store.remove(forKey: StorageKey.deviceId)
        store.remove(forKey: StorageKey.fcmToken)
        store.remove(forKey: StorageKey.lastPermissionStatus)
        store.remove(forKey: StorageKey.notificationPreference)
        store.remove(forKey: StorageKey.lastRegisteredAt)
        store.remove(forKey: StorageKey.lastDeviceActivityAt)
        logger.info("Device data cleared")
    }

    // MARK: - Permission sync

    /// Re-checks the OS permission and syncs any change to PushFire.
    ///
    /// Returns the re-registered device when the server was updated, nil otherwise.
    /// Never throws: this runs on app foreground where there is no caller to handle a
    /// failure, and a failed sync must simply be retried on the next resume.
    func checkAndHandlePermissionStatusChange() async -> Device? {
        let current = await permissions.authorizationStatus().isEnabled

        guard let last = store.bool(forKey: StorageKey.lastPermissionStatus) else {
            store.setBool(current, forKey: StorageKey.lastPermissionStatus)
            return nil
        }

        guard last != current else { return nil }

        // Deliberately do NOT persist the new status here. registerDevice() compares the
        // incoming value against the saved last-known status to decide whether to PATCH;
        // writing it up front makes registerDevice() see "no change" and silently skip
        // the update, and also suppresses retries, because a failed sync would still have
        // advanced the saved status.

        if !current {
            logger.info("OS notification permission revoked - updating server to disabled")
            return try? await registerDevice()
        }

        let preference = store.bool(forKey: StorageKey.notificationPreference) ?? true
        if preference {
            logger.info("OS notification permission re-granted - restoring")
            return try? await registerDevice()
        }

        // The developer opted out, so leave the server alone — but acknowledge the OS
        // change so it is not re-detected on every resume.
        store.setBool(current, forKey: StorageKey.lastPermissionStatus)
        logger.info("OS permission re-granted but preference is disabled - not restoring")
        return nil
    }

    // MARK: - Preference

    /// Sets whether this device should receive PushFire notifications.
    ///
    /// This is a PushFire-level preference, distinct from the OS permission.
    func setNotificationEnabled(_ enabled: Bool) async throws -> SetNotificationResult {
        logger.info("Setting notification enabled: \(enabled)")

        if enabled {
            let osPermission = await permissions.authorizationStatus().isEnabled
            guard osPermission else {
                logger.warning("Cannot enable notifications - OS permission is denied")
                return .systemPermissionDenied
            }
        }

        if store.bool(forKey: StorageKey.notificationPreference) == enabled {
            logger.info("Notification preference already \(enabled) - nothing to do")
            return .success
        }

        guard let deviceId = store.string(forKey: StorageKey.deviceId) else {
            throw PushFireError.device(
                "Cannot set notification preference - no device registered"
            )
        }
        guard let fcmToken = store.string(forKey: StorageKey.fcmToken) else {
            throw PushFireError.device(
                "Cannot set notification preference - no push token available"
            )
        }

        let info = await deviceInfo.deviceInfo()
        let device = Device(
            id: deviceId,
            fcmToken: fcmToken,
            os: info.os,
            osVersion: info.osVersion,
            language: info.language,
            manufacturer: info.manufacturer,
            model: info.model,
            appVersion: info.appVersion,
            pushNotificationEnabled: enabled,
            timezone: info.timezone
        )

        do {
            try await update(device)
        } catch let error as PushFireError where error.isDeviceNotFound {
            logger.warning("Device \(deviceId) not found on the server - re-registering")
            // One retry, with the new id.
            try await recoverAndRetry(error) { [self] recovered in
                try await self.update(device.with(id: recovered.id))
            }
        }

        // Persist only after the server confirms, so a failed PATCH cannot leave local
        // and remote disagreeing.
        store.setBool(enabled, forKey: StorageKey.notificationPreference)

        logger.info("Notification preference updated to \(enabled)")
        return .success
    }

    /// The OS permission state and the PushFire preference.
    /// Does not require a registered device.
    func notificationStatus() async -> NotificationStatus {
        NotificationStatus(
            isPermissionGranted: await permissions.authorizationStatus().isEnabled,
            isEnabled: store.bool(forKey: StorageKey.notificationPreference) ?? true
        )
    }

    /// Prompts for the notification permission, re-registering the device if granted.
    ///
    /// Returns the re-registered device alongside the granted flag so the caller can
    /// update its own state from this single registration, rather than re-registering
    /// a second time itself (which would re-run the APNs poll and FCM token fetch).
    @discardableResult
    func requestNotificationPermission() async throws -> NotificationPermissionRequest {
        logger.info("Manually requesting notification permission")
        let status = await permissions.requestAuthorization(provisional: false)
        let granted = status.isEnabled

        var device: Device?
        if granted {
            logger.info("Permission granted - re-registering device")
            device = try await registerDevice()
        }

        return NotificationPermissionRequest(granted: granted, device: device)
    }

    /// Opens this app's page in Settings so the user can grant the permission manually.
    func openNotificationSettings() async -> Bool {
        await permissions.openSettings()
    }

    // MARK: - Server calls

    /// Whether register-device is due: never called, called more than
    /// `reRegisterInterval` ago, or the stored time is in the future (the clock moved
    /// back) or unreadable.
    func isRegistrationDue() -> Bool {
        guard let last = storedDate(forKey: StorageKey.lastRegisteredAt) else { return true }
        let current = now()
        // A time more than a minute ahead means the clock moved back: re-register.
        if last.timeIntervalSince(current) > Self.futureTolerance { return true }
        return current.timeIntervalSince(last) >= Self.reRegisterInterval
    }

    /// Whether a session ping is due: no register-device or update-device call in the
    /// last `sessionPingInterval`. A stored time more than a minute in the future (the
    /// clock moved back) does not count.
    func isSessionPingDue() -> Bool {
        let current = now()
        let recent = [StorageKey.lastRegisteredAt, StorageKey.lastDeviceActivityAt]
            .compactMap { storedDate(forKey: $0) }
            .filter { $0.timeIntervalSince(current) <= Self.futureTolerance }
        guard let last = recent.max() else { return true }
        return current.timeIntervalSince(last) >= Self.sessionPingInterval
    }

    // MARK: - Session ping

    /// Sends `{id, timezone}` to update-device so the server records an activity
    /// sample (Optimal delivery learns each subscriber's best hour from these). At most
    /// once per `sessionPingInterval`, counting every register-device and update-device
    /// call. Skips when no device is registered or a registration is in flight.
    ///
    /// Never throws: it runs when the app becomes active, where there is no caller to
    /// handle a failure. A failure is logged at debug level and retried on a later
    /// foreground. It does not recover a deleted device; the daily re-register does.
    func sendSessionPingIfDue() async {
        guard registrationTask == nil else { return }
        guard let deviceId = store.string(forKey: StorageKey.deviceId) else { return }
        guard isSessionPingDue() else { return }

        // Stamp before the call: a failing ping must not retry on every foreground.
        stamp(StorageKey.lastDeviceActivityAt)

        // Only the id and the time zone. update-device PATCH is a partial update, so the
        // server keeps the other fields. A full body would carry the stored token: if a
        // token-refresh PATCH is still in flight and the ping lands last, the server would
        // keep the old token (issue #16, case 4).
        let info = await deviceInfo.deviceInfo()
        do {
            try await apiClient.send(
                .updateDevice,
                body: SessionPingBody(id: deviceId, timezone: info.timezone)
            )
            stamp(StorageKey.lastDeviceActivityAt)
            logger.debug("Session ping sent for device \(deviceId)")
        } catch {
            logger.debug("Session ping failed", error)
        }
    }

    /// The session ping body: `{id, timezone}`. A nil time zone is left out.
    private struct SessionPingBody: Encodable {
        let id: String
        let timezone: String?
    }

    /// A time stored as milliseconds since the epoch, or nil if absent or unreadable.
    private func storedDate(forKey key: String) -> Date? {
        guard let raw = store.string(forKey: key), let millis = Int64(raw) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
    }

    /// Stores the current time as milliseconds since the epoch.
    private func stamp(_ key: String) {
        let millis = Int64((now().timeIntervalSince1970 * 1000).rounded(.down))
        store.setString(String(millis), forKey: key)
    }

    /// Registers the device with register-device and records the time.
    ///
    /// The server answers with the device id and the id of the subscriber the device
    /// belongs to. For a known token it returns the existing ids.
    private func create(_ device: Device) async throws -> Device {
        // Read before the request: a login or logout during the request makes the
        // reply's subscriber stale.
        let generation = await sessionGeneration()
        let (registered, subscriberId) = try await register(device)
        await registeredSubscriberObserver?(subscriberId, generation)
        return registered
    }

    /// POST register-device and record the time. Returns the device with its id, and the
    /// subscriber id the server returned. Does not call the observer.
    private func register(_ device: Device) async throws -> (Device, String?) {
        let response: IdentifierResponse = try await apiClient.send(
            .registerDevice,
            body: device.withoutId
        )
        guard let id = response.resolvedDeviceId else {
            throw PushFireError.device(
                "Device registration succeeded but no device id was returned"
            )
        }
        stamp(StorageKey.lastRegisteredAt)
        return (device.with(id: id), response.subscriberId ?? response.data?.subscriberId)
    }

    /// Recovers from 409 `device_token_exists` on update-device (decision 005, option A).
    ///
    /// Another device row in the project has the new token, so update-device cannot move
    /// it to this row. register-device with the new token returns that row's id and its
    /// subscriber. The SDK adopts the row. It does not call the observer: the generic
    /// path would clear the cached subscriber and its hash before
    /// `SubscriberService.reconcileAdoptedDevice(_:)` can log in again.
    ///
    /// One attempt per token per session. A second 409 for the token throws `original`,
    /// and the SDK keeps the old token, as in 0.4.0.
    private func adoptDevice(
        holding token: String,
        _ device: Device,
        original: PushFireError
    ) async throws -> Device {
        guard tokenConflictAttempts.insert(token).inserted else {
            logger.warning(
                "update-device refused the new push token again (409 device_token_exists). "
                    + "The SDK keeps the old token for this session")
            throw original
        }
        logger.warning(
            "Another device in this project has the new push token "
                + "(409 device_token_exists) - registering it and adopting that device")
        let generation = await sessionGeneration()
        let (registered, subscriberId) = try await register(device)
        guard let id = registered.id else { throw original }
        adoptedDevice = AdoptedDevice(
            deviceId: id, subscriberId: subscriberId, generation: generation)
        return registered
    }

    // MARK: - Recovery

    /// Throws `original` while a recent recovery failure is backing off. Otherwise waits
    /// `recoveryDelay`.
    private func beginRecovery(_ original: PushFireError) async throws {
        if let blockedUntil = recoveryBlockedUntil, now() < blockedUntil {
            logger.warning("Device recovery skipped: backing off")
            throw original
        }
        if recoveryDelay.nanoseconds > 0 {
            await sleeper(recoveryDelay)
        }
    }

    private func recoverySucceeded() {
        recoveryFailures = 0
        recoveryBlockedUntil = nil
    }

    private func recoveryFailed() {
        recoveryFailures += 1
        let factor = pow(2.0, Double(min(recoveryFailures - 1, 16)))
        let wait = min(Self.initialRecoveryBackoff * factor, Self.maxRecoveryBackoff)
        recoveryBlockedUntil = now().addingTimeInterval(wait)
    }

    /// PATCH update-device. Inside a registration, recover from a 404 `device_not_found`
    /// without re-entering `registerDevice()` (that would await this registration and
    /// never finish): clear the id, call register-device, then retry the PATCH once with
    /// the new id. Returns whether register-device was called.
    private func updateRecoveringInPlace(_ device: Device) async throws -> (Device, Bool) {
        do {
            return (try await update(device), false)
        } catch let error as PushFireError where error.isDeviceNotFound {
            logger.warning("Device not found on the server - re-registering")
            try await beginRecovery(error)
            do {
                store.remove(forKey: StorageKey.deviceId)
                let registered = try await create(device)
                if let id = registered.id {
                    store.setString(id, forKey: StorageKey.deviceId)
                }
                let retried = try await update(registered)
                recoverySucceeded()
                return (retried, true)
            } catch {
                recoveryFailed()
                throw error
            }
        }
    }

    /// Recovers from a 404 `device_not_found` outside a registration (login, logout,
    /// notification preference): clears the stored device id, registers the device again
    /// with the current token, then runs `retry` once with the new device.
    ///
    /// At most one recovery per operation: `retry` must not recover again. If the
    /// registration or the retry fails, later recoveries back off exponentially and
    /// rethrow `original` in the meantime. The stored device id stays cleared, because the
    /// server said it does not exist; the next registration creates a new device.
    func recoverAndRetry<T: Sendable>(
        _ original: PushFireError,
        _ retry: @Sendable (Device) async throws -> T
    ) async throws -> T {
        try await beginRecovery(original)
        do {
            // A registration that started before this recovery read the rejected device
            // id and would write it back. Let it finish, then start a new one.
            await waitForRegistration()
            store.remove(forKey: StorageKey.deviceId)
            guard let device = try await registerDevice() else {
                throw original
            }
            let result = try await retry(device)
            recoverySucceeded()
            return result
        } catch let error as PushFireError where error.isIdentityVerificationError {
            // The device was registered again; the retry failed on identity, which a
            // new device cannot fix. Do not back off the next recovery for it.
            recoverySucceeded()
            throw error
        } catch {
            recoveryFailed()
            throw error
        }
    }

    @discardableResult
    private func update(_ device: Device) async throws -> Device {
        try await apiClient.send(.updateDevice, body: device)
        stamp(StorageKey.lastDeviceActivityAt)
        return device
    }

    // MARK: - Token acquisition

    private func resolveToken() async -> String? {
        if config.requestNotificationPermission {
            let status = await permissions.authorizationStatus()
            if status == .notDetermined {
                logger.info("Requesting notification permission")
                _ = await permissions.requestAuthorization(provisional: false)
            } else {
                logger.info(
                    "Notification permission already resolved: \(String(describing: status))")
                await permissions.registerForRemoteNotifications()
            }
        } else if config.registerWithoutPrompt {
            let status = await permissions.authorizationStatus()
            if status == .notDetermined {
                // Provisional authorization makes the OS register for remote
                // notifications — so an APNs token becomes available — without showing
                // the interruptive dialog. Only acts while the user has made no explicit
                // choice, so it never overrides an existing decision.
                logger.info("Requesting provisional authorization to trigger APNs registration")
                _ = await permissions.requestAuthorization(provisional: true)
            } else {
                await permissions.registerForRemoteNotifications()
            }
        }

        guard await waitForAPNSToken() != nil else {
            logger.warning("APNs token not available yet - skipping FCM token fetch")
            return nil
        }

        return await tokens.fcmToken()
    }

    /// Apple delivers the APNs token asynchronously after registration. Asking
    /// FirebaseMessaging for an FCM token before it lands fails, so poll first and give
    /// up quietly if it never arrives (simulator, offline, or registration never fired).
    private func waitForAPNSToken() async -> String? {
        for attempt in 0..<apnsPollAttempts {
            if let token = await tokens.apnsToken() {
                return token
            }
            // No sleep after the last check: N checks must span N-1 gaps, or the window
            // silently grows past the 5.0s the Flutter SDK allows. The check count alone
            // does not reveal that, which is why `sleeper` is injectable.
            if attempt < apnsPollAttempts - 1 {
                await sleeper(apnsPollInterval)
            }
        }
        return nil
    }
}

extension Device {
    /// This device with no id: the body register-device expects.
    fileprivate var withoutId: Device {
        Device(
            fcmToken: fcmToken,
            os: os,
            osVersion: osVersion,
            language: language,
            manufacturer: manufacturer,
            model: model,
            appVersion: appVersion,
            pushNotificationEnabled: pushNotificationEnabled,
            timezone: timezone
        )
    }
}
