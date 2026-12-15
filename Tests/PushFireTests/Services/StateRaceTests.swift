import Foundation
import Testing

@testable import PushFire

// Issue #16: device and subscriber state races. Ported from the Android and React Native
// SDK fixes.

private let hashA = String(repeating: "a", count: 64)

private struct Services {
    let devices: DeviceService
    let subscribers: SubscriberService
    let store: FakeStore
    let secureStore: FakeSecureStore
}

private func makeServices(
    transport: any HTTPTransport,
    store: FakeStore,
    secureStore: FakeSecureStore = FakeSecureStore(),
    token: String = "fcm-token"
) async -> Services {
    let config = PushFireConfiguration(apiKey: "k", requestNotificationPermission: false)
    let logger = PushFireLogger(enabled: false)
    let apiClient = APIClient(config: config, transport: transport, logger: logger)
    let devices = DeviceService(
        apiClient: apiClient,
        config: config,
        store: store,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: FakePermissionProvider(status: .authorized),
        tokens: FakeTokenProvider(fcm: token),
        logger: logger,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2,
        recoveryDelay: .milliseconds(0)
    )
    let subscribers = SubscriberService(
        apiClient: apiClient,
        deviceService: devices,
        store: store,
        secureStore: secureStore,
        logger: logger
    )
    await devices.setSessionGeneration { await subscribers.currentGeneration() }
    await devices.setRegisteredSubscriberObserver { id, generation in
        _ = await subscribers.handleRegisteredSubscriber(id, requestGeneration: generation)
    }
    return Services(
        devices: devices, subscribers: subscribers, store: store, secureStore: secureStore)
}

/// A registered device whose daily re-register is due (no stored registration time).
private func dueStore() -> FakeStore {
    FakeStore([
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "fcm-token",
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
    ])
}

/// A registered device with a logged-in subscriber `sub_1` (external id `user_1`).
private func loggedInStore() -> FakeStore {
    let store = dueStore()
    store.setString(recentRegistration, forKey: StorageKey.lastRegisteredAt)
    let subscriber = Subscriber(id: "sub_1", deviceId: "dev_1", externalId: "user_1")
    let json = String(data: try! JSONEncoder().encode(subscriber), encoding: .utf8)!
    store.setString("sub_1", forKey: StorageKey.subscriberId)
    store.setString(json, forKey: StorageKey.subscriberData)
    return store
}

private func identity(_ externalId: String, _ hash: String) -> String {
    String(
        data: try! JSONEncoder().encode(IdentityCredential(externalId: externalId, hash: hash)),
        encoding: .utf8)!
}

/// Fails every request the way `URLSession` does.
private struct ThrowingTransport: HTTPTransport {
    let error: any Error

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw error
    }
}

private func pending(_ secureStore: FakeSecureStore) -> PendingLogout? {
    secureStore.string(forKey: SecureStorageKey.pendingLogout).flatMap {
        try? JSONDecoder().decode(PendingLogout.self, from: Data($0.utf8))
    }
}

@Suite struct StateRaceTests {
    // MARK: Case 1: a late register-device reply

