import Foundation

/// Manages the subscriber session bound to this device.
actor SubscriberService {
    private let apiClient: APIClient
    private let deviceService: DeviceService
    private let store: any KeyValueStore
    private let logger: PushFireLogger

    init(
        apiClient: APIClient,
        deviceService: DeviceService,
        store: any KeyValueStore,
        logger: PushFireLogger
    ) {
        self.apiClient = apiClient
        self.deviceService = deviceService
        self.store = store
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

    // MARK: - Session

    /// Logs a subscriber in, creating them if they do not exist.
    func login(
        externalId: String,
        name: String?,
        email: String?,
        phone: String?,
        metadata: [String: JSONValue]?
    ) async throws -> Subscriber {
        logger.info("Starting subscriber login: \(externalId)")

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
                )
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

        persist(subscriber)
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
            )
        )

        let updated = current.with(name: name, email: email, phone: phone, metadata: metadata)
        persist(updated)
        logger.info("Subscriber updated")
        return updated
    }

    /// Logs the current subscriber out.
    ///
    /// Local state is cleared whether or not the server call succeeds — a failed logout
    /// must not leave the device believing it still has a session. The error still
    /// propagates.
    func logout() async throws {
        logger.info("Starting subscriber logout")

        let subscriber = currentSubscriber()
        let deviceId = await deviceService.deviceId()

        guard let subscriberId = subscriber?.id, let deviceId else {
            logger.warning("No subscriber or device found for logout")
            clear()
            return
        }

        do {
            try await apiClient.send(
                .logoutSubscriber,
                body: LogoutBody(deviceId: deviceId, subscriberId: subscriberId)
            )
        } catch let error as PushFireError where error.isSubscriberDeviceNotFound {
            // The device no longer belongs to this subscriber (for example after a
            // server-side erase). The server is already logged out, so clear and finish.
            logger.info("Device is no longer linked to the subscriber - clearing locally")
        } catch let error as PushFireError where error.isDeviceNotFound {
            // The device is gone. A new registration attaches it to an anonymous
            // subscriber, which is the logged-out state, so the logout is not retried.
            logger.warning("Device \(deviceId) not found on the server - re-registering")
            clear()
            do {
                try await deviceService.recoverAndRetry(error) { _ in }
            } catch {
                logger.warning("Re-registration after logout failed", error)
            }
        } catch {
            clear()
            throw error
        }

        clear()
        logger.info("Subscriber logout completed")
    }

    /// Compares the subscriber id that register-device returned with the cached one.
    ///
    /// A different id means the server moved the device to another subscriber: the
    /// cached subscriber was erased, the device was deleted and registered again, or
    /// another session logged out. The cached subscriber is then stale, so it is
    /// cleared. The SDK does not log in again by itself: that would recreate a
    /// subscriber that was erased on purpose.
    ///
    /// Returns true when the cached subscriber was cleared.
    func handleRegisteredSubscriber(_ subscriberId: String?) -> Bool {
        guard let subscriberId, let cached = self.subscriberId(), cached != subscriberId
        else { return false }
        logger.warning(
            "Device now belongs to subscriber \(subscriberId), not the cached subscriber "
                + "\(cached) - clearing the cached subscriber")
        clear()
        return true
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
    func clearLocalData() {
        clear()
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
        logger.info("Subscriber data cleared")
    }
}
