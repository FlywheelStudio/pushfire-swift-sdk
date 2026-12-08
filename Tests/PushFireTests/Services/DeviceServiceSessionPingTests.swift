import Foundation
import Testing

@testable import PushFire

/// A settable clock for the session-ping throttle.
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

private func makeService(
    transport: FakeTransport,
    store: FakeStore,
    clock: TestClock,
    permissions: FakePermissionProvider = FakePermissionProvider(status: .authorized)
) -> DeviceService {
    let config = PushFireConfiguration(apiKey: "k", requestNotificationPermission: false)
    return DeviceService(
        apiClient: APIClient(
            config: config,
            transport: transport,
            logger: PushFireLogger(enabled: false)
        ),
        config: config,
        store: store,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: permissions,
        tokens: FakeTokenProvider(),
        logger: PushFireLogger(enabled: false),
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2,
        now: { clock.now },
        recoveryDelay: .milliseconds(0)
    )
}

/// A device registered a day ago: the daily re-register is not yet due, and neither
/// time counts toward the 30-minute ping throttle.
private func registeredStore(at registeredAt: Date) -> FakeStore {
    FakeStore([
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "fcm-token",
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
        StorageKey.lastRegisteredAt: millis(registeredAt),
    ])
}

@Suite struct DeviceTimezoneTests {
    @Test func registerDeviceBodyCarriesTheTimezone() async throws {
        let transport = FakeTransport(response: .ok(#"{"id":"dev_1"}"#))
        let service = makeService(
            transport: transport, store: FakeStore(), clock: TestClock(t0))

        _ = try await service.registerDevice()

        let recorded = await transport.recorded
        #expect(recorded.count == 1)
        #expect(recorded[0].url?.lastPathComponent == "register-device")
        let data = try await transport.requestData(at: 0)
        #expect(data["timezone"] as? String == "Europe/Madrid")
    }

    @Test func updateDeviceBodyCarriesTheTimezone() async throws {
        let transport = FakeTransport(response: .ok("{}"))
        let store = registeredStore(at: t0)
        // A new token makes registerDevice() PATCH update-device.
        store.setString("old-token", forKey: StorageKey.fcmToken)
        let service = makeService(transport: transport, store: store, clock: TestClock(t0))

        _ = try await service.registerDevice()

        let recorded = await transport.recorded
        #expect(recorded.count == 1)
        #expect(recorded[0].url?.lastPathComponent == "update-device")
        let data = try await transport.requestData(at: 0)
        #expect(data["timezone"] as? String == "Europe/Madrid")
    }

    @Test func setNotificationEnabledBodyCarriesTheTimezone() async throws {
        let transport = FakeTransport(response: .ok("{}"))
        let service = makeService(
            transport: transport, store: registeredStore(at: t0), clock: TestClock(t0))

        _ = try await service.setNotificationEnabled(false)

        let data = try await transport.requestData(at: 0)
        #expect(data["timezone"] as? String == "Europe/Madrid")
    }

    @Test func encodedDeviceUsesTheTimezoneKeyAndOmitsNil() throws {
        let with = Device(
            fcmToken: "tok", os: "ios", osVersion: "18.0", language: "en_US",
            manufacturer: "Apple", model: "iPhone", appVersion: "1.0.0",
            pushNotificationEnabled: true, timezone: "America/New_York")
        let json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(with))
                as? [String: Any])
        #expect(json["timezone"] as? String == "America/New_York")
        #expect(with.with(id: "dev_1").timezone == "America/New_York")

        let without = Device(
            fcmToken: "tok", os: "ios", osVersion: "18.0", language: "en_US",
            manufacturer: "Apple", model: "iPhone", appVersion: "1.0.0",
            pushNotificationEnabled: true)
        let bare = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(without))
                as? [String: Any])
        #expect(bare["timezone"] == nil)
    }
}