    @Test func loginWaitsForARegistrationInFlight() async throws {
        let transport = GatedTransport(
            [
                "register-device": [.ok(#"{"deviceId":"dev_1","subscriberId":"sub_anon"}"#)],
                "login-subscriber": [.ok(#"{"subscriberId":"sub_1"}"#)],
            ],
            holdFirst: "register-device"
        )
        let services = await makeServices(transport: transport, store: dueStore())

        let registration = Task { try await services.devices.registerDevice() }
        #expect(await waitUntil { await transport.isHolding })

        let login = Task {
            try await services.subscribers.login(
                externalId: "user_1", name: nil, email: nil, phone: nil, metadata: nil)
        }
        // The login must not go out while the registration is in flight.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await transport.paths == ["register-device"])

        await transport.release()
        _ = try await registration.value
        let subscriber = try await login.value

        #expect(await transport.paths == ["register-device", "login-subscriber"])
        #expect(subscriber.id == "sub_1")
        #expect(await services.subscribers.subscriberId() == "sub_1")
    }

    @Test func logoutWaitsForARegistrationInFlight() async throws {
        let transport = GatedTransport(
            [
                "register-device": [.ok(#"{"deviceId":"dev_1","subscriberId":"sub_1"}"#)],
                "logout-subscriber": [.ok(#"{"subscriberId":"sub_anon"}"#)],
            ],
            holdFirst: "register-device"
        )
        let store = loggedInStore()
        store.remove(forKey: StorageKey.lastRegisteredAt)
        let services = await makeServices(transport: transport, store: store)

        let registration = Task { try await services.devices.registerDevice() }
        #expect(await waitUntil { await transport.isHolding })

        let logout = Task { try await services.subscribers.logout() }
        // The logout must not go out while the registration is in flight.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await transport.paths == ["register-device"])

        await transport.release()
        _ = try await registration.value
        try await logout.value

        #expect(await transport.paths == ["register-device", "logout-subscriber"])
        #expect(await services.subscribers.subscriberId() == nil)
    }

    @Test func aReplyFromBeforeALoginDoesNotClearTheNewSession() async throws {
        // A daily re-register is in flight when user_1 logs in again. Its reply names an
        // anonymous subscriber. Handled as current, it would clear the cached subscriber and
        // the stored hash, and the login would go out without the hash.
        let transport = GatedTransport(
            [
                "register-device": [.ok(#"{"deviceId":"dev_1","subscriberId":"sub_anon"}"#)],
                "login-subscriber": [.ok(#"{"subscriberId":"sub_1"}"#)],
            ],
            holdFirst: "register-device"
        )
        let store = loggedInStore()
        store.remove(forKey: StorageKey.lastRegisteredAt)
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let services = await makeServices(
            transport: transport, store: store, secureStore: secureStore)

        let registration = Task { try await services.devices.registerDevice() }
        #expect(await waitUntil { await transport.isHolding })
        let before = await services.subscribers.currentGeneration()

        let login = Task {
            try await services.subscribers.login(
                externalId: "user_1", name: nil, email: nil, phone: nil, metadata: nil)
        }
        // The login has started: the reply in flight now belongs to an older session.
        #expect(await waitUntil { await services.subscribers.currentGeneration() != before })
        await transport.release()
        _ = try await registration.value
        let subscriber = try await login.value

        try #require(await transport.paths == ["register-device", "login-subscriber"])
        let loginRequest = await transport.recorded[1]
        #expect(loginRequest.value(forHTTPHeaderField: APIClient.identityHashHeader) == hashA)
        #expect(subscriber.id == "sub_1")
        #expect(await services.subscribers.subscriberId() == "sub_1")
        #expect(await services.subscribers.storedIdentityHash(for: "user_1") == hashA)
    }

    @Test func onlyAReplyFromTheCurrentGenerationIsUsed() async throws {
        // Every generation older than the current one is stale, not only the one before.
        let services = await makeServices(
            transport: FakeTransport(response: .ok(#"{"subscriberId":"sub_1"}"#)),
            store: loggedInStore())
        let start = await services.subscribers.currentGeneration()
        _ = try await services.subscribers.login(
            externalId: "user_1", name: nil, email: nil, phone: nil, metadata: nil)
        let afterLogin = await services.subscribers.currentGeneration()
        #expect(afterLogin > start)

        for generation in [start, afterLogin - 1, afterLogin + 1] {
            let cleared = await services.subscribers.handleRegisteredSubscriber(
                "sub_anon", requestGeneration: generation)
            #expect(!cleared, "generation \(generation) is not the current one")
        }
        #expect(await services.subscribers.subscriberId() == "sub_1")
        #expect(
            await services.subscribers.handleRegisteredSubscriber(
                "sub_anon", requestGeneration: afterLogin))
    }

    @Test func aReplyFromTheCurrentSessionStillClearsAStaleSubscriber() async throws {
        let services = await makeServices(
            transport: FakeTransport(responses: []), store: loggedInStore())
        let generation = await services.subscribers.currentGeneration()

        let cleared = await services.subscribers.handleRegisteredSubscriber(
            "sub_erased", requestGeneration: generation)

        #expect(cleared)
        #expect(await services.subscribers.subscriberId() == nil)
    }

    // MARK: Case 2: a failed logout

    @Test func aFailedLogoutIsSavedThenRetried() async throws {
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#), .ok(#"{"subscriberId":"sub_n"}"#),
            ]
        )
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let services = await makeServices(
            transport: transport, store: loggedInStore(), secureStore: secureStore)

        await #expect(throws: PushFireError.self) { try await services.subscribers.logout() }

        // Local state is cleared at once; the logout waits for a retry.
        #expect(await services.subscribers.subscriberId() == nil)
        #expect(secureStore.string(forKey: SecureStorageKey.identity) == nil)
        #expect(
            pending(secureStore)
                == PendingLogout(deviceId: "dev_1", subscriberId: "sub_1", hash: hashA))

        await services.subscribers.retryPendingLogout()

        let recorded = await transport.recorded
        #expect(recorded.count == 2)
        #expect(recorded[1].url?.lastPathComponent == "logout-subscriber")
        #expect(recorded[1].value(forHTTPHeaderField: APIClient.identityHashHeader) == hashA)
        let data = try await transport.requestData(at: 1)
        #expect(data["deviceId"] as? String == "dev_1")
        #expect(data["subscriberId"] as? String == "sub_1")
        #expect(pending(secureStore) == nil)
    }

    @Test func aPendingLogoutStaysOnATransientErrorAndGoesOnAFinalOne() async throws {
        let transport = FakeTransport(
            responses: [
                .failure(500, #"{"error":"boom"}"#),
                .failure(
                    401,
                    #"{"error":"x","errors":[{"code":"identity_verification_failed","message":"x"}]}"#
                ),
            ]
        )
        let secureStore = FakeSecureStore()
        let saved = PendingLogout(deviceId: "dev_1", subscriberId: "sub_1", hash: nil)
        secureStore.setString(
            String(data: try JSONEncoder().encode(saved), encoding: .utf8)!,
            forKey: SecureStorageKey.pendingLogout)
        let services = await makeServices(
            transport: transport, store: dueStore(), secureStore: secureStore)

        await services.subscribers.retryPendingLogout()
        #expect(pending(secureStore) == saved)

        await services.subscribers.retryPendingLogout()
        #expect(pending(secureStore) == nil)
        #expect(await transport.recorded.count == 2)
    }

    @Test func anIdentityErrorOnLogoutIsNotSaved() async throws {
        let transport = FakeTransport(
            response: .failure(
                401,
                #"{"error":"x","errors":[{"code":"identity_verification_required","message":"x"}]}"#
            )
        )
        let secureStore = FakeSecureStore()
        let services = await makeServices(
            transport: transport, store: loggedInStore(), secureStore: secureStore)

        await #expect(throws: PushFireError.self) { try await services.subscribers.logout() }

        #expect(pending(secureStore) == nil)
    }

    @Test func subscriberDeviceNotFoundEndsAPendingLogout() async throws {
        let transport = FakeTransport(
            response: .failure(
                404,
                #"{"error":"x","errors":[{"code":"subscriber_device_not_found","message":"Subscriber device not found"}]}"#
            )
        )
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let services = await makeServices(
            transport: transport, store: dueStore(), secureStore: secureStore)

        await services.subscribers.retryPendingLogout()

        #expect(pending(secureStore) == nil)
    }

    @Test func aLoginSendsAPendingLogoutFirst() async throws {
        // The backend login treats the device's current subscriber as anonymous, so a login
        // over an unconfirmed logout would rename or delete that subscriber.
        let transport = FakeTransport(
            responses: [.ok(#"{"subscriberId":"sub_anon"}"#), .ok(#"{"subscriberId":"sub_2"}"#)])
        let secureStore = FakeSecureStore()
        secureStore.setString(
            String(
                data: try JSONEncoder().encode(
                    PendingLogout(deviceId: "dev_1", subscriberId: "sub_1", hash: hashA)),
                encoding: .utf8)!,
            forKey: SecureStorageKey.pendingLogout)
        let store = dueStore()
        store.setString(recentRegistration, forKey: StorageKey.lastRegisteredAt)
        let services = await makeServices(
            transport: transport, store: store, secureStore: secureStore)

        let subscriber = try await services.subscribers.login(
            externalId: "user_2", name: nil, email: nil, phone: nil, metadata: nil)

        let recorded = await transport.recorded
        try #require(
            recorded.map { $0.url?.lastPathComponent } == ["logout-subscriber", "login-subscriber"])
        #expect(recorded[0].value(forHTTPHeaderField: APIClient.identityHashHeader) == hashA)
        let logout = try await transport.requestData(at: 0)
        #expect(logout["deviceId"] as? String == "dev_1")
        #expect(logout["subscriberId"] as? String == "sub_1")
        // The old hash does not go with the new user's login.
        #expect(recorded[1].value(forHTTPHeaderField: APIClient.identityHashHeader) == nil)
        #expect(subscriber.id == "sub_2")
        #expect(pending(secureStore) == nil)

        await services.subscribers.retryPendingLogout()
        #expect(await transport.recorded.count == 2)
    }

    @Test func aLoginGoesOnWhenThePendingLogoutFailsAgain() async throws {
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#), .ok(#"{"subscriberId":"sub_2"}"#),
            ])
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let store = dueStore()
        store.setString(recentRegistration, forKey: StorageKey.lastRegisteredAt)
        let services = await makeServices(
            transport: transport, store: store, secureStore: secureStore)

        let subscriber = try await services.subscribers.login(
            externalId: "user_2", name: nil, email: nil, phone: nil, metadata: nil)

        #expect(
            await transport.recorded.map { $0.url?.lastPathComponent }
                == ["logout-subscriber", "login-subscriber"])
        #expect(subscriber.id == "sub_2")
        // The device belongs to the new subscriber now.
        #expect(pending(secureStore) == nil)
    }

    @Test func aFailedLoginKeepsAPendingLogoutThatFailedAgain() async throws {
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#),
                .failure(503, #"{"error":"unavailable"}"#),
            ])
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let store = dueStore()
        store.setString(recentRegistration, forKey: StorageKey.lastRegisteredAt)
        let services = await makeServices(
            transport: transport, store: store, secureStore: secureStore)

        await #expect(throws: PushFireError.self) {
            try await services.subscribers.login(
                externalId: "user_2", name: nil, email: nil, phone: nil, metadata: nil)
        }

        #expect(await services.subscribers.pendingLogoutSubscriberId() == "sub_1")
    }

    @Test func aTimedOutLogoutIsSavedForARetry() async throws {
        let secureStore = FakeSecureStore()
        let services = await makeServices(
            transport: ThrowingTransport(error: URLError(.timedOut)), store: loggedInStore(),
            secureStore: secureStore)

        await #expect(throws: PushFireError.self) { try await services.subscribers.logout() }

        #expect(await services.subscribers.subscriberId() == nil)
        #expect(pending(secureStore)?.subscriberId == "sub_1")
    }

    @Test func aRegisterReplyForAnotherSubscriberDropsAPendingLogout() async throws {
        let transport = FakeTransport(
            response: .ok(#"{"deviceId":"dev_1","subscriberId":"sub_anon"}"#))
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let services = await makeServices(
            transport: transport, store: dueStore(), secureStore: secureStore)

        _ = try await services.devices.registerDevice()

        // The server moved the device to another subscriber: the old logout happened.
        #expect(pending(secureStore) == nil)
    }

    @Test func aRegisterReplyForThePendingSubscriberKeepsThePendingLogout() async throws {
        let transport = FakeTransport(
            response: .ok(#"{"deviceId":"dev_1","subscriberId":"sub_1"}"#))
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let services = await makeServices(
            transport: transport, store: dueStore(), secureStore: secureStore)

        _ = try await services.devices.registerDevice()

        #expect(await services.subscribers.pendingLogoutSubscriberId() == "sub_1")
    }

    @Test func finalErrorsAreTheOnesARetryCannotFix() {
        func api(_ status: Int) -> PushFireError {
            .api(message: "x", code: nil, statusCode: status, responseBody: nil)
        }
        #expect(SubscriberService.isFinal(api(400)))
        #expect(SubscriberService.isFinal(api(403)))
        #expect(SubscriberService.isFinal(PushFireError.identityVerificationFailed(message: "x")))
        #expect(!SubscriberService.isFinal(api(404)))
        #expect(!SubscriberService.isFinal(api(408)))
        #expect(!SubscriberService.isFinal(api(429)))
        #expect(!SubscriberService.isFinal(api(500)))
        #expect(!SubscriberService.isFinal(PushFireError.network("offline")))
    }
}

// MARK: - Core: start and foreground

private func makeCore(
    transport: FakeTransport,
    store: FakeStore = FakeStore(),
    secureStore: FakeSecureStore = FakeSecureStore(),
    lifecycle: FakeLifecycleObserver = FakeLifecycleObserver()
) -> PushFireCore {
    PushFireCore(
        config: PushFireConfiguration(apiKey: "k", requestNotificationPermission: false),
        transport: transport,
        store: store,
        secureStore: secureStore,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: FakePermissionProvider(status: .authorized),
        tokens: FakeTokenProvider(),
        lifecycle: lifecycle,
        authProvider: nil,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2
    )
}

@Suite struct StateRaceCoreTests {
    @Test func startSendsAPendingLogoutAgain() async throws {
        let store = loggedInStore()
        store.remove(forKey: StorageKey.subscriberId)
        store.remove(forKey: StorageKey.subscriberData)
        // A recent ping too, so start sends only the logout.
        store.setString(recentRegistration, forKey: StorageKey.lastDeviceActivityAt)
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let transport = FakeTransport(response: .ok(#"{"subscriberId":"sub_n"}"#))
        let core = makeCore(transport: transport, store: store, secureStore: secureStore)

        await core.start()

        #expect(await waitUntil { pending(secureStore) == nil })
        let paths = await transport.recorded.map { $0.url?.lastPathComponent }
        #expect(paths == ["logout-subscriber"])
        await core.shutdown()
    }

    @Test func foregroundSendsAPendingLogoutAgain() async throws {
        let store = loggedInStore()
        store.remove(forKey: StorageKey.subscriberId)
        store.remove(forKey: StorageKey.subscriberData)
        store.setString(recentRegistration, forKey: StorageKey.lastDeviceActivityAt)
        let secureStore = FakeSecureStore()
        secureStore.setString(
            #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#, forKey: SecureStorageKey.pendingLogout)
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#), .ok(#"{"subscriberId":"sub_n"}"#),
            ])
        let lifecycle = FakeLifecycleObserver()
        let core = makeCore(
            transport: transport, store: store, secureStore: secureStore, lifecycle: lifecycle)

        // The retry on start fails and keeps the logout.
        await core.start()
        #expect(await waitUntil { await transport.recorded.count == 1 })
        #expect(pending(secureStore) != nil)

        lifecycle.emitDidBecomeActive()

        #expect(await waitUntil { pending(secureStore) == nil })
        let paths = await transport.recorded.map { $0.url?.lastPathComponent }
        #expect(paths == ["logout-subscriber", "logout-subscriber"])
        await core.shutdown()
    }

    @Test func aServerMoveClearsTheHashAndEmitsLoggedOut() async throws {
        // The daily re-register is due, and the server now has another subscriber for the
        // device (an erase, for example).
        let store = loggedInStore()
        store.remove(forKey: StorageKey.lastRegisteredAt)
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let transport = FakeTransport(
            response: .ok(#"{"deviceId":"dev_1","subscriberId":"sub_other"}"#))
        let core = makeCore(transport: transport, store: store, secureStore: secureStore)
        let events = EventLog(await core.eventStream())

        await core.start()

        #expect(await waitUntil { await events.contains(.subscriberLoggedOut) })
        #expect(await core.subscriberId() == nil)
        #expect(await core.currentSubscriber() == nil)
        #expect(secureStore.string(forKey: SecureStorageKey.identity) == nil)
        await core.shutdown()
    }

    @Test func resetKeepsAPendingLogout() async throws {
        let saved = #"{"deviceId":"dev_1","subscriberId":"sub_1"}"#
        let secureStore = FakeSecureStore()
        secureStore.setString(saved, forKey: SecureStorageKey.pendingLogout)
        let transport = FakeTransport(responses: [])
        let core = makeCore(transport: transport, store: dueStore(), secureStore: secureStore)

        try await core.reset()

        #expect(secureStore.string(forKey: SecureStorageKey.pendingLogout) == saved)
        #expect(await transport.recorded.isEmpty)
    }

    @Test func aLogoutThatFailsDuringResetIsKeptAndSentAgain() async throws {
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let store = loggedInStore()
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#),
                // The next start registers again; the server still links sub_1.
                .ok(#"{"deviceId":"dev_1","subscriberId":"sub_1"}"#),
                .ok(#"{"subscriberId":"sub_anon"}"#),
            ])
        let core = makeCore(transport: transport, store: store, secureStore: secureStore)
        let events = EventLog(await core.eventStream())

        // The logout error does not reach the caller.
        try await core.reset()

        #expect(await waitUntil { await events.contains(.subscriberLoggedOut) })
        #expect(await core.currentSubscriber() == nil)
        #expect(await core.deviceId() == nil)
        #expect(secureStore.string(forKey: SecureStorageKey.identity) == nil)
        // Kept, so the server still unlinks the old subscriber and its pushes stop.
        #expect(
            pending(secureStore)
                == PendingLogout(deviceId: "dev_1", subscriberId: "sub_1", hash: hashA))

        await core.start()

        #expect(await waitUntil { pending(secureStore) == nil })
        let paths = await transport.recorded.map { $0.url?.lastPathComponent }
        #expect(paths == ["logout-subscriber", "register-device", "logout-subscriber"])
        let retry = try await transport.requestData(at: 2)
        #expect(retry["deviceId"] as? String == "dev_1")
        #expect(retry["subscriberId"] as? String == "sub_1")
        await core.shutdown()
    }

    @Test func foregroundRegistersWhenTheFirstRegistrationFailed() async throws {
        let transport = FakeTransport(
            responses: [
                .failure(503, #"{"error":"unavailable"}"#),
                .ok(#"{"deviceId":"dev_1","subscriberId":"sub_anon"}"#),
            ]
        )
        let store = FakeStore()
        let lifecycle = FakeLifecycleObserver()
        let core = makeCore(transport: transport, store: store, lifecycle: lifecycle)

        await core.start()
        #expect(await core.deviceId() == nil)

        lifecycle.emitDidBecomeActive()

        #expect(await waitUntil { await core.deviceId() == "dev_1" })
        let paths = await transport.recorded.map { $0.url?.lastPathComponent }
        #expect(paths == ["register-device", "register-device"])
        await core.shutdown()
    }
}

/// Collects the events of a stream in the background.
private actor EventLog {
    private var events: [PushFireEvent] = []

    init(_ stream: AsyncStream<PushFireEvent>) {
        Task { await self.consume(stream) }
    }

    private func consume(_ stream: AsyncStream<PushFireEvent>) async {
        for await event in stream { events.append(event) }
    }

    func contains(_ event: PushFireEvent) -> Bool { events.contains(event) }
}
