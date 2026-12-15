import Foundation
import PushFireAnalyticsCore
import Testing
import UserNotifications

@testable import PushFireNotificationExtension

// MARK: - Fakes

/// Records requests and gives one scripted result.
final class FakeDeliveryTransport: DeliveryTransport, @unchecked Sendable {
    enum Behavior {
        case status(Int, String)
        case offline
        case timedOut
        /// Does not return until `release()` is called.
        case hang
    }

    private let lock = NSLock()
    private let behavior: Behavior
    private var requests: [URLRequest] = []
    private let gate: AsyncStream<Void>
    private let gateContinuation: AsyncStream<Void>.Continuation

    init(_ behavior: Behavior) {
        self.behavior = behavior
        var capture: AsyncStream<Void>.Continuation!
        self.gate = AsyncStream { capture = $0 }
        self.gateContinuation = capture
    }

    var recorded: [URLRequest] { lock.withLock { requests } }

    func release() {
        gateContinuation.yield(())
        gateContinuation.finish()
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        lock.withLock { requests.append(request) }
        switch behavior {
        case .status(let code, let body):
            return (Data(body.utf8), code)
        case .offline:
            throw URLError(.notConnectedToInternet)
        case .timedOut:
            throw URLError(.timedOut)
        case .hang:
            for await _ in gate {}
            return (Data("{}".utf8), 200)
        }
    }
}

/// Counts content handler calls and lets a test wait for one.
private final class HandlerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    var callCount: Int { lock.withLock { bodies.count } }
    var deliveredBodies: [String] { lock.withLock { bodies } }

    func record(_ content: UNNotificationContent) {
        lock.withLock { bodies.append(content.body) }
    }

    func waitForCall() async -> Bool {
        for _ in 0..<150 {
            if callCount > 0 { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }
}

// Each service gets its own `DeliverySession`: tests run in parallel, and one test's
// `403 feature_disabled` must not stop the others.

private final class KeyedService: PushFireNotificationService {
    override init() {
        super.init()
        session = DeliverySession()
    }
    override var appGroup: String? { nil }
    override var apiKey: String? { "pf_pk_override" }
}

private final class GroupService: PushFireNotificationService {
    override init() {
        super.init()
        session = DeliverySession()
    }
    override var appGroup: String? { nil }
}

private final class OverridingGroupService: PushFireNotificationService {
    override init() {
        super.init()
        session = DeliverySession()
    }
    override var appGroup: String? { nil }
    override var apiKey: String? { "pf_pk_override" }
    override var baseURL: URL? { URL(string: "https://override.example.test/v1/") }
}

private func request(_ userInfo: [AnyHashable: Any]) -> UNNotificationRequest {
    let content = UNMutableNotificationContent()
    content.body = "Hello"
    content.userInfo = userInfo
    return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
}

private var pushFirePayload: [AnyHashable: Any] {
    [
        "aps": ["alert": "Hello", "mutable-content": 1],
        "pf_mid": "pfm_b_3f2504e0",
    ]
}

private func sharedStorage() throws -> (ExtensionSharedStorage, String) {
    let suite = "pushfire.tests.\(UUID().uuidString)"
    return (try #require(ExtensionSharedStorage(appGroup: suite)), suite)
}

private func sentBody(_ transport: FakeDeliveryTransport) throws -> [String: Any] {
    let body = try #require(transport.recorded.first?.httpBody)
    let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    return try #require(json["data"] as? [String: Any])
}

// MARK: - The content handler is always called

@Test func pushFirePushIsReportedThenShown() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    let service = KeyedService()
    service.transport = transport

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    #expect(probe.deliveredBodies == ["Hello"])

    let sent = try #require(transport.recorded.first)
    #expect(sent.httpMethod == "POST")
    #expect(
        sent.url?.absoluteString == "https://api.pushfire.app/functions/v1/track-message-events")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer pf_pk_override")
    // A short timeout: the notification waits for the report.
    #expect(sent.timeoutInterval == 3)

    let data = try sentBody(transport)
    #expect(data["capabilities"] == nil)
    let events = try #require(data["events"] as? [[String: Any]])
    #expect(events.count == 1)
    #expect(events[0]["messageId"] as? String == "pfm_b_3f2504e0")
    #expect(events[0]["type"] as? String == "delivered")
    #expect(events[0]["origin"] as? String == "extension")
    #expect(events[0]["occurredAt"] is String)
}

