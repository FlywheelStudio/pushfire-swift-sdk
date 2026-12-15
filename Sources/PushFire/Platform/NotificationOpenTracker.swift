import Foundation
import UserNotifications

/// The object that owns the notification delegate. `UNUserNotificationCenter` in the app, a
/// fake in tests. The `delegate` property must be KVO-compliant.
protocol NotificationDelegateHost: NSObject {
    var delegate: (any UNUserNotificationCenterDelegate)? { get set }
}

extension UNUserNotificationCenter: NotificationDelegateHost {}

/// Records an `opened` receipt for every notification tap, and a `delivered` receipt for
/// every push iOS shows in the foreground, with no code in the app.
///
/// It puts a `NotificationDelegateProxy` in front of the app's notification delegate. The
/// proxy records the tap or the foreground push, then passes every call to the app's
/// delegate unchanged. When the
/// app sets a new delegate later, the tracker puts the proxy back in front of it on the next
/// main run loop turn. Turn it off with `PushFireConfiguration(trackNotificationOpens: false)`.
///
/// One tap is counted one time: `PushFire.notificationOpened` skips a message id that the
/// SDK already recorded as opened in this process.
@MainActor
final class NotificationOpenTracker: NSObject {
    private static var installed: NotificationOpenTracker?

    let proxy: NotificationDelegateProxy
    private weak var host: (any NotificationDelegateHost)?
    private var isObserving = false
    /// How many times the tracker put the proxy back after the app set a new delegate.
    private var rewrapCount = 0
    /// Another library that also wraps the delegate on every change would make the two
    /// wrap each other forever. Past this many rewraps the tracker stops.
    static let maximumRewraps = 20
    nonisolated(unsafe) private static var observerContext = 0

    init(
        onTap: @escaping @Sendable (UNNotificationResponse) -> Void,
        onPresent: @escaping @Sendable (UNNotification) -> Void = { _ in }
    ) {
        self.proxy = NotificationDelegateProxy(onTap: onTap, onPresent: onPresent)
        super.init()
    }

    /// Installs the tracker on the app's notification center one time. Later calls do
    /// nothing.
    static func installOnCurrentCenter() {
        guard installed == nil, Bundle.main.bundleIdentifier != nil else { return }
        let tracker = NotificationOpenTracker(
            onTap: { response in
                _ = PushFire.notificationOpened(from: response)
            },
            onPresent: { notification in
                PushFire.notificationReceived(userInfo: notification.request.content.userInfo)
            })
        tracker.install(on: UNUserNotificationCenter.current())
        installed = tracker
    }

    /// Puts the proxy in front of the host's current delegate and watches for a new one.
    func install(on host: any NotificationDelegateHost) {
        self.host = host
        wrapCurrentDelegate()
        if !isObserving {
            host.addObserver(
                self, forKeyPath: "delegate", options: [.new], context: &Self.observerContext)
            isObserving = true
        }
    }

    /// Stops watching and gives the app's delegate back. For tests.
    func uninstall() {
        guard let host else { return }
        if isObserving {
            host.removeObserver(self, forKeyPath: "delegate", context: &Self.observerContext)
            isObserving = false
        }
        if host.delegate === proxy {
            host.delegate = proxy.appDelegate
        }
        self.host = nil
    }

    private func wrapCurrentDelegate() {
        guard let host, host.delegate !== proxy else { return }
        proxy.appDelegate = host.delegate
        host.delegate = proxy
    }

    nonisolated override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard context == &Self.observerContext else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        // Not now: setting the delegate inside a change notification would reach the
        // other observers (Firebase Messaging watches the same key) out of order.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRewrap() }
        }
    }

    private func scheduleRewrap() {
        guard let host, host.delegate !== proxy else { return }
        guard rewrapCount < Self.maximumRewraps else {
            if rewrapCount == Self.maximumRewraps {
                rewrapCount += 1
                Self.warnStopped()
            }
            return
        }
        rewrapCount += 1
        wrapCurrentDelegate()
    }

    private static func warnStopped() {
        PushFireLogger(enabled: true).warning(
            "The notification delegate changed too often. Automatic open and foreground "
                + "delivery tracking stopped: call PushFire.notificationOpened(from:) and "
                + "PushFire.notificationReceived(userInfo:) in your delegate", nil)
    }
}

/// Sits in front of the app's `UNUserNotificationCenterDelegate`.
///
/// - `didReceive`: records the tap, then calls the app's method, or the completion handler
///   when the app has none.
/// - `willPresent`: records the push as delivered, then calls the app's method.
/// - `willPresent` and `openSettingsFor`: the proxy answers `responds(to:)` the way the app's
///   delegate does, so iOS (and Firebase Messaging) see the same delegate as before. When
///   the app's delegate has no `willPresent`, iOS sends a foreground push to the app
///   delegate's `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
///   instead, and the proxy must not take that path away.
/// - Any other selector goes to the app's delegate.
final class NotificationDelegateProxy: NSObject, UNUserNotificationCenterDelegate,
    @unchecked Sendable
{
    /// The app's delegate. Weak, like `UNUserNotificationCenter.delegate`.
    weak var appDelegate: (any UNUserNotificationCenterDelegate)?
    private let onTap: @Sendable (UNNotificationResponse) -> Void
    private let onPresent: @Sendable (UNNotification) -> Void

    init(
        onTap: @escaping @Sendable (UNNotificationResponse) -> Void,
        onPresent: @escaping @Sendable (UNNotification) -> Void = { _ in }
    ) {
        self.onTap = onTap
        self.onPresent = onPresent
        super.init()
    }

    private static let willPresentSelector = #selector(
        UNUserNotificationCenterDelegate.userNotificationCenter(
            _:willPresent:withCompletionHandler:)
    )
    private static let openSettingsSelector = #selector(
        UNUserNotificationCenterDelegate.userNotificationCenter(_:openSettingsFor:))

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == Self.willPresentSelector || aSelector == Self.openSettingsSelector {
            return appDelegate?.responds(to: aSelector) ?? false
        }
        if super.responds(to: aSelector) { return true }
        return appDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let appDelegate, appDelegate.responds(to: aSelector) { return appDelegate }
        return super.forwardingTarget(for: aSelector)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        onTap(response)
        let didReceive = #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(
                _:didReceive:withCompletionHandler:))
        if let appDelegate, appDelegate.responds(to: didReceive) {
            appDelegate.userNotificationCenter?(
                center, didReceive: response, withCompletionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        onPresent(notification)
        if let appDelegate, appDelegate.responds(to: Self.willPresentSelector) {
            appDelegate.userNotificationCenter?(
                center, willPresent: notification, withCompletionHandler: completionHandler)
        } else {
            completionHandler([])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        openSettingsFor notification: UNNotification?
    ) {
        appDelegate?.userNotificationCenter?(center, openSettingsFor: notification)
    }
}
