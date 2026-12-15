import Foundation
import Testing

@testable import PushFire

/// A settable clock for the 24-hour check and the recovery backoff.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

private let t0 = Date(timeIntervalSince1970: 1_796_126_400)  // 2026-12-01 12:00 UTC

private func millis(_ date: Date) -> String {
    String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
}

private func notFound(_ code: String, _ message: String) -> FakeTransport.Response {
    .failure(
        404,
        #"{"error":"\#(message)","errors":[{"code":"\#(code)","message":"\#(message)"}]}"#
    )
}

private func oldShape(_ status: Int, _ message: String) -> FakeTransport.Response {
    .failure(status, #"{"error":"\#(message)"}"#)
}

private let registerOK = FakeTransport.Response.ok(
    #"{"message":"Device registered","deviceId":"dev_new","subscriberId":"sub_anon"}"#
)

private struct Harness {
    let transport: FakeTransport
    let store: FakeStore
    let clock: TestClock
    let devices: DeviceService
    let subscribers: SubscriberService
    let secureStore: FakeSecureStore

    var paths: [String] {
        get async { await transport.recorded.map { $0.url?.lastPathComponent ?? "" } }
    }
}

private func makeHarness(
    responses: [FakeTransport.Response],
    store: FakeStore,
    secureStore: FakeSecureStore = FakeSecureStore(),
    token: String = "fcm-token",
    start: Date = t0
) async -> Harness {
    let transport = FakeTransport(responses: responses)
    let clock = TestClock(start)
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
        now: { clock.now },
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
    return Harness(
        transport: transport,
        store: store,
        clock: clock,
        devices: devices,
        subscribers: subscribers,
        secureStore: secureStore
    )
}

private func registeredStore(
    at registeredAt: Date? = t0,
    preference: Bool? = true,
    lastPermission: Bool = true,
    subscriber: Subscriber? = nil
) -> FakeStore {
    var values: [String: Any] = [
        StorageKey.deviceId: "dev_old",
        StorageKey.fcmToken: "fcm-token",
        StorageKey.lastPermissionStatus: lastPermission,
    ]
    if let preference { values[StorageKey.notificationPreference] = preference }
    if let registeredAt { values[StorageKey.lastRegisteredAt] = millis(registeredAt) }
    if let subscriber, let id = subscriber.id {
        values[StorageKey.subscriberId] = id
        let json = try! JSONEncoder().encode(subscriber)
        values[StorageKey.subscriberData] = String(data: json, encoding: .utf8)!
    }
    return FakeStore(values)
}

private let loggedIn = Subscriber(id: "sub_1", deviceId: "dev_old", externalId: "user_1")

// MARK: - Daily re-register

@Suite struct DailyReRegister {
    @Test func notDueWithin24HoursSendsNothing() async throws {
        let h = await makeHarness(
            responses: [],
            store: registeredStore(at: t0.addingTimeInterval(-23 * 3600))
        )

        let device = try await h.devices.registerDevice()

        #expect(device?.id == "dev_old")
        #expect(await h.paths.isEmpty)
    }

    @Test func dueAfter24HoursPostsRegisterDeviceWithTheSameToken() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old","subscriberId":"sub_anon"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(-25 * 3600))
        )

        let device = try await h.devices.registerDevice()

        #expect(await h.paths == ["register-device"])
        #expect(await h.transport.recorded[0].httpMethod == "POST")
        let data = try await h.transport.requestData(at: 0)
        #expect(data["fcmToken"] as? String == "fcm-token")
        #expect(data["id"] == nil)
        #expect(device?.id == "dev_old")
        #expect(h.store.string(forKey: StorageKey.lastRegisteredAt) == millis(t0))
    }

    @Test func dueWhenNoTimeIsStored() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old"}"#)],
            store: registeredStore(at: nil)
        )

        _ = try await h.devices.registerDevice()

        #expect(await h.paths == ["register-device"])
    }

    @Test func dueWhenTheStoredTimeIsInTheFuture() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(3 * 86400))
        )

        _ = try await h.devices.registerDevice()

        #expect(await h.paths == ["register-device"])
    }

    @Test func runsOncePerDay() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(-2 * 86400))
        )

        _ = try await h.devices.registerDevice()
        h.clock.set(t0.addingTimeInterval(5 * 3600))
        _ = try await h.devices.registerDevice()

        #expect(await h.paths == ["register-device"])
    }

    @Test func changedTokenPatchesAndNeverPostsASecondDevice() async throws {
        let h = await makeHarness(
            responses: [.ok("{}")],
            store: registeredStore(at: t0.addingTimeInterval(-2 * 86400)),
            token: "new-token"
        )

        _ = try await h.devices.registerDevice()

        #expect(await h.paths == ["update-device"])
        let data = try await h.transport.requestData(at: 0)
        #expect(data["id"] as? String == "dev_old")
    }

    @Test func storesANewDeviceIdFromTheResponse() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_2"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(-2 * 86400))
        )

        let device = try await h.devices.registerDevice()

        #expect(device?.id == "dev_2")
        #expect(h.store.string(forKey: StorageKey.deviceId) == "dev_2")
    }

    @Test func clearsACachedSubscriberTheDeviceNoLongerBelongsTo() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old","subscriberId":"sub_anon"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(-2 * 86400), subscriber: loggedIn)
        )

        _ = try await h.devices.registerDevice()

        #expect(await h.subscribers.currentSubscriber() == nil)
        #expect(h.store.string(forKey: StorageKey.subscriberId) == nil)
    }

    @Test func keepsTheCachedSubscriberWhenTheIdsMatch() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"deviceId":"dev_old","subscriberId":"sub_1"}"#)],
            store: registeredStore(at: t0.addingTimeInterval(-2 * 86400), subscriber: loggedIn)
        )

        _ = try await h.devices.registerDevice()

        #expect(await h.subscribers.currentSubscriber()?.id == "sub_1")
    }

    @Test func clearDeviceDataRemovesTheRegistrationTime() async {
        let h = await makeHarness(responses: [], store: registeredStore())

        await h.devices.clearDeviceData()

        #expect(h.store.string(forKey: StorageKey.lastRegisteredAt) == nil)
    }
}