@Test func notificationIsShownWhenTheRequestFails() async throws {
    for behavior in [
        FakeDeliveryTransport.Behavior.offline,
        .status(500, "{}"),
        .status(403, #"{"error":"Off","errors":[{"code":"feature_disabled","message":"Off"}]}"#),
    ] {
        let transport = FakeDeliveryTransport(behavior)
        let probe = HandlerProbe()
        let service = KeyedService()
        service.transport = transport

        service.didReceive(request(pushFirePayload)) { probe.record($0) }

        #expect(await probe.waitForCall())
        #expect(probe.callCount == 1)
        #expect(transport.recorded.count == 1)
    }
}

@Test func notificationIsShownWhenThereIsNoConfig() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    // No App Group and no API key override.
    let service = GroupService()
    service.transport = transport

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    // No network call to wait for: the handler runs before `didReceive` returns.
    #expect(probe.callCount == 1)
    #expect(transport.recorded.isEmpty)
}

@Test func notificationFromAnotherSenderIsShownWithoutAReport() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    let service = KeyedService()
    service.transport = transport

    service.didReceive(request(["aps": ["alert": "Hello"]])) { probe.record($0) }

    #expect(probe.callCount == 1)
    #expect(transport.recorded.isEmpty)
}

/// Keeps the content objects the handler gets.
private final class ContentProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UNNotificationContent] = []

    var contents: [UNNotificationContent] { lock.withLock { stored } }

    func record(_ content: UNNotificationContent) {
        lock.withLock { stored.append(content) }
    }
}

private func richContent(_ userInfo: [AnyHashable: Any]) -> UNNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = "Title"
    content.subtitle = "Subtitle"
    content.body = "Body"
    content.badge = 3
    content.sound = .default
    content.categoryIdentifier = "reply"
    content.threadIdentifier = "thread-1"
    content.targetContentIdentifier = "target-1"
    content.userInfo = userInfo
    return content
}

private func expectUnchanged(
    _ delivered: UNNotificationContent?, _ sent: UNNotificationContent,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard let delivered else {
        Issue.record("the handler got no content", sourceLocation: sourceLocation)
        return
    }
    #expect(delivered.title == sent.title, sourceLocation: sourceLocation)
    #expect(delivered.subtitle == sent.subtitle, sourceLocation: sourceLocation)
    #expect(delivered.body == sent.body, sourceLocation: sourceLocation)
    #expect(delivered.badge == sent.badge, sourceLocation: sourceLocation)
    #expect(delivered.sound == sent.sound, sourceLocation: sourceLocation)
    #expect(delivered.categoryIdentifier == sent.categoryIdentifier, sourceLocation: sourceLocation)
    #expect(delivered.threadIdentifier == sent.threadIdentifier, sourceLocation: sourceLocation)
    #expect(
        delivered.targetContentIdentifier == sent.targetContentIdentifier,
        sourceLocation: sourceLocation)
    #expect(delivered.attachments.isEmpty, sourceLocation: sourceLocation)
    #expect(
        NSDictionary(dictionary: delivered.userInfo).isEqual(to: sent.userInfo),
        sourceLocation: sourceLocation)
}

@Test func contentFromAnotherSenderIsDeliveredUnchanged() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = ContentProbe()
    let service = KeyedService()
    service.transport = transport
    let content = richContent(["aps": ["alert": "Hi", "mutable-content": 1], "custom": "x"])
    let request = UNNotificationRequest(identifier: "n1", content: content, trigger: nil)

    service.didReceive(request) { probe.record($0) }

    #expect(probe.contents.count == 1)
    expectUnchanged(probe.contents.first, content)
    #expect(transport.recorded.isEmpty)
}

@Test func aPushFirePushIsDeliveredUnchanged() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = ContentProbe()
    let service = KeyedService()
    service.transport = transport
    let content = richContent(pushFirePayload.merging(["link": "app://x"]) { $1 })
    let request = UNNotificationRequest(identifier: "n2", content: content, trigger: nil)

    service.didReceive(request) { probe.record($0) }

    #expect(await waitUntil { probe.contents.count == 1 })
    expectUnchanged(probe.contents.first, content)
    #expect(transport.recorded.count == 1)
}

@Test func aReportThatTimesOutStillShowsTheNotificationAndKeepsTheEvent() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let transport = FakeDeliveryTransport(.timedOut)
    let probe = HandlerProbe()
    let service = KeyedService()
    service.transport = transport
    service.storageOverride = storage

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    #expect(storage.drainPendingEvents().count == 1)
}

@Test func theReportUsesTheTimeoutOfTheSubclass() async throws {
    final class QuickService: PushFireNotificationService {
        override init() {
            super.init()
            session = DeliverySession()
        }
        override var appGroup: String? { nil }
        override var apiKey: String? { "pf_pk_k" }
        override var deliveryReportTimeout: TimeInterval { 1.5 }
    }
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    let service = QuickService()
    service.transport = transport

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    #expect(transport.recorded.first?.timeoutInterval == 1.5)
}

