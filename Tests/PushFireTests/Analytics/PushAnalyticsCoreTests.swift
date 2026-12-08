import Foundation
import PushFireAnalyticsCore
import Testing

@testable import PushFire

/// A store that already holds a registered device, so `start()` sends no registration
/// request and every recorded request belongs to push analytics.
private func registeredStore(_ extra: [String: Any] = [:]) -> FakeStore {
    var values: [String: Any] = [
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "fcm-token",
        // Recent: no daily re-register and no session ping at start.
        StorageKey.lastRegisteredAt: recentRegistration,
        StorageKey.lastDeviceActivityAt: recentRegistration,
    ]
    for (key, value) in extra {
        values[key] = value
    }
    return FakeStore(values)
}

private func makeCore(
    transport: FakeTransport,
    store: FakeStore,
    lifecycle: FakeLifecycleObserver = FakeLifecycleObserver(),
    hasNotificationExtension: Bool? = nil
) -> PushFireCore {
    PushFireCore(
        config: PushFireConfiguration(apiKey: "k", requestNotificationPermission: false),
        transport: transport,
        store: store,
        secureStore: FakeSecureStore(),
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: FakePermissionProvider(status: .authorized),
        tokens: FakeTokenProvider(),
        lifecycle: lifecycle,
        authProvider: nil,
        hasNotificationExtension: hasNotificationExtension,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2
    )
}

/// Waits until the transport has recorded `count` requests, without hanging when it never
/// does.
private func waitForRequests(_ transport: FakeTransport, count: Int) async -> [URLRequest] {
    for _ in 0..<100 {
        let recorded = await transport.recorded
        if recorded.count >= count { return recorded }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await transport.recorded
}

private func queued(_ ids: [String]) -> String {
    var queue = MessageEventQueue()
    for id in ids {
        queue.append(
            MessageEvent(messageId: id, type: .opened, occurredAt: Date(), origin: .app))
    }
    return queue.encoded()!
}

@Test func launchSendsTheEventsAPreviousLaunchKept() async throws {
    let transport = FakeTransport(response: .ok("{}"))
    let store = registeredStore([StorageKey.messageEventQueue: queued(["pfm_b_1", "pfm_b_2"])])
    let core = makeCore(transport: transport, store: store)

    await core.start()

    let recorded = await waitForRequests(transport, count: 1)
    #expect(recorded.count == 1)
    #expect(recorded[0].url?.lastPathComponent == "track-message-events")
    let data = try await transport.requestData(at: 0)
    #expect((data["events"] as? [Any])?.count == 2)

    await core.shutdown()
}

@Test func launchReportsTheExtensionForARegisteredDevice() async throws {
    let transport = FakeTransport(response: .ok("{}"))
    let core = makeCore(
        transport: transport, store: registeredStore(), hasNotificationExtension: true)

    await core.start()

    let recorded = await waitForRequests(transport, count: 1)
    #expect(recorded.count == 1)
    let data = try await transport.requestData(at: 0)
    #expect(data["deviceId"] as? String == "dev_1")
    let capabilities = try #require(data["capabilities"] as? [String: Bool])
    #expect(capabilities == ["pushAnalytics": true, "notificationExtension": true])

    await core.shutdown()
}

@Test func launchSendsNothingWithoutEventsOrCapabilities() async throws {
    let transport = FakeTransport(responses: [])
    let core = makeCore(transport: transport, store: registeredStore())

    await core.start()
    try? await Task.sleep(nanoseconds: 100_000_000)

    #expect(await transport.recorded.isEmpty)

    await core.shutdown()
}

@Test func foregroundSendsTheEventsAFailedSendKept() async throws {
    // The launch request fails. The return to the foreground sends the same event again.
    let transport = FakeTransport(responses: [.failure(503, "{}"), .ok("{}")])
    let lifecycle = FakeLifecycleObserver()
    let store = registeredStore([StorageKey.messageEventQueue: queued(["pfm_b_1"])])
    let core = makeCore(transport: transport, store: store, lifecycle: lifecycle)

    await core.start()
    _ = await waitForRequests(transport, count: 1)
    // The failed request is recorded before the service handles its error.
    for _ in 0..<50 where await core.pendingMessageEvents().isEmpty {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(await core.pendingMessageEvents().count == 1)

    lifecycle.emitDidBecomeActive()

    let recorded = await waitForRequests(transport, count: 2)
    #expect(recorded.count == 2)
    #expect(recorded[1].url?.lastPathComponent == "track-message-events")
    for _ in 0..<50 where await !core.pendingMessageEvents().isEmpty {
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(await core.pendingMessageEvents().isEmpty)

    await core.shutdown()
}

@Test func resetClearsTheQueue() async throws {
    let transport = FakeTransport(responses: [])
    let store = registeredStore([StorageKey.messageEventQueue: queued(["pfm_b_1"])])
    let core = makeCore(transport: transport, store: store)

    try await core.reset()

    #expect(await core.pendingMessageEvents().isEmpty)
    #expect(store.string(forKey: StorageKey.messageEventQueue) == nil)
}

@Test func configurationCarriesTheAppGroup() {
    let config = PushFireConfiguration(apiKey: "key", appGroup: "group.com.example.app")

    #expect(config.appGroup == "group.com.example.app")
    #expect(PushFireConfiguration(apiKey: "key").appGroup == nil)
    #expect(String(describing: config).contains("appGroup: group.com.example.app"))
}
