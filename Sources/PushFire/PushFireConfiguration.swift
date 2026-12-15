import Foundation

/// Configuration for the PushFire SDK.
public struct PushFireConfiguration: Sendable {
    /// The project's public API key (`pf_pk_…`). Sent as `Authorization: Bearer <apiKey>`.
    ///
    /// Never put a secret key (`pf_sk_…`) in an app: anyone can extract it from the
    /// binary, and it can send pushes to every subscriber.
    public let apiKey: String

    /// Base URL for the PushFire API.
    ///
    /// A trailing slash is optional here: paths are joined with
    /// `appendingPathComponent`, which normalises either form to the same URL. It is
    /// significant in the Flutter SDK, which concatenates strings — so a base URL copied
    /// from a working Dart config will also work here, but not the other way round.
    public let baseURL: URL

    /// Emit SDK logs through `os.Logger`.
    public let enableLogging: Bool

    /// Request timeout in seconds.
    public let timeout: TimeInterval

    /// Request the notification permission during `configure`.
    public let requestNotificationPermission: Bool

    /// When `requestNotificationPermission` is false, still trigger remote-notification
    /// registration so an APNs token — and therefore an FCM token — can be obtained
    /// without showing the interruptive permission dialog.
    ///
    /// This works by requesting *provisional* authorization: the OS registers for remote
    /// notifications and delivers notifications quietly to Notification Center without a
    /// prompt. Provisional authorization is not the same as "no authorization" — the user
    /// can later be asked to keep or turn off notifications. For a truly authorization-free
    /// registration, call `UIApplication.shared.registerForRemoteNotifications()` yourself
    /// and leave this false.
    ///
    /// No effect when `requestNotificationPermission` is true.
    public let registerWithoutPrompt: Bool

    /// `UserDefaults` suite for SDK state. Pass an app-group suite to share state with a
    /// Notification Service Extension. Defaults to `UserDefaults.standard`.
    public let userDefaultsSuiteName: String?

    /// The App Group identifier the app shares with its Notification Service Extension,
    /// for example `group.com.example.app`.
    ///
    /// When set, the SDK writes the API key, the base URL and the device id to the group's
    /// `UserDefaults`. `PushFireNotificationService` reads them there and reports exact
    /// push delivery. The app target and the extension target must both have the App
    /// Groups capability with this group. Nil when the app has no extension.
    public let appGroup: String?

    /// Records an `opened` receipt for every notification tap, and a `delivered` receipt for
    /// every push shown in the foreground, without app code. Default true.
    ///
    /// When true, `configure` puts a small proxy in front of the app's
    /// `UNUserNotificationCenterDelegate`. The proxy records the tap (`didReceive`) or the
    /// foreground push (`willPresent`, when your delegate implements it), then passes every
    /// call to the app's delegate unchanged. It stays in front when the app sets a new
    /// delegate. `UNUserNotificationCenter.current().delegate` then returns the proxy, not
    /// your object. Set false to keep the delegate untouched; then call
    /// `PushFire.notificationOpened(from:)` for every tap and
    /// `PushFire.notificationReceived(userInfo:)` for every foreground push in your delegate.
    public let trackNotificationOpens: Bool

    public init(
        apiKey: String,
        baseURL: URL = URL(string: "https://api.pushfire.app/functions/v1/")!,
        enableLogging: Bool = false,
        timeout: TimeInterval = 30,
        requestNotificationPermission: Bool = true,
        registerWithoutPrompt: Bool = false,
        userDefaultsSuiteName: String? = nil,
        appGroup: String? = nil,
        trackNotificationOpens: Bool = true
    ) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.enableLogging = enableLogging
        self.timeout = timeout
        self.requestNotificationPermission = requestNotificationPermission
        self.registerWithoutPrompt = registerWithoutPrompt
        self.userDefaultsSuiteName = userDefaultsSuiteName
        self.appGroup = appGroup
        self.trackNotificationOpens = trackNotificationOpens
    }

    /// Throws if the configuration cannot be used.
    public func validate() throws {
        guard !apiKey.isEmpty else {
            throw PushFireError.configuration("API key is required")
        }
    }
}

// The API key must never be printable. Without these conformances the synthesized
// output of `print`, `String(describing:)`, `String(reflecting:)` and `dump` includes
// `apiKey` in full, and configurations get logged during integration debugging. The
// Flutter SDK omits it from `toString()` for the same reason.
//
// All four printing paths resolve differently — `dump` goes through `Mirror`, not
// through either string conversion — so all three conformances are needed.
extension PushFireConfiguration: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String {
        """
        PushFireConfiguration(baseURL: \(baseURL.absoluteString), \
        enableLogging: \(enableLogging), timeout: \(timeout), \
        requestNotificationPermission: \(requestNotificationPermission), \
        registerWithoutPrompt: \(registerWithoutPrompt), \
        userDefaultsSuiteName: \(userDefaultsSuiteName ?? "nil"), \
        appGroup: \(appGroup ?? "nil"), \
        trackNotificationOpens: \(trackNotificationOpens))
        """
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "apiKey": "<redacted>",
                "baseURL": baseURL,
                "enableLogging": enableLogging,
                "timeout": timeout,
                "requestNotificationPermission": requestNotificationPermission,
                "registerWithoutPrompt": registerWithoutPrompt,
                "userDefaultsSuiteName": userDefaultsSuiteName as Any,
                "appGroup": appGroup as Any,
                "trackNotificationOpens": trackNotificationOpens,
            ],
            displayStyle: .struct
        )
    }
}
