import Foundation
import PushFireAnalyticsCore
import Testing

@testable import PushFire

private let featureDisabledBody =
    #"{"error":"Push analytics is off","errors":[{"code":"feature_disabled","message":"Push analytics is off"}]}"#

private func event(_ id: String, _ type: MessageEvent.Kind = .opened) -> MessageEvent {
    MessageEvent(
        messageId: id,
        type: type,
        occurredAt: Date(timeIntervalSince1970: 1_796_205_600),
        origin: .app
    )
}

private func makeService(
    transport: FakeTransport,
    store: FakeStore = FakeStore(),
    sharedStorage: ExtensionSharedStorage? = nil,
    hasNotificationExtension: Bool? = nil,
    deviceId: String? = "dev_1"
) -> MessageAnalyticsService {
    let config = PushFireConfiguration(
        apiKey: "pf_pk_test",
        baseURL: URL(string: "https://api.example.test/functions/v1/")!
    )
    let logger = PushFireLogger(enabled: false)
    return MessageAnalyticsService(
        apiClient: APIClient(config: config, transport: transport, logger: logger),
        config: config,
        store: store,
        sharedStorage: sharedStorage,
        hasNotificationExtension: hasNotificationExtension,
        deviceId: { deviceId },
        logger: logger
    )
}

/// The `events` array of the request at `index`.
private func sentEvents(_ transport: FakeTransport, at index: Int) async throws -> [[String: Any]] {
    let data = try await transport.requestData(at: index)
    return try #require(data["events"] as? [[String: Any]])
}

// MARK: - Sending

