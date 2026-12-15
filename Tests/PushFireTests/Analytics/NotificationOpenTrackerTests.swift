import Foundation
import PushFireAnalyticsCore
import Testing
import UserNotifications

@testable import PushFire

// Erik, 2026-12-08: the SDK records every notification tap it can see, with no extra app
// code. The tracker puts a proxy in front of the app's notification delegate.

/// Stands in for `UNUserNotificationCenter`: the same weak, KVO-observable `delegate`.
final class FakeDelegateHost: NSObject, NotificationDelegateHost {
    @objc dynamic weak var delegate: (any UNUserNotificationCenterDelegate)?
}

/// An app delegate that may or may not implement each optional method.
final class FakeAppDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    var received: [UNNotificationResponse] = []
    var onReceive: ((UNNotificationResponse) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        received.append(response)
        onReceive?(response)
        completionHandler()
    }
}

final class FakePresentingAppDelegate: NSObject, UNUserNotificationCenterDelegate,
    @unchecked Sendable
{
    var presented: [UNNotification] = []
    var onPresent: ((UNNotification) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        presented.append(notification)
        onPresent?(notification)
        completionHandler([.banner])
    }
}

/// `UNNotificationResponse` and `UNNotification` have no public initializer. The tests
/// build them with the class factories that the system uses.
func makeNotification(_ userInfo: [AnyHashable: Any]) throws -> UNNotification {
    let content = UNMutableNotificationContent()
    content.userInfo = userInfo
    let request = UNNotificationRequest(identifier: "req", content: content, trigger: nil)
    return try #require(
        (UNNotification.self as AnyObject).perform(
            NSSelectorFromString("notificationWithRequest:date:"), with: request, with: Date()
        )?.takeUnretainedValue() as? UNNotification)
}

func makeResponse(
    _ userInfo: [AnyHashable: Any],
    action: String = UNNotificationDefaultActionIdentifier
) throws -> UNNotificationResponse {
    let notification = try makeNotification(userInfo)
    return try #require(
        (UNNotificationResponse.self as AnyObject).perform(
            NSSelectorFromString("responseWithNotification:actionIdentifier:"),
            with: notification, with: action
        )?.takeUnretainedValue() as? UNNotificationResponse)
}

/// The proxy only hands the center on, so any object works in tests.
func fakeCenter() -> UNUserNotificationCenter {
    unsafeBitCast(NSObject(), to: UNUserNotificationCenter.self)
}

final class TapLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    var value: [String] { lock.withLock { ids } }
    func add(_ response: UNNotificationResponse) {
        addIdentifier(response.notification.request.identifier)
    }
    func addIdentifier(_ id: String) {
        lock.withLock { ids.append(id) }
    }
}

@MainActor
@Suite struct NotificationOpenTrackerTests {
    @Test func theProxyGoesInFrontOfTheAppDelegateAndPassesTheTapOn() throws {
        let host = FakeDelegateHost()
        let app = FakeAppDelegate()
        host.delegate = app
        let taps = TapLog()
        let tracker = NotificationOpenTracker(onTap: { taps.add($0) })
        tracker.install(on: host)
        defer { tracker.uninstall() }

        #expect(host.delegate === tracker.proxy)
        #expect(tracker.proxy.appDelegate === app)

        var completed = 0
        tracker.proxy.userNotificationCenter(
            fakeCenter(), didReceive: try makeResponse(["pf_mid": "pfm_1"]),
            withCompletionHandler: { completed += 1 })

        #expect(taps.value == ["req"])
        #expect(app.received.count == 1)
        #expect(completed == 1)
    }

    @Test func withNoAppDelegateTheProxyStillRecordsAndCompletes() throws {
        let host = FakeDelegateHost()
        let taps = TapLog()
        let tracker = NotificationOpenTracker(onTap: { taps.add($0) })
        tracker.install(on: host)
        defer { tracker.uninstall() }

        var completed = 0
        tracker.proxy.userNotificationCenter(
            fakeCenter(), didReceive: try makeResponse([:]),
            withCompletionHandler: { completed += 1 }
        )

        #expect(taps.value.count == 1)
        #expect(completed == 1)
    }

