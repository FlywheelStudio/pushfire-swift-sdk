import Foundation
import Testing

@testable import PushFire

private func makeCore(
    transport: FakeTransport,
    store: FakeStore = FakeStore(),
    secureStore: FakeSecureStore = FakeSecureStore(),
    permissions: FakePermissionProvider = FakePermissionProvider(status: .authorized),
    tokens: FakeTokenProvider = FakeTokenProvider(),
    lifecycle: FakeLifecycleObserver = FakeLifecycleObserver(),
    auth: FakeAuthProvider? = nil
) -> PushFireCore {
    PushFireCore(
        config: PushFireConfiguration(apiKey: "k", requestNotificationPermission: false),
        transport: transport,
        store: store,
        secureStore: secureStore,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: permissions,
        tokens: tokens,
        lifecycle: lifecycle,
        authProvider: auth,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2
    )
}

/// Waits for the next event, failing rather than hanging if none arrives.
///
/// Nanoseconds rather than `Duration`: this predates the package's iOS 16 floor, from
/// before `Duration` and `Task.sleep(for:)` (iOS 16+) were available to the package. It
/// is kept as-is because it works and there's no value in churning it now that the
/// floor has moved.
private func nextEvent(
    _ stream: AsyncStream<PushFireEvent>,
    timeoutNanoseconds: UInt64 = 2_000_000_000
) async -> PushFireEvent? {
    await withTaskGroup(of: PushFireEvent?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            return nil
        }
        let result = await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

@Test func startRegistersDeviceAndEmitsEvent() async throws {
    let transport = FakeTransport(response: .ok(#"{"id":"dev_1"}"#))
    let core = makeCore(transport: transport)
    let events = await core.eventStream()

    await core.start()

    let device = await core.currentDevice()
    #expect(device?.id == "dev_1")

    let event = await nextEvent(events)
    #expect(event == .deviceRegistered(device!))

    await core.shutdown()
}

@Test func startSurvivesFailedRegistration() async throws {
    // A failed auto-registration must not stop the SDK from working.
    let transport = FakeTransport(response: .failure(500, #"{"message":"nope"}"#))
    let core = makeCore(transport: transport)

    await core.start()

    let device = await core.currentDevice()
    #expect(device == nil)

    await core.shutdown()
}

@Test func tokenRefreshReRegistersAndEmits() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok("{}"), .ok("{}")]
    )
    let tokens = FakeTokenProvider()
    let core = makeCore(transport: transport, tokens: tokens)
    let events = await core.eventStream()

    await core.start()
    _ = await nextEvent(events)

    tokens.setFCM("rotated-token")
    tokens.emitRefresh("rotated-token")

    var sawRefresh = false
    for _ in 0..<4 {
        if await nextEvent(events) == .pushTokenRefreshed("rotated-token") {
            sawRefresh = true
            break
        }
    }
    #expect(sawRefresh)

    await core.shutdown()
}

@Test func foregroundSyncsPermissionChange() async throws {
    let transport = FakeTransport(responses: [.ok(#"{"id":"dev_1"}"#), .ok("{}")])
    let permissions = FakePermissionProvider(status: .authorized)
    let lifecycle = FakeLifecycleObserver()
    let core = makeCore(transport: transport, permissions: permissions, lifecycle: lifecycle)
    let events = await core.eventStream()

    await core.start()
    _ = await nextEvent(events)

    permissions.setStatus(.denied)
    lifecycle.emitDidBecomeActive()

    _ = await nextEvent(events)

    let recorded = await transport.recorded
    #expect(recorded.count == 2)
    #expect(recorded[1].url?.lastPathComponent == "update-device")

    await core.shutdown()
}

@Test func startSendsASessionPingAndForegroundRespectsTheThrottle() async throws {
    // Registered an hour ago: the daily re-register is not due, the 30-minute ping is.
    let hourAgo = String(Int64(((Date().timeIntervalSince1970 - 3600) * 1000).rounded(.down)))
    let store = FakeStore([
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "fcm-token",
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
        StorageKey.lastRegisteredAt: hourAgo,
    ])
    let transport = FakeTransport(responses: [.ok("{}")])
    let lifecycle = FakeLifecycleObserver()
    let core = makeCore(transport: transport, store: store, lifecycle: lifecycle)

    await core.start()

    #expect(await waitUntil { await transport.recorded.count == 1 })
    var recorded = await transport.recorded
    #expect(recorded.first?.url?.lastPathComponent == "update-device")

    // A foreground right after the launch ping sends nothing more.
    lifecycle.emitDidBecomeActive()
    try? await Task.sleep(nanoseconds: 100_000_000)
    recorded = await transport.recorded
    #expect(recorded.count == 1)

    await core.shutdown()
}

@Test func foregroundSendsASessionPingWhenDue() async throws {
    let store = FakeStore([
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "fcm-token",
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
        StorageKey.lastRegisteredAt: recentRegistration,
    ])
    let transport = FakeTransport(responses: [.ok("{}")])
    let lifecycle = FakeLifecycleObserver()
    let core = makeCore(transport: transport, store: store, lifecycle: lifecycle)

    await core.start()
    #expect(await transport.recorded.isEmpty)

    // The last device call was 31 minutes ago.
    let past = String(Int64(((Date().timeIntervalSince1970 - 31 * 60) * 1000).rounded(.down)))
    store.setString(past, forKey: StorageKey.lastRegisteredAt)
    lifecycle.emitDidBecomeActive()

    #expect(await waitUntil { await transport.recorded.count == 1 })
    let recorded = await transport.recorded
    #expect(recorded.first?.url?.lastPathComponent == "update-device")

    await core.shutdown()
}

@Test func authSignInLogsSubscriberIn() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok(#"{"id":"sub_1"}"#)]
    )
    let auth = FakeAuthProvider()
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    auth.emit(.signedIn(AuthUser(id: "u_1", name: "Jane", email: "", phone: nil)))

    var subscriber: Subscriber?
    for _ in 0..<20 {
        subscriber = await core.currentSubscriber()
        if subscriber != nil { break }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    #expect(subscriber?.externalId == "u_1")
    let data = try await transport.requestData(at: 1)
    #expect(data["name"] as? String == "Jane")
    // Empty strings from the auth system are normalised away, never sent as "".
    #expect(data["email"] == nil)

    await core.shutdown()
}

@Test func authSignInSkipsWhenAlreadyLoggedInAsSameUser() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok(#"{"id":"sub_1"}"#)]
    )
    let auth = FakeAuthProvider()
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    auth.emit(.signedIn(AuthUser(id: "u_1")))
    for _ in 0..<20 where await core.currentSubscriber() == nil {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    auth.emit(.signedIn(AuthUser(id: "u_1")))
    try? await Task.sleep(nanoseconds: 200_000_000)

    let recorded = await transport.recorded
    #expect(recorded.count == 2)

    await core.shutdown()
}

/// Polls until the predicate holds, so a test never depends on one fixed sleep.
private func waitUntil(
    attempts: Int = 20,
    _ condition: () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return await condition()
}

@Test func authSignOutLogsTheSubscriberOut() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok(#"{"id":"sub_1"}"#), .ok("{}")]
    )
    let auth = FakeAuthProvider()
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    auth.emit(.signedIn(AuthUser(id: "u_1")))
    #expect(await waitUntil { await core.isSubscriberLoggedIn() })

    auth.emit(.signedOut)

    #expect(await waitUntil { await core.currentSubscriber() == nil })
    let recorded = await transport.recorded
    #expect(recorded.count == 3)
    #expect(recorded[2].url?.lastPathComponent == "logout-subscriber")

    await core.shutdown()
}

@Test func authSignOutSurvivesAFailingLogout() async throws {
    // The server rejecting the logout must still clear the local session — and must not
    // kill the auth observer, or every later sign-in would be silently ignored.
    let transport = FakeTransport(
        responses: [
            .ok(#"{"id":"dev_1"}"#),
            .ok(#"{"id":"sub_1"}"#),
            .failure(500, #"{"message":"logout exploded"}"#),
            // The next login sends the failed logout first.
            .ok("{}"),
            .ok(#"{"id":"sub_2"}"#),
        ]
    )
    let auth = FakeAuthProvider()
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    auth.emit(.signedIn(AuthUser(id: "u_1")))
    #expect(await waitUntil { await core.isSubscriberLoggedIn() })

    auth.emit(.signedOut)
    #expect(await waitUntil { await core.currentSubscriber() == nil })

    auth.emit(.signedIn(AuthUser(id: "u_2")))
    #expect(await waitUntil { await core.currentSubscriber()?.externalId == "u_2" })

    await core.shutdown()
}

@Test func authSignInSurvivesAFailingLogin() async throws {
    // Auto-login is best-effort: a failure is logged, leaves no half-built session, and
    // leaves the observer able to handle the next event.
    let transport = FakeTransport(
        responses: [
            .ok(#"{"id":"dev_1"}"#),
            .failure(500, #"{"message":"login exploded"}"#),
            .ok(#"{"id":"sub_1"}"#),
        ]
    )
    let auth = FakeAuthProvider()
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    auth.emit(.signedIn(AuthUser(id: "u_1")))

    // The failed attempt reaches the transport but stores nothing.
    #expect(await waitUntil { await transport.recorded.count == 2 })
    #expect(await core.currentSubscriber() == nil)
    #expect(await core.isSubscriberLoggedIn() == false)

    auth.emit(.signedIn(AuthUser(id: "u_1")))
    #expect(await waitUntil { await core.currentSubscriber()?.externalId == "u_1" })

    await core.shutdown()
}

@Test func logoutEmitsLoggedOutEvenWhenTheServerRejectsIt() async throws {
    // The service clears local state whether or not the call succeeds, so a consumer
    // that only listens for the event would otherwise keep showing a logged-in user
    // that no longer exists. The error still propagates.
    let transport = FakeTransport(
        responses: [
            .ok(#"{"id":"dev_1"}"#),
            .ok(#"{"id":"sub_1"}"#),
            .failure(500, #"{"message":"logout exploded"}"#),
        ]
    )
    let core = makeCore(transport: transport)

    await core.start()
    _ = try await core.login(
        externalId: "u_1", name: nil, email: nil, phone: nil, metadata: nil
    )
    // Subscribed after the login so the stream carries only the logout event.
    let events = await core.eventStream()

    await #expect(throws: PushFireError.self) {
        try await core.logout()
    }

    #expect(await nextEvent(events) == .subscriberLoggedOut)
    #expect(await core.isSubscriberLoggedIn() == false)

    await core.shutdown()
}

@Test func resetClearsDeviceAndSubscriber() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok(#"{"id":"sub_1"}"#), .ok("{}")]
    )
    let store = FakeStore()
    let core = makeCore(transport: transport, store: store)

    await core.start()
    _ = try await core.login(
        externalId: "u_1", name: nil, email: nil, phone: nil, metadata: nil
    )

    try await core.reset()

    #expect(store.string(forKey: StorageKey.deviceId) == nil)
    #expect(store.string(forKey: StorageKey.subscriberId) == nil)
    let device = await core.currentDevice()
    #expect(device == nil)

    await core.shutdown()
}

// MARK: - Event contract

/// Collects events off the stream for a bounded window.
private actor EventCollector {
    private(set) var events: [PushFireEvent] = []
    func append(_ event: PushFireEvent) { events.append(event) }
}

private func deviceRegisteredCount(_ events: [PushFireEvent]) -> Int {
    events.filter {
        if case .deviceRegistered = $0 { return true }
        return false
    }.count
}

@Test func tokenRefreshEmitsOneDeviceRegisteredWhenPermissionAlsoChanged() async throws {
    // A token rotation that coincides with a permission change drives two code paths:
    // the coalesced permission check and the re-registration. Only one of them may
    // announce the device, or a consumer treating the event as "state changed,
    // re-render" double-fires. The Flutter SDK emits exactly one.
    let store = FakeStore([
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "old-token",
    ])
    let permissions = FakePermissionProvider(status: .authorized)
    let tokens = FakeTokenProvider(fcm: "old-token")
    let transport = FakeTransport(
        responses: Array(repeating: .ok(#"{"id":"dev_1"}"#), count: 6)
    )
    let core = makeCore(
        transport: transport, store: store, permissions: permissions, tokens: tokens)

    // start() registers and stores lastPermissionStatus, so the permission has to change
    // afterwards for the refresh to see a real change. Revoking it before start would
    // leave nothing for the check to detect.
    await core.start()

    // Subscribe after start so the auto-registration event is not counted.
    let events = await core.eventStream()
    let collector = EventCollector()
    let pump = Task {
        for await event in events { await collector.append(event) }
    }

    permissions.setStatus(.denied)
    tokens.setFCM("new-token")
    tokens.emitRefresh("new-token")

    // `.pushTokenRefreshed` is the last event `handleTokenRefresh` emits, so observing it
    // means the handler has finished and the `deviceRegistered` count is final.
    //
    // Waiting for that rather than sleeping a fixed window: a 500 ms sleep here passed
    // locally and failed on CI with zero events collected, because a contended runner
    // took tens of seconds to get through this handler. Any fixed window is a guess about
    // machine speed; this one is a guess about the SDK's own behaviour.
    let sawRefresh = await waitUntil(attempts: 200) {
        await collector.events.contains(.pushTokenRefreshed("new-token"))
    }
    pump.cancel()

    let collected = await collector.events
    #expect(sawRefresh)
    #expect(deviceRegisteredCount(collected) == 1)
}

@Test func shutdownReleasesTheTransport() async throws {
    // A URLSession outlives its owner until invalidated, so every configure/shutdown
    // cycle would otherwise leak one.
    let transport = FakeTransport(response: .ok(#"{"id":"dev_1"}"#))
    let core = makeCore(transport: transport)

    await core.start()
    #expect(transport.didClose == false)

    await core.shutdown()
    #expect(transport.didClose == true)
}

@Test func authSignInSendsAHashSetBeforehandForThatUser() async throws {
    let transport = FakeTransport(
        responses: [.ok(#"{"id":"dev_1"}"#), .ok(#"{"id":"sub_1"}"#)]
    )
    let auth = FakeAuthProvider()
    let hash = String(repeating: "c", count: 64)
    let core = makeCore(transport: transport, auth: auth)

    await core.start()
    try await core.setIdentityHash(hash, externalId: "u_1")
    auth.emit(.signedIn(AuthUser(id: "u_1")))
    for _ in 0..<20 where await core.currentSubscriber() == nil {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    let recorded = await transport.recorded
    #expect(recorded.count == 2)
    #expect(recorded[1].value(forHTTPHeaderField: "X-PushFire-Identity-Hash") == hash)

    await core.shutdown()
}