@Test func recordedEventIsSentInTheContractShape() async throws {
    let transport = FakeTransport(
        response: .ok(
            #"{"message":"Events recorded","data":{"accepted":1,"duplicate":0,"rejected":0}}"#))
    let store = FakeStore()
    let service = makeService(transport: transport, store: store)

    await service.record([event("pfm_b_1")])

    let recorded = await transport.recorded
    #expect(recorded.count == 1)
    #expect(recorded[0].httpMethod == "POST")
    #expect(
        recorded[0].url?.absoluteString
            == "https://api.example.test/functions/v1/track-message-events")
    // The same auth header `update-device` gets.
    #expect(recorded[0].value(forHTTPHeaderField: "Authorization") == "Bearer pf_pk_test")

    let data = try await transport.requestData(at: 0)
    #expect(data["deviceId"] as? String == "dev_1")
    #expect(data["capabilities"] == nil)
    let events = try await sentEvents(transport, at: 0)
    #expect(events.count == 1)
    #expect(events[0]["messageId"] as? String == "pfm_b_1")
    #expect(events[0]["type"] as? String == "opened")
    #expect(events[0]["origin"] as? String == "app")
    #expect(events[0]["occurredAt"] as? String == "2026-12-02T10:00:00Z")

    #expect(await service.pendingEvents.isEmpty)
    #expect(store.string(forKey: StorageKey.messageEventQueue) == nil)
}

@Test func eventsAreSentWithoutADeviceId() async throws {
    let transport = FakeTransport(response: .ok("{}"))
    let service = makeService(transport: transport, deviceId: nil)

    await service.record([event("pfm_b_1")])

    let data = try await transport.requestData(at: 0)
    #expect(data["deviceId"] == nil)
    #expect(await service.pendingEvents.isEmpty)
}

// MARK: - Retry

@Test func failedSendKeepsTheEventsAndTheNextFlushSendsThemInOneBatch() async throws {
    let transport = FakeTransport(
        responses: [
            .failure(500, #"{"error":"boom"}"#),
            .failure(500, #"{"error":"boom"}"#),
            .ok("{}"),
        ])
    let store = FakeStore()
    let service = makeService(transport: transport, store: store)

    await service.record([event("pfm_b_1")])
    await service.record([event("pfm_b_2", .delivered)])

    #expect(await service.pendingEvents.map(\.messageId) == ["pfm_b_1", "pfm_b_2"])
    #expect(store.string(forKey: StorageKey.messageEventQueue) != nil)

    // The next launch or the next return to the foreground.
    await service.flush()

    #expect(await transport.recorded.count == 3)
    let events = try await sentEvents(transport, at: 2)
    #expect(events.map { $0["messageId"] as? String } == ["pfm_b_1", "pfm_b_2"])
    #expect(await service.pendingEvents.isEmpty)
}

@Test func networkFailureKeepsTheEvents() async throws {
    // A transport with no response throws, like an offline device.
    let transport = FakeTransport(responses: [])
    let service = makeService(transport: transport)

    await service.record([event("pfm_b_1")])

    #expect(await service.pendingEvents.count == 1)
}

@Test func queueSurvivesARelaunch() async throws {
    let store = FakeStore()
    let offline = makeService(transport: FakeTransport(responses: []), store: store)
    await offline.record([event("pfm_b_1")])

    // A new service on the same store is the next launch.
    let transport = FakeTransport(response: .ok("{}"))
    let relaunched = makeService(transport: transport, store: store)
    #expect(await relaunched.pendingEvents.map(\.messageId) == ["pfm_b_1"])

    await relaunched.flush()

    let events = try await sentEvents(transport, at: 0)
    #expect(events.map { $0["messageId"] as? String } == ["pfm_b_1"])
    #expect(store.string(forKey: StorageKey.messageEventQueue) == nil)
}

@Test func aPermanentRefusalDropsTheBatchAndStopsUntilTheNextLaunch() async throws {
    // 403 with another code (a key without devices:edit), 400 and 404 fail the same way on
    // every retry. A 404 means the function is missing: the endpoint never answers 404 for
    // a message id.
    for response in [
        FakeTransport.Response.failure(
            403, #"{"error":"No","errors":[{"code":"insufficient_scope","message":"No"}]}"#),
        .failure(404, #"{"error":"Requested function was not found"}"#),
        .failure(400, #"{"errors":[{"code":"validation_failed","message":"bad"}]}"#),
    ] {
        let transport = FakeTransport(responses: [response])
        let service = makeService(transport: transport)

        await service.record([event("pfm_b_1")])
        #expect(await service.pendingEvents.isEmpty)

        // No retry in this launch.
        await service.record([event("pfm_b_2")])
        await service.flush()
        #expect(await transport.recorded.count == 1)
    }
}

@Test func featureDisabledCountsTheCapabilitiesAsReported() async throws {
    // The backend records capabilities while the flag is off (decision 049). Without the
    // marker, every launch of a flag-off project would send them again.
    let transport = FakeTransport(response: .failure(403, featureDisabledBody))
    let store = FakeStore()
    let service = makeService(transport: transport, store: store, hasNotificationExtension: true)

    await service.flush()

    #expect(await transport.recorded.count == 1)
    #expect(store.string(forKey: StorageKey.reportedCapabilities) == "dev_1|true")

    let nextTransport = FakeTransport(responses: [])
    let nextLaunch = makeService(
        transport: nextTransport, store: store, hasNotificationExtension: true)
    await nextLaunch.flush()
    #expect(await nextTransport.recorded.isEmpty)
}

// MARK: - Dedupe and cap

@Test func sameMessageAndTypeIsQueuedOnce() async throws {
    let transport = FakeTransport(responses: [])
    let service = makeService(transport: transport)

    await service.record([event("pfm_b_1")])
    await service.record([event("pfm_b_1")])
    await service.record([event("pfm_b_1", .delivered)])

    #expect(await service.pendingEvents.count == 2)
    // The duplicate adds nothing, so it starts no request.
    #expect(await transport.recorded.count == 2)
}

@Test func queueIsCappedAt200AndSentIn100EventBatches() async throws {
    let store = FakeStore()
    let offline = makeService(transport: FakeTransport(responses: []), store: store)
    await offline.record((0..<250).map { event("pfm_b_\($0)") })

    #expect(await offline.pendingEvents.count == 200)
    #expect(await offline.pendingEvents.first?.messageId == "pfm_b_50")

    let transport = FakeTransport(responses: [.ok("{}"), .ok("{}")])
    let online = makeService(transport: transport, store: store)
    await online.flush()

    #expect(await transport.recorded.count == 2)
    #expect(try await sentEvents(transport, at: 0).count == 100)
    #expect(try await sentEvents(transport, at: 1).count == 100)
    #expect(await online.pendingEvents.isEmpty)
}

// MARK: - 403 feature_disabled

@Test func featureDisabledDropsTheQueueAndStopsUntilTheNextLaunch() async throws {
    let transport = FakeTransport(response: .failure(403, featureDisabledBody))
    let store = FakeStore()
    let service = makeService(transport: transport, store: store)

    await service.record([event("pfm_b_1"), event("pfm_b_2")])

    #expect(await service.pendingEvents.isEmpty)
    #expect(store.string(forKey: StorageKey.messageEventQueue) == nil)

    // No retry in this launch: not for new events, not for a flush.
    await service.record([event("pfm_b_3")])
    await service.flush()

    #expect(await transport.recorded.count == 1)
    #expect(await service.pendingEvents.isEmpty)

    // The next launch tries again.
    let nextTransport = FakeTransport(response: .ok("{}"))
    let nextLaunch = makeService(transport: nextTransport, store: store)
    await nextLaunch.record([event("pfm_b_4")])

    #expect(await nextTransport.recorded.count == 1)
}

// MARK: - Capabilities

@Test func capabilitiesAreSentOnceForARegisteredDevice() async throws {
    let transport = FakeTransport(responses: [.ok("{}")])
    let store = FakeStore()
    let service = makeService(transport: transport, store: store, hasNotificationExtension: true)

    await service.flush()

    let data = try await transport.requestData(at: 0)
    #expect(data["deviceId"] as? String == "dev_1")
    let capabilities = try #require(data["capabilities"] as? [String: Bool])
    #expect(capabilities == ["pushAnalytics": true, "notificationExtension": true])
    #expect((data["events"] as? [Any])?.isEmpty == true)

    // Not again while the value is the same, also not after a relaunch.
    await service.flush()
    let relaunchTransport = FakeTransport(responses: [])
    await makeService(transport: relaunchTransport, store: store, hasNotificationExtension: true)
        .flush()

    #expect(await transport.recorded.count == 1)
    #expect(await relaunchTransport.recorded.isEmpty)
}

@Test func capabilitiesAreSentAgainWhenTheValueChanges() async throws {
    let store = FakeStore()
    await makeService(
        transport: FakeTransport(response: .ok("{}")), store: store, hasNotificationExtension: false
    ).flush()

    // An app update added the extension.
    let transport = FakeTransport(response: .ok("{}"))
    await makeService(transport: transport, store: store, hasNotificationExtension: true).flush()

    let data = try await transport.requestData(at: 0)
    let capabilities = try #require(data["capabilities"] as? [String: Bool])
    #expect(capabilities["notificationExtension"] == true)
}

@Test func capabilitiesAreSentAgainForANewDevice() async throws {
    let store = FakeStore()
    await makeService(
        transport: FakeTransport(response: .ok("{}")), store: store, hasNotificationExtension: true
    ).flush()

    let transport = FakeTransport(response: .ok("{}"))
    await makeService(
        transport: transport, store: store, hasNotificationExtension: true, deviceId: "dev_2"
    ).flush()

    let data = try await transport.requestData(at: 0)
    #expect(data["deviceId"] as? String == "dev_2")
    #expect(data["capabilities"] != nil)
}

@Test func capabilitiesWaitForDeviceRegistration() async throws {
    let transport = FakeTransport(responses: [])
    let service = makeService(transport: transport, hasNotificationExtension: true, deviceId: nil)

    await service.flush()

    #expect(await transport.recorded.isEmpty)
}

@Test func failedCapabilitiesReportIsSentAgain() async throws {
    let transport = FakeTransport(responses: [.failure(500, "{}"), .ok("{}")])
    let service = makeService(transport: transport, hasNotificationExtension: false)

    await service.flush()
    await service.flush()

    #expect(await transport.recorded.count == 2)
    let data = try await transport.requestData(at: 1)
    #expect(data["capabilities"] != nil)
}

@Test func capabilitiesTravelWithQueuedEvents() async throws {
    let transport = FakeTransport(response: .ok("{}"))
    let service = makeService(transport: transport, hasNotificationExtension: true)

    await service.record([event("pfm_b_1")])

    #expect(await transport.recorded.count == 1)
    let data = try await transport.requestData(at: 0)
    #expect(data["capabilities"] != nil)
    #expect((data["events"] as? [Any])?.count == 1)
}

// MARK: - Notification extension storage

@Test func appSharesItsConfigWithTheExtension() async throws {
    let suite = "pushfire.tests.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let shared = try #require(ExtensionSharedStorage(appGroup: suite))
    let service = makeService(transport: FakeTransport(responses: []), sharedStorage: shared)

    await service.syncSharedConfig()

    #expect(
        shared.readConfig()
            == ExtensionSharedConfig(
                apiKey: "pf_pk_test",
                baseURL: URL(string: "https://api.example.test/functions/v1/")!,
                deviceId: "dev_1"
            ))
}

@Test func appSendsTheEventsTheExtensionCouldNotSend() async throws {
    let suite = "pushfire.tests.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let shared = try #require(ExtensionSharedStorage(appGroup: suite))
    shared.appendPendingEvent(
        MessageEvent(
            messageId: "pfm_b_9", type: .delivered, occurredAt: Date(), origin: .extension))
    let transport = FakeTransport(response: .ok("{}"))
    let service = makeService(transport: transport, sharedStorage: shared)

    await service.flush()

    let events = try await sentEvents(transport, at: 0)
    #expect(events.count == 1)
    #expect(events[0]["messageId"] as? String == "pfm_b_9")
    #expect(events[0]["origin"] as? String == "extension")
    #expect(shared.drainPendingEvents().isEmpty)
}

@Test func clearRemovesTheQueueAndTheCapabilitiesMarker() async throws {
    let transport = FakeTransport(responses: [.ok("{}")])
    let store = FakeStore()
    let service = makeService(transport: transport, store: store, hasNotificationExtension: true)
    await service.flush()
    await service.record([event("pfm_b_1")])
    #expect(await service.pendingEvents.count == 1)

    await service.clear()

    #expect(await service.pendingEvents.isEmpty)
    #expect(store.string(forKey: StorageKey.messageEventQueue) == nil)
    #expect(store.string(forKey: StorageKey.reportedCapabilities) == nil)
}

// MARK: - Foreground delivered

@Test func aForegroundDeliveryRecordedOfflineIsSentOnTheNextFlush() async throws {
    let transport = FakeTransport(responses: [.failure(503, "{}"), .ok("{}")])
    let service = makeService(transport: transport)

    await service.record([event("pfm_fg_off", .delivered)])
    #expect(await service.pendingEvents.map(\.messageId) == ["pfm_fg_off"])

    // The next return to the foreground.
    await service.flush()

    #expect(await transport.recorded.count == 2)
    let events = try await sentEvents(transport, at: 1)
    #expect(events.map { $0["type"] as? String } == ["delivered"])
    #expect(await service.pendingEvents.isEmpty)
}

@Test func featureDisabledStopsForegroundDeliveries() async throws {
    let transport = FakeTransport(response: .failure(403, featureDisabledBody))
    let service = makeService(transport: transport)

    await service.record([event("pfm_fg_1", .delivered)])
    await service.record([event("pfm_fg_2", .delivered)])
    await service.flush()

    #expect(await transport.recorded.count == 1)
    #expect(await service.pendingEvents.isEmpty)
}

@Test func aDeliveryTheExtensionClaimedIsNotSentByTheApp() async throws {
    let suite = "pushfire.tests.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let shared = try #require(ExtensionSharedStorage(appGroup: suite))
    #expect(shared.claimDelivery(of: "pfm_fg_nse"))
    let transport = FakeTransport(responses: [.ok("{}")])
    let service = makeService(transport: transport, sharedStorage: shared)

    await service.record([event("pfm_fg_nse", .delivered)])
    // An open of the same message is a different receipt and still goes out.
    await service.record([event("pfm_fg_nse", .opened)])

    #expect(await transport.recorded.count == 1)
    let events = try await sentEvents(transport, at: 0)
    #expect(events.map { $0["type"] as? String } == ["opened"])
}

@Test func theAppClaimsItsForegroundDeliveryForTheExtension() async throws {
    let suite = "pushfire.tests.\(UUID().uuidString)"
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let shared = try #require(ExtensionSharedStorage(appGroup: suite))
    let service = makeService(
        transport: FakeTransport(responses: [.ok("{}")]), sharedStorage: shared)

    await service.record([event("pfm_fg_app", .delivered)])

    #expect(!shared.claimDelivery(of: "pfm_fg_app"))
}