    @Test func optionalMethodsLookTheSameAsOnTheAppDelegate() {
        let willPresent = #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(
                _:willPresent:withCompletionHandler:))
        let openSettings = #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(_:openSettingsFor:))
        let didReceive = #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(
                _:didReceive:withCompletionHandler:))

        let proxy = NotificationDelegateProxy(onTap: { _ in })
        let tapOnly = FakeAppDelegate()
        proxy.appDelegate = tapOnly
        // Firebase Messaging and iOS must not see a willPresent the app does not have.
        #expect(!proxy.responds(to: willPresent))
        #expect(!proxy.responds(to: openSettings))
        #expect(proxy.responds(to: didReceive))

        let presenting = FakePresentingAppDelegate()
        proxy.appDelegate = presenting
        #expect(proxy.responds(to: willPresent))
        #expect(proxy.responds(to: didReceive))
    }

    @Test func aForegroundPushIsRecordedAndTheAppDelegateStillDecidesThePresentation() throws {
        let host = FakeDelegateHost()
        let app = FakePresentingAppDelegate()
        host.delegate = app
        let presented = TapLog()
        let tracker = NotificationOpenTracker(
            onTap: { _ in },
            onPresent: { _ in presented.addIdentifier("presented") })
        tracker.install(on: host)
        defer { tracker.uninstall() }

        var options: [UNNotificationPresentationOptions] = []
        tracker.proxy.userNotificationCenter(
            fakeCenter(), willPresent: try makeNotification(["pf_mid": "pfm_fg"]),
            withCompletionHandler: { options.append($0) })

        #expect(presented.value == ["presented"])
        #expect(app.presented.count == 1)
        #expect(options == [[.banner]])
    }

    @Test func aDelegateTheAppSetsLaterIsWrappedAgain() async throws {
        let host = FakeDelegateHost()
        let tracker = NotificationOpenTracker(onTap: { _ in })
        tracker.install(on: host)
        defer { tracker.uninstall() }

        let later = FakeAppDelegate()
        host.delegate = later
        // The tracker wraps it on the next main run loop turn.
        for _ in 0..<100 where host.delegate !== tracker.proxy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(host.delegate === tracker.proxy)
        #expect(tracker.proxy.appDelegate === later)
    }

    @Test func theTrackerStopsWhenAnotherLibraryKeepsReplacingTheDelegate() async throws {
        let host = FakeDelegateHost()
        let tracker = NotificationOpenTracker(onTap: { _ in })
        tracker.install(on: host)
        defer { tracker.uninstall() }

        let other = FakeAppDelegate()
        for _ in 0..<(NotificationOpenTracker.maximumRewraps + 3) {
            host.delegate = other
            for _ in 0..<100 where host.delegate !== tracker.proxy {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        // No endless fight: the last replacement stays.
        #expect(host.delegate === other)
    }

    @Test func uninstallGivesTheAppDelegateBack() {
        let host = FakeDelegateHost()
        let app = FakeAppDelegate()
        host.delegate = app
        let tracker = NotificationOpenTracker(onTap: { _ in })
        tracker.install(on: host)
        tracker.uninstall()
        #expect(host.delegate === app)
    }
}

extension PushFireFacadeTests {
    @Suite(.serialized)
    struct AutomaticOpenTrackingTests {
        private func install(
            _ responses: [FakeTransport.Response],
            sharedStorage: ExtensionSharedStorage? = nil
        ) async -> FakeTransport {
            let transport = FakeTransport(responses: responses)
            await PushFire.configureForTesting(
                core: PushFireCore(
                    config: PushFireConfiguration(
                        apiKey: "k", requestNotificationPermission: false),
                    transport: transport,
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
                    sharedStorage: sharedStorage,
                    apnsPollInterval: .milliseconds(1),
                    apnsPollAttempts: 2
                )
            )
            return transport
        }

        /// The tracker as `configure` installs it: each tap goes to `notificationOpened`,
        /// each foreground push to `notificationReceived`.
        @MainActor
        private func liveTracker(on host: FakeDelegateHost) -> NotificationOpenTracker {
            let tracker = NotificationOpenTracker(
                onTap: { response in
                    _ = PushFire.notificationOpened(from: response)
                },
                onPresent: { notification in
                    PushFire.notificationReceived(
                        userInfo: notification.request.content.userInfo)
                })
            tracker.install(on: host)
            return tracker
        }

        @Test @MainActor func aColdStartTapIsReportedOnceAfterConfigure() async throws {
            await PushFire.shutdown()
            let host = FakeDelegateHost()
            let app = FakeAppDelegate()
            // The app's delegate also calls notificationOpened, as 0.5.0 documents.
            app.onReceive = { _ = PushFire.notificationOpened(from: $0) }
            host.delegate = app
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            // iOS delivers the tap that started the app before `configure` completes.
            tracker.proxy.userNotificationCenter(
                fakeCenter(), didReceive: try makeResponse(["pf_mid": "pfm_cold_auto"]),
                withCompletionHandler: {})
            #expect(app.received.count == 1)

            let transport = await install([.ok("{}"), .ok("{}")])

            #expect(await waitUntil { await transport.recorded.count == 1 })
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.count == 1)
            let data = try await transport.requestData(at: 0)
            let sent = try #require(data["events"] as? [[String: Any]])
            #expect(sent.count == 1)
            #expect(sent[0]["messageId"] as? String == "pfm_cold_auto")
            #expect(sent[0]["type"] as? String == "opened")

            await PushFire.shutdown()
        }

        @Test @MainActor func aWarmTapWithTheAppAlsoCallingIsReportedOnce() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}"), .ok("{}")])
            let host = FakeDelegateHost()
            let app = FakeAppDelegate()
            app.onReceive = { _ = PushFire.notificationOpened(from: $0) }
            host.delegate = app
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(), didReceive: try makeResponse(["pf_mid": "pfm_warm_auto"]),
                withCompletionHandler: {})

            #expect(await waitUntil { await transport.recorded.count == 1 })
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.count == 1)
            let data = try await transport.requestData(at: 0)
            let sent = try #require(data["events"] as? [[String: Any]])
            #expect(sent.count == 1)

            await PushFire.shutdown()
        }

        @Test @MainActor func aTapWithNoAppCodeIsReported() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])
            let host = FakeDelegateHost()
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(), didReceive: try makeResponse(["pf_mid": "pfm_no_code"]),
                withCompletionHandler: {})

            #expect(await waitUntil { await transport.recorded.count == 1 })
            await PushFire.shutdown()
        }

        // MARK: Foreground delivery

        @Test @MainActor func aForegroundPushIsReportedDelivered() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])
            let host = FakeDelegateHost()
            let app = FakePresentingAppDelegate()
            host.delegate = app
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            var options: [UNNotificationPresentationOptions] = []
            tracker.proxy.userNotificationCenter(
                fakeCenter(), willPresent: try makeNotification(["pf_mid": "pfm_fg_1"]),
                withCompletionHandler: { options.append($0) })

            // The app's own delegate still runs and decides the presentation.
            #expect(app.presented.count == 1)
            #expect(options == [[.banner]])
            #expect(await waitUntil { await transport.recorded.count == 1 })
            let data = try await transport.requestData(at: 0)
            let sent = try #require(data["events"] as? [[String: Any]])
            #expect(sent.count == 1)
            #expect(sent[0]["messageId"] as? String == "pfm_fg_1")
            #expect(sent[0]["type"] as? String == "delivered")
            #expect(sent[0]["origin"] as? String == "app")
            await PushFire.shutdown()
        }

        @Test @MainActor func aForegroundPushFromAnotherSenderIsNotReported() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])
            let host = FakeDelegateHost()
            let app = FakePresentingAppDelegate()
            host.delegate = app
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(), willPresent: try makeNotification(["aps": ["alert": "Hi"]]),
                withCompletionHandler: { _ in })
            PushFire.notificationReceived(userInfo: ["gcm.message_id": "1"])

            #expect(app.presented.count == 1)
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.isEmpty)
            await PushFire.shutdown()
        }

        @Test @MainActor func aForegroundPushWithTheAppAlsoCallingIsReportedOnce() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}"), .ok("{}")])
            let host = FakeDelegateHost()
            let app = FakePresentingAppDelegate()
            app.onPresent = { PushFire.notificationReceived(userInfo: $0.request.content.userInfo) }
            host.delegate = app
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(), willPresent: try makeNotification(["pf_mid": "pfm_fg_twice"]),
                withCompletionHandler: { _ in })
            // The same push also reaches the app delegate's didReceiveRemoteNotification.
            PushFire.notificationReceived(userInfo: ["pf_mid": "pfm_fg_twice"])

            #expect(await waitUntil { await transport.recorded.count == 1 })
            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.count == 1)
            await PushFire.shutdown()
        }

        @Test @MainActor func aSecondReportAfterTheFirstWasSentIsNotSentAgain() async throws {
            // No App Group: only the in-process dedupe can stop the second receipt. The queue
            // is empty again once the first send succeeds, so it cannot.
            await PushFire.shutdown()
            let transport = await install([.ok("{}"), .ok("{}")])
            let payload: [AnyHashable: Any] = ["pf_mid": "pfm_fg_after_send"]

            PushFire.notificationReceived(userInfo: payload)
            #expect(await waitUntil { await transport.recorded.count == 1 })
            // Let the first send finish and empty the queue.
            try? await Task.sleep(nanoseconds: 150_000_000)

            PushFire.notificationReceived(userInfo: payload)
            try? await Task.sleep(nanoseconds: 150_000_000)
            #expect(await transport.recorded.count == 1)
            await PushFire.shutdown()
        }

        @Test @MainActor func aPushTheExtensionReportedIsNotReportedAgain() async throws {
            await PushFire.shutdown()
            let suite = "pushfire.tests.\(UUID().uuidString)"
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let shared = try #require(ExtensionSharedStorage(appGroup: suite))
            // The extension runs before iOS shows the push and claims the message.
            #expect(shared.claimDelivery(of: "pfm_fg_nse"))
            let transport = await install([.ok("{}")], sharedStorage: shared)
            let host = FakeDelegateHost()
            host.delegate = FakePresentingAppDelegate()
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(), willPresent: try makeNotification(["pf_mid": "pfm_fg_nse"]),
                withCompletionHandler: { _ in })

            try? await Task.sleep(nanoseconds: 150_000_000)
            #expect(await transport.recorded.isEmpty)
            await PushFire.shutdown()
        }

        @Test @MainActor func aPushTheAppReportsItselfIsReportedDelivered() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])

            // A foreground push in application(_:didReceiveRemoteNotification:...), because
            // the app's notification delegate has no willPresent.
            PushFire.notificationReceived(userInfo: ["aps": ["alert": "Hi"], "pf_mid": "pfm_ad_1"])

            #expect(await waitUntil { await transport.recorded.count == 1 })
            let data = try await transport.requestData(at: 0)
            let sent = try #require(data["events"] as? [[String: Any]])
            #expect(sent.first?["type"] as? String == "delivered")
            await PushFire.shutdown()
        }

        @Test @MainActor func theDismissActionIsNotAnOpen() async throws {
            await PushFire.shutdown()
            let transport = await install([.ok("{}")])
            let host = FakeDelegateHost()
            let tracker = liveTracker(on: host)
            defer { tracker.uninstall() }

            tracker.proxy.userNotificationCenter(
                fakeCenter(),
                didReceive: try makeResponse(
                    ["pf_mid": "pfm_dismiss"], action: UNNotificationDismissActionIdentifier),
                withCompletionHandler: {})

            try? await Task.sleep(nanoseconds: 100_000_000)
            #expect(await transport.recorded.isEmpty)
            await PushFire.shutdown()
        }
    }

    @Test func openTrackingIsOnByDefaultAndCanBeTurnedOff() {
        #expect(PushFireConfiguration(apiKey: "k").trackNotificationOpens)
        #expect(
            !PushFireConfiguration(apiKey: "k", trackNotificationOpens: false)
                .trackNotificationOpens)
    }
}