// MARK: - 404 recovery

@Suite struct DeviceNotFoundRecovery {
    @Test func updateRegistersThenRetriesOnceWithTheNewId() async throws {
        let h = await makeHarness(
            responses: [
                notFound("device_not_found", "Device not found with id: x"), registerOK,
                .ok("{}"),
            ],
            store: registeredStore()
        )

        let result = try await h.devices.setNotificationEnabled(false)

        #expect(result == .success)
        #expect(await h.paths == ["update-device", "register-device", "update-device"])
        #expect(try await h.transport.requestData(at: 0)["id"] as? String == "dev_old")
        #expect(try await h.transport.requestData(at: 1)["id"] == nil)
        let retry = try await h.transport.requestData(at: 2)
        #expect(retry["id"] as? String == "dev_new")
        #expect(retry["pushNotificationEnabled"] as? Bool == false)
        #expect(h.store.string(forKey: StorageKey.deviceId) == "dev_new")
    }

    @Test func recoveryInsideRegistrationDoesNotDeadlock() async throws {
        // The permission changed, so registration PATCHes. A 404 there must not call
        // registerDevice() again: it would await its own task and never finish.
        let h = await makeHarness(
            responses: [
                notFound("device_not_found", "Device does not exist"), registerOK, .ok("{}"),
            ],
            store: registeredStore(lastPermission: false)
        )

        let device = try await h.devices.registerDevice()

        #expect(device?.id == "dev_new")
        #expect(await h.paths == ["update-device", "register-device", "update-device"])
        #expect(try await h.transport.requestData(at: 2)["id"] as? String == "dev_new")
    }

