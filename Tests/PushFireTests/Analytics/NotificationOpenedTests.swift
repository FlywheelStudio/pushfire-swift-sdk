import Foundation
import PushFireAnalyticsCore
import Testing

@testable import PushFire

// Issue #15: notificationOpened(from:) returns the push link and the data, and reports the
// `opened` receipt.

@Test func linkIsReadFromTheLinkDataKey() {
    #expect(
        PushPayload.link(from: ["link": "myapp://workout/42"])?.absoluteString
            == "myapp://workout/42")
    #expect(
        PushPayload.link(from: ["link": " https://example.com/offer?id=1 "])?.absoluteString
            == "https://example.com/offer?id=1")
}

@Test func aMissingOrInvalidLinkIsNil() {
    #expect(PushPayload.link(from: [:]) == nil)
    #expect(PushPayload.link(from: ["link": ""]) == nil)
    #expect(PushPayload.link(from: ["link": "not a url"]) == nil)
    #expect(PushPayload.link(from: ["link": "/relative/path"]) == nil)
    #expect(PushPayload.link(from: ["link": 42]) == nil)
    // A nested key is not the contract: `link` is a top-level data key.
    #expect(PushPayload.link(from: ["data": ["link": "myapp://x"]]) == nil)
}

/// Nested inside `PushFireFacadeTests`: these tests configure and shut down the
/// process-wide singleton, so the parent's `.serialized` trait must cover them.
extension PushFireFacadeTests {
    /// `UNNotificationResponse` has no public initialiser, so the tests drive
    /// `notificationOpened(userInfo:)`. `notificationOpened(from:)` only checks the action
    /// and calls it.
    @Suite(.serialized)
    struct NotificationOpenedFacadeTests {
        private func install(_ responses: [FakeTransport.Response]) async -> FakeTransport {
            let transport = FakeTransport(responses: responses)
            await PushFire.configureForTesting(
                core: PushFireCore(
                    config: PushFireConfiguration(
                        apiKey: "k", requestNotificationPermission: false),
                    transport: transport,
                    // A registered device: `start()` sends no request of its own.
                    store: FakeStore([
                        StorageKey.deviceId: "dev_1",
                        StorageKey.fcmToken: "fcm-token",
                        StorageKey.lastRegisteredAt: recentRegistration,
                        StorageKey.lastDeviceActivityAt: recentRegistration,
                    ]),
                    secureStore: FakeSecureStore(),
                    deviceInfo: FakeDeviceInfoProvider(),
                    permissions: FakePermissionProvider(status: .authorized),
                    tokens: FakeTokenProvider(),
                    lifecycle: FakeLifecycleObserver(),
                    authProvider: nil,
                    apnsPollInterval: .milliseconds(1),
                    apnsPollAttempts: 2
                )
            )
            return transport
        }

        private func events(_ transport: FakeTransport) async throws -> [[String: Any]] {
            let data = try await transport.requestData(at: 0)
            return try #require(data["events"] as? [[String: Any]])
        }

        @Test func aTapReturnsTheLinkAndTheDataAndReportsOpened() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])

            let opened = PushFire.notificationOpened(userInfo: [
                "pf_mid": "pfm_b_tap", "link": "myapp://workout/42", "plan": "pro",
            ])

            #expect(opened.link?.absoluteString == "myapp://workout/42")
            #expect(opened.messageId == "pfm_b_tap")
            #expect(opened.isPushFireNotification)
            #expect(opened.data["plan"] as? String == "pro")

            #expect(await waitUntil { await transport.recorded.count == 1 })
            let recorded = await transport.recorded
            #expect(recorded[0].url?.lastPathComponent == "track-message-events")
            let sent = try await events(transport)
            #expect(sent.count == 1)
            #expect(sent[0]["messageId"] as? String == "pfm_b_tap")
            #expect(sent[0]["type"] as? String == "opened")
            #expect(sent[0]["origin"] as? String == "app")

            await PushFire.shutdown()
        }

        @Test func aTapOnAnotherSendersNotificationReturnsTheLinkAndSendsNothing() async throws {
            await PushFire.shutdown()
            let transport = await install([])

            let opened = PushFire.notificationOpened(userInfo: [
                "aps": ["alert": "Hi"], "link": "https://example.com/x",
            ])

            #expect(opened.link?.absoluteString == "https://example.com/x")
            #expect(opened.messageId == nil)
            #expect(!opened.isPushFireNotification)
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.isEmpty)

            await PushFire.shutdown()
        }

        @Test func aTapThatStartsTheAppIsReportedAfterConfigure() async throws {
            await PushFire.shutdown()

            // The notification delegate runs before `configure` completes.
            let opened = PushFire.notificationOpened(userInfo: ["pf_mid": "pfm_w_cold"])
            #expect(opened.messageId == "pfm_w_cold")
            // The same tap, delivered twice, is one event.
            PushFire.notificationOpened(userInfo: ["pf_mid": "pfm_w_cold"])

            let transport = await install([.ok("{}")])

            #expect(await waitUntil { await transport.recorded.count == 1 })
            let sent = try await events(transport)
            #expect(sent.count == 1)
            #expect(sent[0]["messageId"] as? String == "pfm_w_cold")
            #expect(sent[0]["type"] as? String == "opened")

            await PushFire.shutdown()
        }

        @Test func featureDisabledIsSilentAndStopsTheSession() async throws {
            await PushFire.shutdown()
            let transport = await install([
                .failure(
                    403,
                    #"{"error":"Off","errors":[{"code":"feature_disabled","message":"Off"}]}"#)
            ])

            PushFire.notificationOpened(userInfo: ["pf_mid": "pfm_b_1"])
            #expect(await waitUntil { await transport.recorded.count == 1 })
            // No error reaches the app, and the next tap sends nothing in this session.
            PushFire.notificationOpened(userInfo: ["pf_mid": "pfm_b_2"])
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.count == 1)

            await PushFire.shutdown()
        }
    }
}