@Test func timeExpiryShowsTheNotificationOneTimeOnly() async throws {
    let transport = FakeDeliveryTransport(.hang)
    let probe = HandlerProbe()
    let service = KeyedService()
    service.transport = transport

    service.didReceive(request(pushFirePayload)) { probe.record($0) }
    #expect(probe.callCount == 0)

    // iOS calls this when the extension is out of time.
    service.serviceExtensionTimeWillExpire()
    #expect(probe.callCount == 1)

    // The late reply must not call the handler again.
    transport.release()
    try? await Task.sleep(nanoseconds: 200_000_000)
    service.serviceExtensionTimeWillExpire()

    #expect(probe.callCount == 1)
}

@Test func timeExpiryWithoutADeliveryDoesNothing() {
    KeyedService().serviceExtensionTimeWillExpire()
}

// MARK: - Config

@Test func extensionReadsItsConfigFromTheAppGroup() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    storage.writeConfig(
        ExtensionSharedConfig(
            apiKey: "pf_pk_shared",
            baseURL: URL(string: "https://shared.example.test/functions/v1/")!,
            deviceId: "dev_1"
        ))
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    let service = GroupService()
    service.transport = transport
    service.storageOverride = storage

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    let sent = try #require(transport.recorded.first)
    #expect(
        sent.url?.absoluteString
            == "https://shared.example.test/functions/v1/track-message-events")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer pf_pk_shared")
    #expect(try sentBody(transport)["deviceId"] as? String == "dev_1")
}

/// A bundle directory whose Info.plist has `values`.
private func bundle(infoPlist values: [String: String]) throws -> Bundle {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("PushFireTests-\(UUID().uuidString).appex")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var plist = values
    plist["CFBundleIdentifier"] = "app.pushfire.tests.\(UUID().uuidString)"
    let data = try PropertyListSerialization.data(
        fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url.appendingPathComponent("Info.plist"))
    return try #require(Bundle(url: url))
}

@Test func theDefaultAppGroupIsReadFromInfoPlist() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    storage.writeConfig(
        ExtensionSharedConfig(
            apiKey: "pf_pk_plist", baseURL: TrackMessageEventsRequest.defaultBaseURL,
            deviceId: "dev_1"))
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let probe = HandlerProbe()
    // The base class, no overrides: only the Info.plist names the App Group.
    let service = PushFireNotificationService()
    service.session = DeliverySession()
    service.transport = transport
    service.infoBundle = try bundle(
        infoPlist: [PushFireNotificationService.appGroupInfoPlistKey: suite])

    #expect(service.appGroup == suite)
    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    let sent = try #require(transport.recorded.first)
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer pf_pk_plist")
}

@Test func theDefaultAppGroupIsNilWithoutTheInfoPlistKey() throws {
    let service = PushFireNotificationService()
    service.infoBundle = try bundle(infoPlist: [:])

    #expect(service.appGroup == nil)
}

@Test func subclassValuesWinOverTheAppGroup() throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    storage.writeConfig(
        ExtensionSharedConfig(
            apiKey: "pf_pk_shared",
            baseURL: URL(string: "https://shared.example.test/functions/v1/")!,
            deviceId: "dev_1"
        ))

    let target = OverridingGroupService().reportTarget(storage: storage)

    #expect(
        target
            == DeliveryReporter.Target(
                apiKey: "pf_pk_override",
                baseURL: URL(string: "https://override.example.test/v1/")!,
                deviceId: "dev_1"
            ))
}

@Test func thereIsNoTargetWithoutAnAPIKey() throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

    // An App Group the app has not written to yet.
    #expect(GroupService().reportTarget(storage: storage) == nil)
    #expect(GroupService().reportTarget(storage: nil) == nil)
}

// MARK: - Events the extension could not send

@Test func failedReportIsKeptForTheApp() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let transport = FakeDeliveryTransport(.offline)
    let probe = HandlerProbe()
    let service = KeyedService()
    service.transport = transport
    service.storageOverride = storage

    service.didReceive(request(pushFirePayload)) { probe.record($0) }

    #expect(await probe.waitForCall())
    let kept = storage.drainPendingEvents()
    #expect(kept.count == 1)
    #expect(kept.first?.messageId == "pfm_b_3f2504e0")
    #expect(kept.first?.origin == .extension)
}

