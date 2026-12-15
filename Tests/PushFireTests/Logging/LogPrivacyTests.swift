import Foundation
import Testing

@testable import PushFire

/// Records every line the SDK logs.
final class RecordingLogSink: LogSink, @unchecked Sendable {
    struct Line: Sendable {
        let level: LogLevel
        let message: LogMessage
    }

    private let lock = NSLock()
    private var stored: [Line] = []

    var lines: [Line] { lock.withLock { stored } }

    func write(_ level: LogLevel, _ message: LogMessage) {
        lock.withLock { stored.append(Line(level: level, message: message)) }
    }

    /// True when a line's public text contains `text`.
    func publicTextContains(_ text: String) -> Bool {
        lines.contains { $0.message.redacted.contains(text) }
    }
}

private let token = "fcm-SECRET-token-7d1e"
private let externalId = "SECRET.user@example.com"
private let hash = String(repeating: "c0ffee12", count: 8)
private let tagKey = "SECRET_tag_key"
private let tagValue = "SECRET-tag-value"
private let secrets = [token, externalId, hash, tagKey, tagValue]

/// Fails for every secret that a line shows in public.
private func expectNoSecretInPublic(
    _ sink: RecordingLogSink, sourceLocation: SourceLocation = #_sourceLocation
) {
    for line in sink.lines {
        for secret in secrets {
            #expect(
                !line.message.redacted.contains(secret),
                "public log line shows \(secret): \(line.message.redacted)",
                sourceLocation: sourceLocation)
        }
    }
}

@Suite struct LogPrivacyTests {
    @Test func privateValuesAreRedactedAndPublicOnesKept() {
        let message: LogMessage = "login \(externalId, privacy: .private) on device \("dev_1")"

        #expect(message.redacted == "login <private> on device dev_1")
        #expect(message.full == "login \(externalId) on device dev_1")
        #expect(message.hasPrivateValues)

        let joined: LogMessage = "a \(1)" + " b \(tagKey, privacy: .private)"
        #expect(joined.redacted == "a 1 b <private>")
        #expect(!("plain" as LogMessage).hasPrivateValues)
    }

    @Test func aDisabledLoggerWritesNothing() {
        let sink = RecordingLogSink()
        let logger = PushFireLogger(enabled: false, sink: sink)

        logger.info("x")
        logger.warning("y", PushFireError.network("offline"))
        logger.apiRequest(method: "POST", url: "u", body: Data("{}".utf8))

        #expect(sink.lines.isEmpty)
    }

    @Test func requestAndResponseBodiesArePrivate() {
        let sink = RecordingLogSink()
        let logger = PushFireLogger(enabled: true, sink: sink)
        let body = Data(#"{"fcmToken":"\#(token)"}"#.utf8)

        logger.apiRequest(method: "POST", url: "https://x/register-device", body: body)
        logger.apiResponse(
            method: "POST", url: "https://x/register-device", statusCode: 200, body: body)

        #expect(sink.lines.count == 2)
        #expect(sink.lines[0].message.redacted == "→ POST https://x/register-device <private>")
        #expect(sink.lines[0].message.full.contains(token))
        expectNoSecretInPublic(sink)
    }

    /// Runs the calls that log a token, a hash, an external id or a tag through a core with
    /// logging on, and checks the public text of every line.
    @Test func theTokenHashExternalIdAndTagsNeverReachThePublicLog() async throws {
        let sink = RecordingLogSink()
        let transport = GatedTransport([
            "register-device": [.ok(#"{"deviceId":"dev_1","subscriberId":"sub_anon"}"#)],
            "login-subscriber": [.ok(#"{"subscriberId":"sub_1"}"#)],
            "add-subscriber-tag": [.ok("{}")],
            "update-subscriber-tag": [.ok("{}")],
            "remove-subscriber-tag": [.ok("{}")],
            "logout-subscriber": [.failure(503, #"{"error":"unavailable"}"#)],
        ])
        let auth = FakeAuthProvider()
        let core = PushFireCore(
            config: PushFireConfiguration(
                apiKey: "k", enableLogging: true, requestNotificationPermission: false),
            transport: transport,
            store: FakeStore(),
            secureStore: FakeSecureStore(),
            deviceInfo: FakeDeviceInfoProvider(),
            permissions: FakePermissionProvider(status: .authorized),
            tokens: FakeTokenProvider(fcm: token),
            lifecycle: FakeLifecycleObserver(),
            authProvider: auth,
            apnsPollInterval: .milliseconds(1),
            apnsPollAttempts: 2,
            logSink: sink
        )

        await core.start()
        try await core.login(
            externalId: externalId, identityHash: hash, name: nil, email: nil, phone: nil,
            metadata: nil)
        try await core.setIdentityHash(hash, externalId: externalId)
        try await core.addTag(key: tagKey, value: tagValue)
        try await core.updateTag("tag_1", value: tagValue)
        try await core.removeTag(key: tagKey)
        auth.emit(.signedIn(AuthUser(id: externalId)))
        #expect(await waitUntil { sink.publicTextContains("Already logged in as <private>") })
        await #expect(throws: PushFireError.self) { try await core.logout() }
        await core.shutdown()

        // Each call site logged, with the value marked private.
        #expect(sink.publicTextContains("Starting subscriber login: <private>"))
        #expect(sink.publicTextContains("Identity hash stored for <private>"))
        #expect(sink.publicTextContains("add-subscriber-tag: <private>"))
        #expect(sink.lines.contains { $0.message.full.contains(token) })
        // The hash goes in a header, which is never logged.
        #expect(!sink.lines.contains { $0.message.full.contains(hash) })
        expectNoSecretInPublic(sink)
    }

    @Test func theLoginAgainAfterAnAdoptedDeviceKeepsTheExternalIdPrivate() async throws {
        let sink = RecordingLogSink()
        let logger = PushFireLogger(enabled: true, sink: sink)
        let config = PushFireConfiguration(apiKey: "k", requestNotificationPermission: false)
        let transport = FakeTransport(response: .ok(#"{"subscriberId":"sub_1"}"#))
        let apiClient = APIClient(config: config, transport: transport, logger: logger)
        let subscriber = Subscriber(id: "sub_1", deviceId: "dev_old", externalId: externalId)
        let store = FakeStore([
            StorageKey.deviceId: "dev_new",
            StorageKey.subscriberId: "sub_1",
            StorageKey.subscriberData: String(
                data: try JSONEncoder().encode(subscriber), encoding: .utf8)!,
        ])
        let devices = DeviceService(
            apiClient: apiClient, config: config, store: store,
            deviceInfo: FakeDeviceInfoProvider(),
            permissions: FakePermissionProvider(status: .authorized),
            tokens: FakeTokenProvider(fcm: token), logger: logger)
        let subscribers = SubscriberService(
            apiClient: apiClient, deviceService: devices, store: store,
            secureStore: FakeSecureStore(), logger: logger)
        let generation = await subscribers.currentGeneration()

        let outcome = await subscribers.reconcileAdoptedDevice(
            AdoptedDevice(deviceId: "dev_new", subscriberId: nil, generation: generation))

        guard case .loggedIn = outcome else {
            Issue.record("expected a login again, got \(outcome)")
            return
        }
        #expect(sink.publicTextContains("Logging <private> in again on the adopted device dev_new"))
        expectNoSecretInPublic(sink)
    }
}