@Suite struct DeviceServiceSessionPingTests {
    // Issue #16, case 4: the ping sent the full body with the stored token. If a
    // token-refresh PATCH was in flight and the ping landed last, the server kept the old
    // token. The ping now sends only the id and the time zone (PATCH is partial).
    @Test func sendsOnlyTheIdAndTheTimeZoneToUpdateDevice() async throws {
        let transport = FakeTransport(response: .ok("{}"))
        let clock = TestClock(t0)
        let service = makeService(
            transport: transport, store: registeredStore(at: t0 - 3600), clock: clock)

        await service.sendSessionPingIfDue()

        let recorded = await transport.recorded
        #expect(recorded.count == 1)
        #expect(recorded[0].httpMethod == "PATCH")
        #expect(recorded[0].url?.lastPathComponent == "update-device")
        let body = try JSONSerialization.jsonObject(with: try #require(recorded[0].httpBody))
        let data = try #require((body as? [String: Any])?["data"] as? [String: Any])
        #expect(Set(data.keys) == ["id", "timezone"])
        #expect(data["id"] as? String == "dev_1")
        #expect(data["timezone"] as? String == "Europe/Madrid")
    }

    @Test func pingNeedsNoStoredToken() async throws {
        let transport = FakeTransport(response: .ok("{}"))
        let store = registeredStore(at: t0 - 3600)
        store.remove(forKey: StorageKey.fcmToken)
        let service = makeService(transport: transport, store: store, clock: TestClock(t0))

        await service.sendSessionPingIfDue()

        #expect(await transport.recorded.count == 1)
    }

    @Test func throttlesToOncePerThirtyMinutes() async throws {
        let transport = FakeTransport(responses: [.ok("{}"), .ok("{}")])
        let clock = TestClock(t0)
        let store = registeredStore(at: t0 - 3600)
        let service = makeService(transport: transport, store: store, clock: clock)

        await service.sendSessionPingIfDue()
        #expect(await transport.recorded.count == 1)

        clock.set(t0 + 29 * 60)
        await service.sendSessionPingIfDue()
        #expect(await transport.recorded.count == 1)

        clock.set(t0 + 30 * 60)
        await service.sendSessionPingIfDue()
        #expect(await transport.recorded.count == 2)
    }

    @Test func throttleSurvivesARelaunch() async throws {
        // The last-ping time lives in the store, so a new service (a relaunch) with the
        // same store respects it.
        let transport = FakeTransport(responses: [.ok("{}")])
        let clock = TestClock(t0)
        let store = registeredStore(at: t0 - 3600)

        await makeService(transport: transport, store: store, clock: clock)
            .sendSessionPingIfDue()
        clock.set(t0 + 10 * 60)
        await makeService(transport: transport, store: store, clock: clock)
            .sendSessionPingIfDue()

        #expect(await transport.recorded.count == 1)
    }

    @Test func aRecentRegisterDeviceCountsAsThePing() async throws {
        let transport = FakeTransport(responses: [])
        let clock = TestClock(t0)
        let service = makeService(
            transport: transport, store: registeredStore(at: t0 - 10 * 60), clock: clock)

        await service.sendSessionPingIfDue()

        #expect(await transport.recorded.isEmpty)
    }

    @Test func aRecentUpdateDeviceCountsAsThePing() async throws {
        let transport = FakeTransport(responses: [.ok("{}")])
        let clock = TestClock(t0)
        let service = makeService(
            transport: transport, store: registeredStore(at: t0 - 3600), clock: clock)

        _ = try await service.setNotificationEnabled(false)
        clock.set(t0 + 5 * 60)
        await service.sendSessionPingIfDue()

        #expect(await transport.recorded.count == 1)
    }

    @Test func skipsWithoutARegisteredDevice() async throws {
        let transport = FakeTransport(responses: [])
        let service = makeService(
            transport: transport, store: FakeStore(), clock: TestClock(t0))

        await service.sendSessionPingIfDue()

        #expect(await transport.recorded.isEmpty)
    }

    @Test func aFailedPingDoesNotThrowAndWaitsForTheNextWindow() async throws {
        let transport = FakeTransport(responses: [
            .failure(500, #"{"message":"down"}"#), .ok("{}"),
        ])
        let clock = TestClock(t0)
        let service = makeService(
            transport: transport, store: registeredStore(at: t0 - 3600), clock: clock)

        await service.sendSessionPingIfDue()
        clock.set(t0 + 60)
        await service.sendSessionPingIfDue()
        #expect(await transport.recorded.count == 1)

        clock.set(t0 + 31 * 60)
        await service.sendSessionPingIfDue()
        #expect(await transport.recorded.count == 2)
    }

    @Test func aFutureTimeFromAClockChangeDoesNotBlockThePing() async throws {
        let transport = FakeTransport(response: .ok("{}"))
        let store = registeredStore(at: t0 - 3600)
        store.setString(millis(t0 + 3600), forKey: StorageKey.lastDeviceActivityAt)
        let service = makeService(transport: transport, store: store, clock: TestClock(t0))

        await service.sendSessionPingIfDue()

        #expect(await transport.recorded.count == 1)
    }
}
