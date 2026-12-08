import Foundation
import Testing

@testable import PushFire

// Decision 005: 409 device_token_exists on update-device, option A (Erik, 2026-12-07).

private let hashA = String(repeating: "a", count: 64)

private let tokenExists = FakeTransport.Response.failure(
    409,
    #"{"error":"Other device with FCM token already exists","errors":[{"code":"device_token_exists","message":"Other device with FCM token already exists"}]}"#
)

private func registered(_ deviceId: String, _ subscriberId: String) -> FakeTransport.Response {
    .ok(
        #"{"message":"Device registered","deviceId":"\#(deviceId)","subscriberId":"\#(subscriberId)"}"#
    )
}

/// A device `dev_old` with the old token. The token provider returns `fcm-token`, so the
/// next registration PATCHes update-device with a new token.
private func tokenChangedStore() -> FakeStore {
    FakeStore([
        StorageKey.deviceId: "dev_old",
        StorageKey.fcmToken: "old-token",
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
        StorageKey.lastRegisteredAt: recentRegistration,
        StorageKey.lastDeviceActivityAt: recentRegistration,
    ])
}

private func loggedIn(_ store: FakeStore) -> FakeStore {
    let subscriber = Subscriber(
        id: "sub_1", deviceId: "dev_old", externalId: "user_1", name: "Jane")
    store.setString("sub_1", forKey: StorageKey.subscriberId)
    store.setString(
        String(data: try! JSONEncoder().encode(subscriber), encoding: .utf8)!,
        forKey: StorageKey.subscriberData)
    return store
}

private func identity(_ externalId: String, _ hash: String) -> String {
    String(
        data: try! JSONEncoder().encode(IdentityCredential(externalId: externalId, hash: hash)),
        encoding: .utf8)!
}

private struct Services {
    let devices: DeviceService
    let subscribers: SubscriberService
}

private func makeServices(
    transport: FakeTransport,
    store: FakeStore,
    secureStore: FakeSecureStore = FakeSecureStore()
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
        tokens: FakeTokenProvider(),
        logger: logger,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2,
        recoveryDelay: .milliseconds(0)
    )
    let subscribers = SubscriberService(
        apiClient: apiClient, deviceService: devices, store: store, secureStore: secureStore,
        logger: logger)
    await devices.setSessionGeneration { await subscribers.currentGeneration() }
    await devices.setRegisteredSubscriberObserver { id, generation in
        _ = await subscribers.handleRegisteredSubscriber(id, requestGeneration: generation)
    }
    return Services(devices: devices, subscribers: subscribers)
}

private func makeCore(
    transport: FakeTransport,
    store: FakeStore,
    secureStore: FakeSecureStore = FakeSecureStore()
) -> PushFireCore {
    PushFireCore(
        config: PushFireConfiguration(apiKey: "k", requestNotificationPermission: false),
        transport: transport,
        store: store,
        secureStore: secureStore,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: FakePermissionProvider(status: .authorized),
        tokens: FakeTokenProvider(),
        lifecycle: FakeLifecycleObserver(),
        authProvider: nil,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2
    )
}

private func paths(_ transport: FakeTransport) async -> [String] {
    await transport.recorded.map { $0.url?.lastPathComponent ?? "" }
}

@Suite struct DeviceTokenConflictTests {
    @Test func a409RegistersTheNewTokenAndAdoptsTheReturnedDevice() async throws {
        let transport = FakeTransport(responses: [
            tokenExists, registered("dev_other", "sub_other"),
        ])
        let store = tokenChangedStore()
        let services = await makeServices(transport: transport, store: store)

        let device = try await services.devices.registerDevice()

        #expect(await paths(transport) == ["update-device", "register-device"])
        let body = try await transport.requestData(at: 1)
        #expect(body["fcmToken"] as? String == "fcm-token")
        #expect(body["id"] == nil)
        #expect(device?.id == "dev_other")
        #expect(store.string(forKey: StorageKey.deviceId) == "dev_other")
        #expect(store.string(forKey: StorageKey.fcmToken) == "fcm-token")
        let adopted = await services.devices.takeAdoptedDevice()
        #expect(adopted?.deviceId == "dev_other")
        #expect(adopted?.subscriberId == "sub_other")
        #expect(await services.devices.takeAdoptedDevice() == nil)
    }

