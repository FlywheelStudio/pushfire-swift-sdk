import Foundation

/// Manages the subscriber session bound to this device.
actor SubscriberService {
    private let apiClient: APIClient
    private let deviceService: DeviceService
    private let store: any KeyValueStore
    /// Holds the identity hash. The Keychain in production, never `UserDefaults`.
    private let secureStore: any SecureStore
    private let logger: PushFireLogger

    /// Changes at the start and the end of each login and logout. A register-device reply
    /// to a request sent under an older generation says nothing about the current session,
    /// so its subscriber id is ignored (issue #16, case 1).
    private var generation = 0

    /// The last operation in the session queue. Login, logout and the pending-logout retry
    /// run one at a time. Without this, a retried logout for subscriber A could reach the
    /// server after a new login of A and end that new session.
    private var sessionTail: Task<Void, Never>?

    init(
        apiClient: APIClient,
        deviceService: DeviceService,
        store: any KeyValueStore,
        secureStore: any SecureStore,
        logger: PushFireLogger
    ) {
        self.apiClient = apiClient
        self.deviceService = deviceService
        self.store = store
        self.secureStore = secureStore
        self.logger = logger
    }

    // MARK: - Wire bodies

    private struct LoginBody: Encodable {
        let deviceId: String
        let externalId: String
        let name: String?
        let email: String?
        let phone: String?
        let metadata: [String: JSONValue]?
    }

    private struct UpdateBody: Encodable {
        let id: String
        let externalId: String
        let name: String?
        let email: String?
        let phone: String?
        let metadata: [String: JSONValue]?
    }

    private struct LogoutBody: Encodable {
        let deviceId: String
        let subscriberId: String
    }

    // MARK: - Session queue

    func currentGeneration() -> Int { generation }

    /// Runs `operation` after every earlier session operation has finished.
    ///
    /// An operation must not call `exclusive` again, and must not run inside a device
    /// registration: login and logout wait for the registration, so either would wait for
    /// itself.
    private func exclusive<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = sessionTail
        let task = Task<T, any Error> {
            await previous?.value
            return try await operation()
        }
        sessionTail = Task { _ = try? await task.value }
        return try await task.value
    }

    // MARK: - Session

    /// Logs a subscriber in, creating them if they do not exist.
    ///
    /// `identityHash` is sent as the identity hash and stored after a successful login.
    /// When it is nil, a stored hash for the same `externalId` is sent instead. A stored
    /// hash for another external id is never sent, and a successful login removes it.
    func login(
        externalId: String,
        identityHash: String? = nil,
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        let passedHash = try Self.validated(identityHash)
        return try await exclusive {
            try await self.loginLocked(
                externalId: externalId,
                passedHash: passedHash,
                name: name,
                email: email,
                phone: phone,
                metadata: metadata
            )
        }
    }

    private func loginLocked(
        externalId: String,
        passedHash: String?,
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        logger.info("Starting subscriber login: \(externalId, privacy: .private)")
        generation += 1
        defer { generation += 1 }

        // A register-device call in flight could answer with the subscriber from before
        // this login and clear the new session. Wait for it (issue #16, case 1).
        await deviceService.waitForRegistration()

        // A logout that failed earlier goes out first, so the old subscriber leaves the
        // device before login-subscriber. The backend login treats the device's current
        // subscriber as anonymous, so a login over it renames or deletes that subscriber.
        // The login goes on whatever the result.
        if let pending = loadPendingLogout() {
            await sendPendingLogout(pending)
        }

        let hash = passedHash ?? storedIdentityHash(for: externalId)

        guard let storedDeviceId = await deviceService.deviceId() else {
            throw PushFireError.subscriber(
                "Device is not registered yet, so the subscriber cannot be logged in"
            )
        }

        // Built per attempt, so a retry carries the new device id.
        let apiClient = self.apiClient
        let send: @Sendable (String) async throws -> IdentifierResponse = { id in
            try await apiClient.send(
                .loginSubscriber,
                body: LoginBody(
                    deviceId: id,
                    externalId: externalId,
                    name: name,
                    email: email,
                    phone: phone,
                    metadata: metadata
                ),
                identityHash: hash
            )
        }

        var deviceId = storedDeviceId
        let response: IdentifierResponse
        do {
            response = try await send(storedDeviceId)
        } catch let error as PushFireError where error.isDeviceNotFound {
            // The server deleted the device (an erase, a dead-token purge or
            // delete-device). Register again and retry the login once.
            logger.warning("Device \(storedDeviceId) not found on the server - re-registering")
            let (newDeviceId, retried) = try await deviceService.recoverAndRetry(error) {
                recovered in
                let id = recovered.id ?? storedDeviceId
                return (id, try await send(id))
            }
            deviceId = newDeviceId
            response = retried
        }

        guard let subscriberId = response.resolvedSubscriberId else {
            throw PushFireError.subscriber(
                "Subscriber login succeeded but no subscriber id was returned"
            )
        }

        let subscriber = Subscriber(
            id: subscriberId,
            deviceId: deviceId,
            externalId: externalId,
            name: name,
            email: email,
            phone: phone,
            metadata: metadata
        )

        // One step with no suspension: a new generation, so a register-device reply sent
        // during this login cannot clear the session it stores now.
        generation += 1
        persist(subscriber)
        // Written again even when the hash came from the store: a device recovery
        // during this login can clear the cached subscriber and the hash with it.
        if let hash {
            storeIdentity(IdentityCredential(externalId: externalId, hash: hash))
        } else {
            // Drops a hash stored for another external id.
            secureStore.remove(forKey: SecureStorageKey.identity)
        }
        // The device belongs to this subscriber now: an older unconfirmed logout is moot.
        secureStore.remove(forKey: SecureStorageKey.pendingLogout)
        logger.info("Subscriber login completed: \(subscriberId)")
        return subscriber
    }

    /// Updates the logged-in subscriber.
    ///
    /// `externalId` is never changed — the backend rejects it — so the stored value is
    /// always resent as-is.
    func updateSubscriber(
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        guard let current = currentSubscriber(), let id = current.id else {
            throw PushFireError.subscriber("No subscriber is logged in")
        }

        logger.info("Updating subscriber: \(id)")

        try await apiClient.send(
            .updateSubscriber,
            body: UpdateBody(
                id: id,
                externalId: current.externalId,
                name: name,
                email: email,
                phone: phone,
                metadata: metadata
            ),
            identityHash: storedIdentityHash(for: current.externalId)
        )

        let updated = current.with(name: name, email: email, phone: phone, metadata: metadata)
        persist(updated)
        logger.info("Subscriber updated")
        return updated
    }

    /// Logs the current subscriber out.
    ///
    /// Local state is cleared whether or not the server call succeeds: a failed logout
    /// must not leave the device believing it still has a session. The error still
    /// propagates. When the failure can go away (offline, timeout, 408, 429, 5xx), the
    /// logout is saved and `retryPendingLogout()` sends it again on start and on each
    /// foreground, so the old user's pushes stop once the server confirms (issue #16,
    /// case 2).
    func logout() async throws {
        try await exclusive { try await self.logoutLocked() }
    }

    private func logoutLocked() async throws {
        logger.info("Starting subscriber logout")
        generation += 1
        defer { generation += 1 }
        await deviceService.waitForRegistration()

        let subscriber = currentSubscriber()
        let deviceId = await deviceService.deviceId()
        // Read before `clear()`, which removes the hash.
        let hash = subscriber.flatMap { storedIdentityHash(for: $0.externalId) }

        guard let subscriberId = subscriber?.id, let deviceId else {
            logger.warning("No subscriber or device found for logout")
            clear()
            return
        }

        let pending = PendingLogout(deviceId: deviceId, subscriberId: subscriberId, hash: hash)
        clear()
        do {
            try await sendLogout(pending)
        } catch let error as PushFireError where error.isDeviceNotFound {
            // The device is gone. A new registration attaches it to an anonymous
            // subscriber, which is the logged-out state, so the logout is not retried.
            logger.warning("Device \(deviceId) not found on the server - re-registering")
            do {
                try await deviceService.recoverAndRetry(error) { _ in }
            } catch {
                logger.warning("Re-registration after logout failed", error)
            }
            return
        } catch {
            if !Self.isFinal(error) {
                savePendingLogout(pending)
            }
            throw error
        }
        logger.info("Subscriber logout completed")
    }

    /// Sends a saved logout again. Ends the retries on success, on
    /// `subscriber_device_not_found` (the server already moved the device), on
    /// `device_not_found`, and on an error a retry cannot fix (identity, other 4xx). Keeps
    /// the logout for later on a network error, 408, 429 or 5xx. Never throws.
    func retryPendingLogout() async {
        guard loadPendingLogout() != nil else { return }
        _ = try? await exclusive { await self.retryPendingLogoutLocked() }
    }

    private func retryPendingLogoutLocked() async {
        guard let pending = loadPendingLogout() else { return }
        if currentSubscriber() != nil {
            // A login after the failed logout moved the device to a new session.
            secureStore.remove(forKey: SecureStorageKey.pendingLogout)
            return
        }
        await sendPendingLogout(pending)
    }

    /// Sends a saved logout once. Removes it on success and on an error a retry cannot fix;
    /// keeps it on a transient error.
    private func sendPendingLogout(_ pending: PendingLogout) async {
        do {
            try await sendLogout(pending)
            secureStore.remove(forKey: SecureStorageKey.pendingLogout)
            logger.info("Pending logout confirmed by the server")
        } catch {
            let pushFireError = error as? PushFireError
            if let pushFireError, Self.isFinal(pushFireError) || pushFireError.isDeviceNotFound {
                secureStore.remove(forKey: SecureStorageKey.pendingLogout)
                logger.warning("Pending logout dropped", error)
            } else {
                logger.debug("Pending logout failed again - the SDK tries again later", error)
            }
        }
    }

    /// The subscriber id of a saved logout, if any.
    func pendingLogoutSubscriberId() -> String? {
        loadPendingLogout()?.subscriberId
    }

    /// Calls logout-subscriber. `subscriber_device_not_found` and `subscriber_not_found`
    /// count as done: the server already detached the device.
    private func sendLogout(_ pending: PendingLogout) async throws {
        do {
            try await apiClient.send(
                .logoutSubscriber,
                body: LogoutBody(deviceId: pending.deviceId, subscriberId: pending.subscriberId),
                identityHash: pending.hash
            )
        } catch let error as PushFireError
            where error.isSubscriberDeviceNotFound || error.isSubscriberNotFound
        {
            logger.info("Device is no longer linked to the subscriber - logout is done")
        }
    }

    /// An error that a retry cannot fix: identity, configuration, or a 4xx other than
    /// 404, 408 and 429.
    static func isFinal(_ error: any Error) -> Bool {
        guard let error = error as? PushFireError else { return false }
        if error.isIdentityVerificationError { return true }
        switch error {
        case .configuration:
            return true
        case .api(_, _, let statusCode?, _):
            return (400..<500).contains(statusCode)
                && statusCode != 404 && statusCode != 408 && statusCode != 429
        default:
            return false
        }
    }

    private func loadPendingLogout() -> PendingLogout? {
        guard let json = secureStore.string(forKey: SecureStorageKey.pendingLogout) else {
            return nil
        }
        guard let pending = try? JSONDecoder().decode(PendingLogout.self, from: Data(json.utf8))
        else {
            secureStore.remove(forKey: SecureStorageKey.pendingLogout)
            return nil
        }
        return pending
    }

    private func savePendingLogout(_ pending: PendingLogout) {
        guard let data = try? JSONEncoder().encode(pending),
            let json = String(data: data, encoding: .utf8)
        else { return }
        secureStore.setString(json, forKey: SecureStorageKey.pendingLogout)
        logger.warning("Logout failed - the SDK sends it again later")
    }

    /// Compares the subscriber id that register-device returned with the cached one.
    ///
    /// A different id means the server moved the device to another subscriber: the
    /// cached subscriber was erased, the device was deleted and registered again, or
    /// another session logged out. The cached subscriber is then stale, so it is
    /// cleared. The SDK does not log in again by itself: that would recreate a
    /// subscriber that was erased on purpose.
    ///
    /// A reply to a request sent before the latest login or logout (`requestGeneration`
    /// is older) is ignored. A subscriber id other than the one of a saved logout means the
    /// server already moved the device, so the saved logout is dropped.
    ///
    /// Returns true when the cached subscriber was cleared.
    func handleRegisteredSubscriber(_ subscriberId: String?, requestGeneration: Int) -> Bool {
        guard requestGeneration == generation else {
            logger.debug("Ignoring a register-device reply from before the latest login or logout")
            return false
        }
        if let subscriberId, let pending = loadPendingLogout(),
            pending.subscriberId != subscriberId
        {
            secureStore.remove(forKey: SecureStorageKey.pendingLogout)
        }
        guard let subscriberId, let cached = self.subscriberId(), cached != subscriberId
        else { return false }
        logger.warning(
            "Device now belongs to subscriber \(subscriberId), not the cached subscriber "
                + "\(cached) - clearing the cached subscriber")
        clear()
        return true
    }

    // MARK: - Adopted device (409 device_token_exists)

    /// What `reconcileAdoptedDevice(_:)` did.
    enum AdoptionOutcome: Sendable, Equatable {
        /// Nothing to do: the device already belongs to the cached subscriber, the server
        /// returned no subscriber, or a login or logout happened since.
        case unchanged
        /// The cached subscriber logged in again on the adopted device.
        case loggedIn(Subscriber)
        /// The login again failed. The cached subscriber was cleared (decision 001).
        case loggedOut
        /// The app is anonymous: the adopted device was detached from the other subscriber.
        case detached
        /// The detach failed. Nothing was logged in. For an anonymous app, a transient failure
        /// is saved as a pending logout.
        case notDetached
    }

    /// Brings the subscriber state in line with a device adopted after a 409
    /// `device_token_exists` (decision 005).
    ///
    /// - The SDK first detaches the other subscriber with logout-subscriber, without a hash.
    ///   Then a logged-in app logs the cached external id in again on the adopted device,
    ///   with the hash stored for that external id. The cached profile stays. If the detach
    ///   fails, a logged-in app does not log in (a login over an identified subscriber
    ///   renames or deletes it on today's backend) and does not retry; the cached subscriber
    ///   stays as it is.
    /// - An anonymous app never takes over the other subscriber. It calls logout-subscriber
    ///   for the adopted device, so the server moves it to a new anonymous subscriber.
    ///   With identity verification on and an identified other subscriber, the public key
    ///   cannot do this (401). The device then stays linked until the app logs a user in.
    ///
    /// Skipped when a login or logout ran after register-device went out. Must not run
    /// inside a device registration.
    func reconcileAdoptedDevice(_ adopted: AdoptedDevice) async -> AdoptionOutcome {
        (try? await exclusive { await self.reconcileAdoptedDeviceLocked(adopted) }) ?? .unchanged
    }

    private func reconcileAdoptedDeviceLocked(_ adopted: AdoptedDevice) async -> AdoptionOutcome {
        guard adopted.generation == generation else {
            logger.debug("A login or logout ran after the device was adopted - nothing to do")
            return .unchanged
        }
        let current = currentSubscriber()
        if let current, current.id != nil, adopted.subscriberId == current.id {
            return .unchanged
        }
        guard let other = adopted.subscriberId else {
            if let current, current.id != nil {
                return await loginAgain(current, on: adopted.deviceId)
            }
            return .unchanged
        }
        // Detach the other subscriber first, also for a logged-in app. Today's backend
        // (private_login_subscriber_with_anonymous_replacement) treats the device's current
        // subscriber as anonymous on login, so a login over an identified subscriber
        // renames or deletes that other user. Log in again only after a successful detach.
        let detached = await detach(
            adopted.deviceId, from: other, savePendingOnFailure: current?.id == nil)
        guard detached == .detached, let current, current.id != nil else { return detached }
        return await loginAgain(current, on: adopted.deviceId)
    }

    private func loginAgain(_ current: Subscriber, on deviceId: String) async -> AdoptionOutcome {
        generation += 1
        defer { generation += 1 }
        logger.info(
            "Logging \(current.externalId, privacy: .private) in again on the adopted device "
                + "\(deviceId)")
        do {
            // The external id only: the server keeps the profile it has.
            let response: IdentifierResponse = try await apiClient.send(
                .loginSubscriber,
                body: LoginBody(
                    deviceId: deviceId,
                    externalId: current.externalId,
                    name: nil,
                    email: nil,
                    phone: nil,
                    metadata: nil
                ),
                identityHash: storedIdentityHash(for: current.externalId)
            )
            guard let subscriberId = response.resolvedSubscriberId else {
                throw PushFireError.subscriber(
                    "Subscriber login succeeded but no subscriber id was returned")
            }
            generation += 1
            let subscriber = Subscriber(
                id: subscriberId,
                deviceId: deviceId,
                externalId: current.externalId,
                name: current.name,
                email: current.email,
                phone: current.phone,
                metadata: current.metadata
            )
            persist(subscriber)
            return .loggedIn(subscriber)
        } catch {
            logger.warning(
                "Login again on the adopted device failed - clearing the cached subscriber",
                error)
            clear()
            return .loggedOut
        }
    }

    /// Calls logout-subscriber for the other subscriber of an adopted device, without a hash.
    /// A failure is final for a logged-in app (no login, no retry). An anonymous app saves a
    /// transient failure as a pending logout.
    private func detach(
        _ deviceId: String,
        from other: String,
        savePendingOnFailure: Bool
    ) async -> AdoptionOutcome {
        generation += 1
        defer { generation += 1 }
        logger.info("Detaching the adopted device \(deviceId) from subscriber \(other)")
        // No hash: the app has none for another user.
        let pending = PendingLogout(deviceId: deviceId, subscriberId: other, hash: nil)
        do {
            try await sendLogout(pending)
            return .detached
        } catch {
            if savePendingOnFailure && !Self.isFinal(error) {
                savePendingLogout(pending)
            } else {
                logger.warning(
                    "Could not detach the adopted device from the other subscriber. It stays "
                        + "linked until the app logs a user in",
                    error)
            }
            return .notDetached
        }
    }

    // MARK: - Identity hash

    /// Stores an identity hash for `externalId`, or for the logged-in subscriber when
    /// `externalId` is nil. A nil `hash` removes the stored hash.
    ///
    /// Use it after an identity-secret rotation, or before an auth provider logs the user
    /// in, so the next call carries the new hash.
    func setIdentityHash(_ hash: String?, externalId: String?) throws {
        guard let hash = try Self.validated(hash) else {
            secureStore.remove(forKey: SecureStorageKey.identity)
            logger.info("Identity hash removed")
            return
        }
        guard let externalId = externalId ?? currentSubscriber()?.externalId else {
            throw PushFireError.subscriber(
                "No subscriber is logged in. Pass externalId to set an identity hash before login"
            )
        }
        storeIdentity(IdentityCredential(externalId: externalId, hash: hash))
        logger.info("Identity hash stored for \(externalId, privacy: .private)")
    }

    /// The stored identity hash, if it was issued for `externalId`.
    func storedIdentityHash(for externalId: String) -> String? {
        guard let credential = storedIdentity(), credential.externalId == externalId
        else { return nil }
        return credential.hash
    }

    /// The stored identity hash for the logged-in subscriber, if any.
    func identityHashForCurrentSubscriber() -> String? {
        guard let externalId = currentSubscriber()?.externalId else { return nil }
        return storedIdentityHash(for: externalId)
    }

    private func storedIdentity() -> IdentityCredential? {
        guard let json = secureStore.string(forKey: SecureStorageKey.identity) else {
            return nil
        }
        return try? JSONDecoder().decode(IdentityCredential.self, from: Data(json.utf8))
    }

    private func storeIdentity(_ credential: IdentityCredential) {
        guard let data = try? JSONEncoder().encode(credential),
            let json = String(data: data, encoding: .utf8)
        else { return }
        secureStore.setString(json, forKey: SecureStorageKey.identity)
    }

    /// Nil for nil or an empty string. Throws for anything that is not 64 hex characters,
    /// because the API refuses it as a wrong hash, even while verification is off.
    private static func validated(_ hash: String?) throws -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        guard IdentityCredential.isValidHash(hash) else {
            throw PushFireError.configuration(
                "identityHash must be 64 hexadecimal characters (HMAC-SHA256 of the external "
                    + "id, computed on your server). Never put the identity secret in the app"
            )
        }
        return hash
    }

    // MARK: - Local state

    /// The stored subscriber, if one is logged in.
    func currentSubscriber() -> Subscriber? {
        guard let json = store.string(forKey: StorageKey.subscriberData),
            let data = json.data(using: .utf8)
        else { return nil }

        do {
            return try JSONDecoder().decode(Subscriber.self, from: data)
        } catch {
            logger.warning("Could not decode the stored subscriber", error)
            return nil
        }
    }

    func isLoggedIn() -> Bool {
        currentSubscriber()?.id != nil
    }

    func subscriberId() -> String? {
        store.string(forKey: StorageKey.subscriberId)
    }

    /// Clears local subscriber state without calling the server.
    ///
    /// Unlike `logout()`, this does not require a logged-in subscriber (a non-nil
    /// `id`) — it exists so `PushFireCore.reset()` can unconditionally wipe local
    /// state, including a stored subscriber whose `id` is nil.
    ///
    /// Runs in the session queue, so it cannot interleave with a login or logout. A saved
    /// logout stays: it is still sent, so the server unlinks the old subscriber.
    func clearLocalData() async {
        _ = try? await exclusive { await self.clear() }
    }

    /// Persists a subscriber locally.
    ///
    /// Named `persist` rather than `store` so it does not collide with the `store`
    /// property.
    func persist(_ subscriber: Subscriber) {
        // Encode before writing anything. Writing the id first and then failing to
        // encode would leave subscriberId() reporting a logged-in user that
        // currentSubscriber() and isLoggedIn() cannot see, and nothing later
        // reconciles that split.
        guard let data = try? JSONEncoder().encode(subscriber),
            let json = String(data: data, encoding: .utf8)
        else {
            logger.warning("Could not encode the subscriber; local state left unchanged")
            return
        }

        if let id = subscriber.id {
            store.setString(id, forKey: StorageKey.subscriberId)
        }
        store.setString(json, forKey: StorageKey.subscriberData)
    }

    private func clear() {
        store.remove(forKey: StorageKey.subscriberId)
        store.remove(forKey: StorageKey.subscriberData)
        secureStore.remove(forKey: SecureStorageKey.identity)
        logger.info("Subscriber data cleared")
    }
}