@Test func reporterOutcomes() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let target = DeliveryReporter.Target(
        apiKey: "k", baseURL: TrackMessageEventsRequest.defaultBaseURL, deviceId: nil)
    let event = MessageEvent(
        messageId: "pfm_b_1", type: .delivered, occurredAt: Date(), origin: .extension)
    func reporter(_ behavior: FakeDeliveryTransport.Behavior) -> DeliveryReporter {
        DeliveryReporter(
            transport: FakeDeliveryTransport(behavior), storage: storage, timeout: 3,
            session: DeliverySession())
    }

    #expect(await reporter(.status(200, "{}")).report(event, to: target) == .sent)
    #expect(storage.drainPendingEvents().isEmpty)

    // Push analytics is off for the project: the event is dropped, not kept.
    let disabled = #"{"error":"Off","errors":[{"code":"feature_disabled","message":"Off"}]}"#
    #expect(await reporter(.status(403, disabled)).report(event, to: target) == .featureDisabled)
    #expect(storage.drainPendingEvents().isEmpty)

    #expect(await reporter(.status(500, "{}")).report(event, to: target) == .failed)
    #expect(storage.drainPendingEvents().count == 1)

    #expect(await reporter(.offline).report(event, to: target) == .failed)
    #expect(storage.drainPendingEvents().count == 1)

    // A missing function or a bad request fails the same way on every retry: dropped.
    #expect(await reporter(.status(404, "{}")).report(event, to: target) == .rejected)
    #expect(await reporter(.status(400, "{}")).report(event, to: target) == .rejected)
    #expect(storage.drainPendingEvents().isEmpty)
}

// MARK: - The helper for an app's own extension

@Test func helperReportsAPushFirePush() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))

    let outcome = await PushFireDelivery.report(
        request(pushFirePayload), storage: nil, apiKey: "pf_pk_k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession())

    #expect(outcome == .sent)
    let sent = try #require(transport.recorded.first)
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer pf_pk_k")
    #expect(sent.timeoutInterval == 3)
    let events = try #require(try sentBody(transport)["events"] as? [[String: Any]])
    #expect(events.first?["origin"] as? String == "extension")
}

@Test func helperIgnoresAPushFromAnotherSenderAndAMissingKey() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))

    let other = await PushFireDelivery.report(
        request(["aps": ["alert": "Hi"]]), storage: nil, apiKey: "k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession())
    let noKey = await PushFireDelivery.report(
        request(pushFirePayload), storage: nil, apiKey: nil, baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession())

    #expect(other == nil)
    #expect(noKey == nil)
    #expect(transport.recorded.isEmpty)
}

@Test func afterFeatureDisabledTheProcessSendsNoMoreReports() async throws {
    let disabled = #"{"error":"Off","errors":[{"code":"feature_disabled","message":"Off"}]}"#
    let transport = FakeDeliveryTransport(.status(403, disabled))
    let session = DeliverySession()

    let first = await PushFireDelivery.report(
        request(pushFirePayload), storage: nil, apiKey: "k", baseURL: nil, timeout: 3,
        transport: transport, session: session)
    let second = await PushFireDelivery.report(
        request(pushFirePayload), storage: nil, apiKey: "k", baseURL: nil, timeout: 3,
        transport: transport, session: session)

    #expect(first == .featureDisabled)
    #expect(second == .skipped)
    #expect(transport.recorded.count == 1)
}

/// Polls `condition` until it is true or three seconds pass.
private func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<150 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return false
}

// MARK: - One delivered receipt per message

@Test func theExtensionClaimsTheMessageSoTheAppDoesNotReportItAgain() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let transport = FakeDeliveryTransport(.status(200, "{}"))

    let outcome = await PushFireDelivery.report(
        request(pushFirePayload), storage: storage, apiKey: "k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession())

    #expect(outcome == .sent)
    #expect(!storage.claimDelivery(of: "pfm_b_3f2504e0"))
}

@Test func aMessageTheAppAlreadyReportedIsNotSentAgain() async throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    #expect(storage.claimDelivery(of: "pfm_b_3f2504e0"))
    let transport = FakeDeliveryTransport(.status(200, "{}"))

    let outcome = await PushFireDelivery.report(
        request(pushFirePayload), storage: storage, apiKey: "k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession())

    #expect(outcome == .alreadyReported)
    #expect(transport.recorded.isEmpty)
}

@Test func theClaimListKeepsTheNewestIds() throws {
    let (storage, suite) = try sharedStorage()
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let capacity = ExtensionSharedStorage.deliveredMessageIdsCapacity
    for index in 0...capacity {
        #expect(storage.claimDelivery(of: "pfm_\(index)"))
    }
    // The oldest id fell out; the newest is still claimed.
    #expect(storage.claimDelivery(of: "pfm_0"))
    #expect(!storage.claimDelivery(of: "pfm_\(capacity)"))
}