    @Test func aRepeated409DoesNotLoop() async throws {
        // The first recovery fails, so the old token stays. The next 409 for the same
        // token in this session is not recovered again.
        let transport = FakeTransport(
            responses: [tokenExists, .failure(500, #"{"error":"boom"}"#), tokenExists])
        let store = tokenChangedStore()
        let services = await makeServices(transport: transport, store: store)

        await #expect(throws: PushFireError.self) { try await services.devices.registerDevice() }
        await #expect(throws: PushFireError.self) { try await services.devices.registerDevice() }

        #expect(await paths(transport) == ["update-device", "register-device", "update-device"])
        #expect(store.string(forKey: StorageKey.deviceId) == "dev_old")
        #expect(store.string(forKey: StorageKey.fcmToken) == "old-token")
    }

    @Test func theAdoptionDoesNotClearTheCachedSubscriber() async throws {
        let transport = FakeTransport(responses: [
            tokenExists, registered("dev_other", "sub_other"),
        ])
        let store = loggedIn(tokenChangedStore())
        let services = await makeServices(transport: transport, store: store)

        _ = try await services.devices.registerDevice()

        // The generic observer would clear sub_1 and its hash here.
        #expect(await services.subscribers.subscriberId() == "sub_1")
    }

    @Test func anAnonymousAppDetachesTheOtherSubscriberAndTakesNothingOver() async throws {
        let transport = FakeTransport(
            responses: [
                tokenExists, registered("dev_other", "sub_other"),
                .ok(#"{"message":"Subscriber logout successfully","subscriberId":"sub_new"}"#),
            ])
        let store = tokenChangedStore()
        let core = makeCore(transport: transport, store: store)

        await core.start()

        #expect(
            await paths(transport) == ["update-device", "register-device", "logout-subscriber"])
        let logout = try await transport.requestData(at: 2)
        #expect(logout["deviceId"] as? String == "dev_other")
        #expect(logout["subscriberId"] as? String == "sub_other")
        let request = await transport.recorded[2]
        #expect(request.value(forHTTPHeaderField: APIClient.identityHashHeader) == nil)
        #expect(await core.subscriberId() == nil)
        #expect(await core.currentSubscriber() == nil)
        #expect(await core.deviceId() == "dev_other")
        await core.shutdown()
    }

    @Test func aDetachThatFailsOnIdentityIsNotRetried() async throws {
        let transport = FakeTransport(
            response: .failure(
                401,
                #"{"error":"x","errors":[{"code":"identity_verification_required","message":"x"}]}"#
            ))
        let secureStore = FakeSecureStore()
        let services = await makeServices(
            transport: transport, store: tokenChangedStore(), secureStore: secureStore)
        let generation = await services.subscribers.currentGeneration()

        let outcome = await services.subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_other", subscriberId: "sub_other", generation: generation))

        #expect(outcome == .notDetached)
        #expect(secureStore.string(forKey: SecureStorageKey.pendingLogout) == nil)
        #expect(await services.subscribers.subscriberId() == nil)
    }

    // Backend decision 052 (PR #263): with identity verification on, a public-key logout of
    // an identified subscriber without a hash answers 401. The SDK keeps the adopted
    // device, stays anonymous, saves nothing, and sends the logout once.
    @Test func anIdentity401OnTheDetachKeepsTheDeviceAndStaysAnonymous() async throws {
        let transport = FakeTransport(
            responses: [
                tokenExists, registered("dev_other", "sub_identified"),
                .failure(
                    401,
                    #"{"error":"x","errors":[{"code":"identity_verification_required","message":"x"}]}"#
                ),
            ])
        let store = tokenChangedStore()
        let secureStore = FakeSecureStore()
        let lifecycle = FakeLifecycleObserver()
        let core = PushFireCore(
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

        await core.start()
        // A foreground must not send the logout again.
        lifecycle.emitDidBecomeActive()
        #expect(await waitUntil { await transport.recorded.count >= 3 })
        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(
            await paths(transport) == ["update-device", "register-device", "logout-subscriber"])
        #expect(await core.deviceId() == "dev_other")
        #expect(store.string(forKey: StorageKey.fcmToken) == "fcm-token")
        #expect(await core.subscriberId() == nil)
        #expect(await core.currentSubscriber() == nil)
        #expect(secureStore.string(forKey: SecureStorageKey.pendingLogout) == nil)
        await core.shutdown()
    }

    @Test func aDetachThatFailsOnTheNetworkIsSavedForARetry() async throws {
        let transport = FakeTransport(response: .failure(503, #"{"error":"unavailable"}"#))
        let secureStore = FakeSecureStore()
        let services = await makeServices(
            transport: transport, store: tokenChangedStore(), secureStore: secureStore)
        let generation = await services.subscribers.currentGeneration()

        let outcome = await services.subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_other", subscriberId: "sub_other", generation: generation))

        #expect(outcome == .notDetached)
        #expect(await services.subscribers.pendingLogoutSubscriberId() == "sub_other")
    }

    @Test func aLoggedInAppDetachesFirstThenLogsInAgainWithItsHash() async throws {
        let transport = FakeTransport(
            responses: [
                tokenExists, registered("dev_other", "sub_other"),
                .ok(#"{"message":"Subscriber logout successfully","subscriberId":"sub_new"}"#),
                .ok(#"{"subscriberId":"sub_1"}"#),
            ])
        let store = loggedIn(tokenChangedStore())
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let core = makeCore(transport: transport, store: store, secureStore: secureStore)
        let events = await core.eventStream()

        await core.start()

        // Detach first: on today's backend a login over an identified subscriber renames or
        // deletes it.
        #expect(
            await paths(transport) == [
                "update-device", "register-device", "logout-subscriber", "login-subscriber",
            ])
        let logout = try await transport.requestData(at: 2)
        #expect(logout["deviceId"] as? String == "dev_other")
        #expect(logout["subscriberId"] as? String == "sub_other")
        #expect(
            await transport.recorded[2].value(forHTTPHeaderField: APIClient.identityHashHeader)
                == nil)
        let login = try await transport.requestData(at: 3)
        #expect(login["deviceId"] as? String == "dev_other")
        #expect(login["externalId"] as? String == "user_1")
        #expect(login["name"] == nil)
        let request = await transport.recorded[3]
        #expect(request.value(forHTTPHeaderField: APIClient.identityHashHeader) == hashA)

        let subscriber = await core.currentSubscriber()
        #expect(subscriber?.id == "sub_1")
        #expect(subscriber?.deviceId == "dev_other")
        #expect(subscriber?.name == "Jane")
        let stored = try #require(secureStore.string(forKey: SecureStorageKey.identity))
        #expect(
            try JSONDecoder().decode(IdentityCredential.self, from: Data(stored.utf8))
                == IdentityCredential(externalId: "user_1", hash: hashA))

        var seen: [PushFireEvent] = []
        var iterator = events.makeAsyncIterator()
        while seen.count < 2, let event = await iterator.next() { seen.append(event) }
        #expect(seen.contains { if case .subscriberLoggedIn = $0 { true } else { false } })
        #expect(!seen.contains(.subscriberLoggedOut))
        await core.shutdown()
    }

    @Test func aLoggedInAppWhoseDetachFailsDoesNotLogInAndDoesNotRetry() async throws {
        let unauthorized = FakeTransport.Response.failure(
            401,
            #"{"error":"x","errors":[{"code":"identity_verification_required","message":"x"}]}"#
        )
        for detachFailure in [unauthorized, .failure(503, #"{"error":"unavailable"}"#)] {
            let transport = FakeTransport(
                responses: [tokenExists, registered("dev_other", "sub_identified"), detachFailure])
            let store = loggedIn(tokenChangedStore())
            let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)]
            )
            let lifecycle = FakeLifecycleObserver()
            let core = PushFireCore(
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

            await core.start()
            lifecycle.emitDidBecomeActive()
            #expect(await waitUntil { await transport.recorded.count >= 3 })
            try await Task.sleep(nanoseconds: 100_000_000)

            #expect(
                await paths(transport) == ["update-device", "register-device", "logout-subscriber"])
            #expect(await core.deviceId() == "dev_other")
            // No login over the other subscriber; the cached session stays as it was.
            #expect(await core.subscriberId() == "sub_1")
            #expect(secureStore.string(forKey: SecureStorageKey.pendingLogout) == nil)
            await core.shutdown()
        }
    }

    @Test func aLoggedInAppOnItsOwnSubscriberDoesNotLogInAgain() async throws {
        let services = await makeServices(
            transport: FakeTransport(responses: []), store: loggedIn(tokenChangedStore()))
        let generation = await services.subscribers.currentGeneration()

        let outcome = await services.subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_other", subscriberId: "sub_1", generation: generation))

        #expect(outcome == .unchanged)
    }

    @Test func aFailedLoginAgainClearsTheCachedSubscriber() async throws {
        let transport = FakeTransport(
            responses: [
                .ok(#"{"subscriberId":"sub_new"}"#),
                .failure(
                    401,
                    #"{"error":"x","errors":[{"code":"identity_verification_required","message":"x"}]}"#
                ),
            ])
        let secureStore = FakeSecureStore([SecureStorageKey.identity: identity("user_1", hashA)])
        let services = await makeServices(
            transport: transport, store: loggedIn(tokenChangedStore()), secureStore: secureStore)
        let generation = await services.subscribers.currentGeneration()

        let outcome = await services.subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_other", subscriberId: "sub_other", generation: generation))

        #expect(outcome == .loggedOut)
        #expect(await services.subscribers.subscriberId() == nil)
        #expect(secureStore.string(forKey: SecureStorageKey.identity) == nil)
    }

    @Test func aLoginOrLogoutSinceTheAdoptionWins() async throws {
        let transport = FakeTransport(responses: [])
        let services = await makeServices(transport: transport, store: tokenChangedStore())
        let stale = await services.subscribers.currentGeneration() - 1

        let outcome = await services.subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_other", subscriberId: "sub_other", generation: stale))

        #expect(outcome == .unchanged)
        #expect(await transport.recorded.isEmpty)
    }

    @Test func the409IsRecognizedByStatusAndCode() {
        #expect(
            PushFireError.api(
                message: "x", code: "device_token_exists", statusCode: 409, responseBody: nil
            ).isDeviceTokenExists)
        #expect(
            !PushFireError.api(message: "x", code: "conflict", statusCode: 409, responseBody: nil)
                .isDeviceTokenExists)
        #expect(
            !PushFireError.api(
                message: "x", code: "device_token_exists", statusCode: 400, responseBody: nil
            ).isDeviceTokenExists)
    }
}