    @Test func recoveryKeepsASavedOptOut() async throws {
        let h = await makeHarness(
            responses: [registerOK], store: registeredStore(preference: false))

        try await h.devices.recoverAndRetry(
            .api(
                message: "Device not found", code: "device_not_found", statusCode: 404,
                responseBody: nil)
        ) { _ in }

        #expect(h.store.bool(forKey: StorageKey.notificationPreference) == false)
        #expect(
            try await h.transport.requestData(at: 0)["pushNotificationEnabled"] as? Bool == false)
    }

    @Test func noLoopWhenRegisterDeviceAlsoFails() async throws {
        let h = await makeHarness(
            responses: [
                notFound("device_not_found", "Device not found"),
                .failure(500, #"{"errors":[{"code":"internal_error","message":"Internal"}]}"#),
            ],
            store: registeredStore()
        )

        await #expect(throws: PushFireError.self) {
            try await h.devices.setNotificationEnabled(false)
        }
        #expect(await h.paths == ["update-device", "register-device"])
    }

    @Test func backsOffAfterAFailedRecoveryThenTriesAgain() async throws {
        let h = await makeHarness(
            responses: [
                // Register succeeds, but the retry 404s again: the recovery failed.
                notFound("device_not_found", "Device not found"), registerOK,
                notFound("device_not_found", "Device not found"),
                // Within the backoff: the 404 comes back with no register-device.
                notFound("device_not_found", "Device not found"),
                // After the backoff: recovery runs again and succeeds.
                notFound("device_not_found", "Device not found"), registerOK, .ok("{}"),
            ],
            store: registeredStore()
        )

        await #expect(throws: PushFireError.self) {
            try await h.devices.setNotificationEnabled(false)
        }
        #expect(await h.paths.count == 3)

        await #expect(throws: PushFireError.self) {
            try await h.devices.setNotificationEnabled(false)
        }
        #expect(await h.paths.count == 4)

        h.clock.set(t0.addingTimeInterval(DeviceService.initialRecoveryBackoff))
        #expect(try await h.devices.setNotificationEnabled(false) == .success)
        #expect(
            await h.paths == [
                "update-device", "register-device", "update-device", "update-device",
                "update-device", "register-device", "update-device",
            ])
    }

    @Test func theBackoffStartsAt30SecondsDoublesAndStopsAtOneHour() async throws {
        let waits: [TimeInterval] = [30, 60, 120, 240, 480, 960, 1920, 3600, 3600]
        let failedRecovery = [
            notFound("device_not_found", "Device not found"), registerOK,
            notFound("device_not_found", "Device not found"),
        ]
        let blocked = [notFound("device_not_found", "Device not found")]
        let h = await makeHarness(
            responses: Array(waits.map { _ in failedRecovery + blocked }.joined()),
            store: registeredStore()
        )

        var now = t0
        var sent = 0
        for wait in waits {
            // A recovery runs and fails: update-device, register-device, update-device.
            h.clock.set(now)
            await #expect(throws: PushFireError.self) {
                try await h.devices.setNotificationEnabled(false)
            }
            sent += 3
            #expect(await h.paths.count == sent, "a recovery runs \(now.timeIntervalSince(t0))s in")

            // One second before the wait ends: only update-device, no recovery.
            h.clock.set(now.addingTimeInterval(wait - 1))
            await #expect(throws: PushFireError.self) {
                try await h.devices.setNotificationEnabled(false)
            }
            sent += 1
            #expect(await h.paths.count == sent, "still backing off \(wait - 1)s after a failure")

            now = now.addingTimeInterval(wait)
        }
    }

    @Test func gatewayNotFoundDoesNotStartARecovery() async throws {
        let h = await makeHarness(
            responses: [
                .failure(404, #"{"code":"NOT_FOUND","message":"Requested function was not found"}"#)
            ],
            store: registeredStore()
        )

        await #expect(throws: PushFireError.self) {
            try await h.devices.setNotificationEnabled(false)
        }
        #expect(await h.paths == ["update-device"])
    }

    @Test func subscriberNotFoundDoesNotStartARecovery() async throws {
        let h = await makeHarness(
            responses: [notFound("subscriber_not_found", "Subscriber not found")],
            store: registeredStore()
        )

        await #expect(throws: PushFireError.self) {
            try await h.devices.setNotificationEnabled(false)
        }
        #expect(await h.paths == ["update-device"])
    }

    @Test func loginWithTheOldShapeReRegistersAndRetries() async throws {
        let h = await makeHarness(
            responses: [oldShape(404, "Device not found"), registerOK, .ok(#"{"id":"sub_1"}"#)],
            store: registeredStore()
        )

        let subscriber = try await h.subscribers.login(
            externalId: "u_1", name: nil, email: nil, phone: nil, metadata: nil)

        #expect(await h.paths == ["login-subscriber", "register-device", "login-subscriber"])
        #expect(try await h.transport.requestData(at: 0)["deviceId"] as? String == "dev_old")
        #expect(try await h.transport.requestData(at: 2)["deviceId"] as? String == "dev_new")
        #expect(subscriber.id == "sub_1")
        #expect(subscriber.deviceId == "dev_new")
    }

    @Test func loginWithTheNewNotFoundCodeRecovers() async throws {
        let h = await makeHarness(
            responses: [
                notFound("not_found", "Device not found"), registerOK, .ok(#"{"id":"sub_1"}"#),
            ],
            store: registeredStore()
        )

        _ = try await h.subscribers.login(
            externalId: "u_1", name: nil, email: nil, phone: nil, metadata: nil)

        #expect(await h.paths == ["login-subscriber", "register-device", "login-subscriber"])
    }

    @Test func loginThrowsASecond404InsteadOfRetryingAgain() async throws {
        let h = await makeHarness(
            responses: [
                oldShape(404, "Device not found"), registerOK, oldShape(404, "Device not found"),
            ],
            store: registeredStore()
        )

        await #expect(throws: PushFireError.self) {
            try await h.subscribers.login(
                externalId: "u_1", name: nil, email: nil, phone: nil, metadata: nil)
        }
        #expect(await h.paths == ["login-subscriber", "register-device", "login-subscriber"])
    }

    @Test func logoutWithTheDeviceGoneReRegistersAndEndsLoggedOut() async throws {
        let h = await makeHarness(
            responses: [notFound("device_not_found", "Device not found"), registerOK],
            store: registeredStore(subscriber: loggedIn)
        )

        try await h.subscribers.logout()

        #expect(await h.paths == ["logout-subscriber", "register-device"])
        #expect(await h.subscribers.currentSubscriber() == nil)
        #expect(h.store.string(forKey: StorageKey.deviceId) == "dev_new")
    }

    @Test func logoutWithSubscriberDeviceNotFoundClearsWithoutAnError() async throws {
        let h = await makeHarness(
            responses: [notFound("subscriber_device_not_found", "Subscriber device not found")],
            store: registeredStore(subscriber: loggedIn)
        )

        try await h.subscribers.logout()

        #expect(await h.paths == ["logout-subscriber"])
        #expect(await h.subscribers.currentSubscriber() == nil)
    }
}

// MARK: - Subscriber erase

@Suite struct AfterASubscriberErase {
    @Test func deviceKeptLoginWorksWithTheCachedDeviceId() async throws {
        let h = await makeHarness(
            responses: [.ok(#"{"id":"sub_2"}"#)],
            store: registeredStore(subscriber: loggedIn)
        )

        let subscriber = try await h.subscribers.login(
            externalId: "user_1", name: nil, email: nil, phone: nil, metadata: nil)

        #expect(await h.paths == ["login-subscriber"])
        #expect(try await h.transport.requestData(at: 0)["deviceId"] as? String == "dev_old")
        #expect(subscriber.id == "sub_2")
        #expect(h.store.string(forKey: StorageKey.subscriberId) == "sub_2")
    }

    @Test func deviceDeletedLoginReRegistersRetriesAndStoresNewIds() async throws {
        let h = await makeHarness(
            responses: [
                notFound("not_found", "Device not found"), registerOK, .ok(#"{"id":"sub_2"}"#),
            ],
            store: registeredStore(subscriber: loggedIn)
        )

        let subscriber = try await h.subscribers.login(
            externalId: "user_1", name: nil, email: nil, phone: nil, metadata: nil)

        #expect(subscriber.id == "sub_2")
        #expect(subscriber.deviceId == "dev_new")
        #expect(h.store.string(forKey: StorageKey.subscriberId) == "sub_2")
    }
}
