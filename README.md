# PushFire Swift SDK

A native Swift SDK for integrating with the PushFire push notification platform. It handles
device registration with Firebase Cloud Messaging, subscriber login with identity
verification, tag management, notification permission state, tap handling and push receipts. Requires iOS 16.0+ and Swift Package
Manager.

## Installation

In Xcode, File → Add Package Dependencies, and enter:

```
https://github.com/FlywheelStudio/pushfire-swift-sdk
```

Choose "Up to Next Major Version" from `0.6.0`, and add the `PushFire` library. Add
`PushFireFirebaseAuth` or `PushFireSupabaseAuth` as well only if you want subscribers
logged in automatically from your auth state.

Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/FlywheelStudio/pushfire-swift-sdk", from: "0.6.0")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "PushFire", package: "pushfire-swift-sdk")
    ])
]
```

`PushFire` is the only product the core SDK needs, and it links `FirebaseMessaging` only. A
consumer who wants neither Firebase Auth nor Supabase Auth integration downloads neither
dependency — the split exists specifically so those two libraries stay opt-in.

Add `PushFireNotificationExtension` to a Notification Service Extension target only if you want
delivery receipts (see [Push receipts](#push-receipts)). It does not link Firebase.

## Firebase setup

The SDK uses Firebase Cloud Messaging for push delivery, so a Firebase project is required:

1. Create a project at the [Firebase Console](https://console.firebase.google.com/).
2. Add an iOS app to the project, using your app's bundle identifier.
3. Download `GoogleService-Info.plist` and add it to your Xcode project target.
4. Call `FirebaseApp.configure()` yourself in your app delegate.

**The SDK does not call `FirebaseApp.configure()` for you.** This is the most likely
integration mistake — if you skip it, Firebase Messaging has no project to talk to and device
registration will fail silently or crash, depending on what else touches Firebase first.

**The SDK also depends on `Messaging.messaging().apnsToken` being set**, which Firebase
normally populates automatically through its app-delegate method swizzling. If your app
disables that swizzling — setting `FirebaseAppDelegateProxyEnabled` to `NO` in Info.plist,
which is routine when the app has its own `UNUserNotificationCenterDelegate` or ships another
push SDK — you must forward the APNs token to Firebase yourself:

```swift
import UIKit
import FirebaseMessaging

func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
) {
    Messaging.messaging().apnsToken = deviceToken
}
```

Without it the SDK never obtains a token, never registers, and reports no error —
`configure()` still succeeds.

## Xcode capabilities

In your target's Signing & Capabilities tab, add:

- **Push Notifications**
- **Background Modes**, with **Remote notifications** enabled

## Getting started

Configure Firebase first — the SDK does not do it for you:

```swift
import FirebaseCore
import PushFire

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        FirebaseApp.configure()
        return true
    }
}
```

Then configure PushFire once at launch:

```swift
try await PushFire.configure(
    PushFireConfiguration(
        apiKey: "pf_pk_your_public_key",
        enableLogging: true
    )
)
```

`apiKey` must be the project's **public** key, which starts with `pf_pk_`. Copy it from the
PushFire console.

> **Warning:** Never put a secret key (`pf_sk_…`) in an app. Anyone can extract it from the
> binary and use it to send pushes to every subscriber and to read or delete subscriber data.
> Use the secret key only on your server.

`enableLogging` is meant for development. It writes PushFire subscriber ids and device ids to
the unified system log at `os.Logger`'s `.public` privacy level. External ids, auth user ids, tag
keys and values, and request and response bodies are logged at `.private`, which the system
shows as `<private>`. The push token and identity hash never appear at `.public`. Leave it off
in release builds.

`PushFire.shared` throws `PushFireError.notInitialized` until `configure` completes, so
calls read `try await PushFire.shared.login(...)`. A single `try` covers both the
accessor and the call.

There is no way to await configuration from anywhere other than the call site — `shared`
either returns the instance or throws, it does not wait. Sequence everything that touches
`shared` after the `configure` call completes, in the same task. The example app's
`ContentView.swift` does this in a single sequential `.task`:

```swift
.task {
    // Configure before observing. `PushFire.shared` throws until configure
    // completes, so starting the event loop in a separate task would race it
    // and silently give up.
    do {
        try await PushFire.configure(
            PushFireConfiguration(apiKey: apiKey, enableLogging: true)
        )
    } catch {
        // handle configuration failure
        return
    }

    await refresh()
    await observe()
}
```

Do not start an event observer (or any other `shared`-touching work) in a second, separate
task alongside `configure`. That races the configuration call: if the observer's task runs
first, `try? PushFire.shared` fails, and the observer gives up silently with no error and no
retry.

## Configuration

`PushFireConfiguration` has nine properties. Only `apiKey` is required.

| Property | Type | Default | Description |
| --- | --- | --- | --- |
| `apiKey` | `String` | required | The project's public key (`pf_pk_…`). Sent as `Authorization: Bearer <apiKey>`. Never a secret key (`pf_sk_…`). |
| `baseURL` | `URL` | `https://api.pushfire.app/functions/v1/` | Base URL for the PushFire API. A trailing slash is optional; paths are joined with `appendingPathComponent`. |
| `enableLogging` | `Bool` | `false` | Emit SDK logs through `os.Logger`. See the logging note above. |
| `timeout` | `TimeInterval` | `30` | Request timeout in seconds. |
| `requestNotificationPermission` | `Bool` | `true` | Request the notification permission during `configure`. |
| `registerWithoutPrompt` | `Bool` | `false` | See below. |
| `userDefaultsSuiteName` | `String?` | `nil` | `UserDefaults` suite for SDK state. Pass an app-group suite to share state with a Notification Service Extension. |
| `trackNotificationOpens` | `Bool` | `true` | Record an `opened` receipt for every notification tap, and a `delivered` receipt for every push shown in the foreground, without app code. See [Notification taps](#notification-taps) and [Push receipts](#push-receipts). |
| `appGroup` | `String?` | `nil` | The App Group shared with your Notification Service Extension. The SDK writes the API key, the base URL and the device id there for delivery receipts. See [Push receipts](#push-receipts). |

**`registerWithoutPrompt`** only has an effect when `requestNotificationPermission` is
`false`. When both are set that way, the SDK still triggers remote-notification
registration so an APNs token — and therefore an FCM token — can be obtained without
showing the interruptive permission dialog. It does this by requesting *provisional*
authorization: the OS registers for remote notifications and delivers notifications
quietly to Notification Center, without a prompt. Provisional authorization is not the
same as no authorization — it is a user-visible behavior change, since the user can later
be asked whether to keep or turn off notifications. For registration with no authorization
at all, call `UIApplication.shared.registerForRemoteNotifications()` yourself and leave
`registerWithoutPrompt` false.

## API reference

### Subscribers

```swift
// Logs a subscriber in, creating them if they do not exist. @discardableResult.
// identityHash comes from your server. See "Identity verification" below.
try await PushFire.shared.login(
    externalId: "user_123",
    identityHash: hashFromYourServer,
    name: "Jane",
    email: "jane@example.com",
    phone: "+15555550123",
    metadata: ["plan": .string("pro")]
)

// Updates the logged-in subscriber. externalId cannot be changed. @discardableResult.
try await PushFire.shared.updateSubscriber(name: "Jane Doe")

// Stores a new identity hash without a new login, for example after a secret rotation.
try await PushFire.shared.setIdentityHash(newHashFromYourServer)

// Logs the current subscriber out. This also removes the stored identity hash.
try await PushFire.shared.logout()

// The logged-in subscriber, read from local storage.
let subscriber = try await PushFire.shared.currentSubscriber

// Whether a subscriber is logged in.
let isLoggedIn = try await PushFire.shared.isSubscriberLoggedIn

// The PushFire subscriber id, if logged in.
let subscriberId = try await PushFire.shared.subscriberId()
```

### Identity verification

Identity verification proves to PushFire that a call for a subscriber comes from that user.
Without it, anyone who extracts your public key from the app can call `login` with another
user's `externalId` and receive that user's pushes, or change that user's tags and opt-outs.

- **New projects** have identity verification on. `login` fails until the app sends a hash.
- **Existing projects** keep working without a hash until **2027-12-03**. After that date,
  every project requires it. You can turn it on in the console before then.

How it works:

1. In the PushFire console, generate the project's **identity secret** (`pfid_…`). Keep it
   on your server. Never put it in the app.
2. Your server computes the identity hash for the signed-in user: HMAC-SHA256 of the
   external id with the identity secret, as 64 lowercase hex characters. In Node:

   ```js
   const crypto = require('crypto');

   const identityHash = crypto
     .createHmac('sha256', process.env.PUSHFIRE_IDENTITY_SECRET)
     .update(String(externalId))
     .digest('hex');
   ```

   Hash the external id exactly as the app sends it: no trimming, no lowercasing. A numeric
   id is hashed as its decimal string.
3. The app gets the hash from your server (for example in your own login response) and
   passes it to `login`:

   ```swift
   try await PushFire.shared.login(externalId: user.id, identityHash: user.pushFireHash)
   ```

The SDK does not compute the hash. It stores the hash in the Keychain with the external id,
and sends it as the `X-PushFire-Identity-Hash` header on every call for that subscriber:
`login`, `logout`, `updateSubscriber`, and the tag calls. It sends a stored hash only for
the external id it was issued for. `logout()` and `reset()` remove it.

After you rotate the identity secret, the old secret works for 7 more days. In that time,
get a new hash from your server and call `setIdentityHash(_:)`. You do not need a new
`login`:

```swift
try await PushFire.shared.setIdentityHash(newHash)
```

**Firebase Auth users.** The PushFire Firebase extension can issue the hash for Firebase
Auth users, so you do not need your own server for it. With `FirebaseAuthProvider`, the
automatic login sends a hash only if one is stored for that user. Call
`setIdentityHash(hash, externalId: user.uid)` before the provider logs the user in, or call
`login(externalId:identityHash:)` yourself.

**Errors.** Both of these are terminal: the SDK does not retry them.

- `PushFireError.identityVerificationRequired`: verification is on and the call had no
  hash.
- `PushFireError.identityVerificationFailed`: the hash does not match the external id.
  PushFire refuses a wrong hash even while verification is off, so you can test your
  integration before you turn it on.

`login` and `setIdentityHash` throw `PushFireError.configuration` for a value that is not 64
hex characters, without a network call.

Full guide: https://www.pushfire.app/docs/guides/identity-verification

### Tags

```swift
// Single-tag operations. addTag and updateTag are @discardableResult; removeTag returns Void.
try await PushFire.shared.addTag("plan", value: "pro")
try await PushFire.shared.updateTag("plan", value: "enterprise")
try await PushFire.shared.removeTag("plan")

// Bulk operations run sequentially and report successes and failures separately.
// @discardableResult.
let result = try await PushFire.shared.addTags([("plan", "pro"), ("region", "us-west")])
print(result.succeeded, result.failed)

try await PushFire.shared.updateTags([("plan", "enterprise")])

// For removals, each succeeded entry's `value` is empty — `tagId` is the field that
// matters, since a removed tag no longer has a value.
try await PushFire.shared.removeTags(["plan", "region"])
```

The calls above take the tag **id**. To use the tag **key** you see in the console, call the
key variants. They return nothing, because the API returns no tag id for a key:

```swift
try await PushFire.shared.addTag(key: "plan", value: "pro")
try await PushFire.shared.updateTag(key: "plan", value: "enterprise")
try await PushFire.shared.removeTag(key: "plan")
```

A key must have 1 to 64 characters. The SDK throws `PushFireError.configuration` before any
request for an empty or longer key. The bulk calls take tag ids only.

`addTag`, `updateTag`, `setNotificationEnabled`, and the other `@discardableResult` methods
are marked that way deliberately — call them without `_ = ` when you do not need the return
value.

### Notifications

```swift
// Prompts for the OS notification permission. Returns whether it was granted.
// @discardableResult.
let granted = try await PushFire.shared.requestNotificationPermission()

// The OS permission state and the PushFire preference.
let status = try await PushFire.shared.notificationStatus()

// Turns the PushFire preference on or off for this device. @discardableResult.
let result = try await PushFire.shared.setNotificationEnabled(true)

// Re-checks the OS permission and syncs any change to PushFire. @discardableResult.
let synced = try await PushFire.shared.syncNotificationPermission()

// Opens this app's page in Settings. @discardableResult.
let opened = try await PushFire.shared.openNotificationSettings()
```

#### Notification taps

The SDK records the `opened` receipt for notification taps by itself (see the rules below).
To get the push link, call `PushFire.notificationOpened(from:)` from your notification center
delegate. It returns the link and the data:

```swift
func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
) {
    if let opened = PushFire.notificationOpened(from: response), let link = opened.link {
        // Route the link: a custom scheme (myapp://workout/42) or a web URL.
        handle(link)
    }
    completionHandler()
}
```

- `notificationOpened(from:)` is static. It works before `configure` completes, because a tap
  that starts the app reaches the delegate first. It never throws.
- It returns nil for the dismiss action. For every other action it returns a
  `PushFireNotificationOpened`:
  - `link`: the push link as a `URL`, from `data.link` (a top-level `link` string in
    `userInfo`). Nil when the push has no link or the value has no scheme.
  - `data`: the full `userInfo`.
  - `messageId`: the PushFire message id (`pf_mid`). Nil for a push that PushFire did not send.
- The SDK does not open the link. Your app routes it.
- `PushFire.notificationOpened(userInfo:)` does the same from the payload.

Which taps the SDK records:

- **Automatic.** By default, `configure` puts a small proxy in front of your app's
  `UNUserNotificationCenterDelegate`. The proxy records the tap, then passes every call to your
  delegate unchanged. It records:
  - every tap (the default action and custom actions) that iOS delivers after `configure`
    starts, with or without a delegate of your own;
  - taps after your app sets a new delegate: the SDK puts the proxy back in front of it on the
    next main run loop turn;
  - a tap that starts the app, when `configure` starts on the main thread during launch (in
    `application(_:didFinishLaunchingWithOptions:)` or the `App` initializer), before iOS
    delivers the tap.

  It does not record the dismiss action, a tap that iOS delivers before `configure` starts,
  or any tap when `trackNotificationOpens` is false.
- **No double count.** The SDK counts each PushFire message as opened one time per process. Calling
  `notificationOpened(from:)` for a tap that the proxy already recorded only returns the link.
- `UNUserNotificationCenter.current().delegate` returns the proxy, not your object. Code that
  casts it to your class must keep its own reference instead. To keep the delegate untouched,
  pass `trackNotificationOpens: false` and call `notificationOpened(from:)` for every tap.
- If another library also replaces the delegate on every change, the SDK stops after 20
  replacements and logs a warning.

`openNotificationSettings()` cannot itself throw — it has no `throws` in its own signature —
but calling it still reads `try await PushFire.shared.openNotificationSettings()` because the
`try` belongs to the `shared` accessor, not the method. This is not a bug; every call through
`shared` needs `try` for the same reason.

### Workflows (deprecated)

Starting a workflow needs the **secret key** (`pf_sk_…`), which must never ship in an app.
Start workflows from your server: call `create-workflow-execution` with the secret key.
`runWorkflow(_:for:at:)` and `createWorkflowExecution(_:)` are deprecated, and the next major
version removes them.

```swift
// Deprecated. Do this on your server instead.
try await PushFire.shared.runWorkflow(
    "550e8400-e29b-41d4-a716-446655440000",
    for: .subscribers(["6ba7b810-9dad-11d1-80b4-00c04fd430c8"])
)

try await PushFire.shared.runWorkflow(
    "550e8400-e29b-41d4-a716-446655440000",
    for: .segments(["6ba7b811-9dad-11d1-80b4-00c04fd430c8"]),
    at: Date().addingTimeInterval(3600)
)
```

`WorkflowRunTarget` is a public enum with two cases, `.subscribers([String])` and
`.segments([String])`, each taking PushFire ids. Both `workflowId` and every target value
must be valid UUIDs — the request is rejected locally with `PushFireError.configuration`
before it reaches the network otherwise.

### Events

```swift
// A stream of SDK events. Each call to `events` returns an independent stream.
for await event in try await PushFire.shared.events {
    switch event {
    case .deviceRegistered(let device):
        print("Device registered:", device.id ?? "pending")
    case .subscriberLoggedIn(let subscriber):
        print("Logged in:", subscriber.externalId)
    case .subscriberLoggedOut:
        print("Logged out")
    case .pushTokenRefreshed(let token):
        print("New FCM token:", token)
    }
}
```

### Device and reset

```swift
// The registered device, if registration has completed.
let device = try await PushFire.shared.currentDevice

// The PushFire device id, if registered.
let deviceId = try await PushFire.shared.deviceId()

// Logs out and clears all local SDK state.
try await PushFire.shared.reset()

// Stops the SDK's observers and releases the instance.
await PushFire.shutdown()

// Whether `configure` has completed.
let configured = PushFire.isConfigured

// The configuration this instance was built with. Useful for reading back the
// resolved baseURL or timeout when diagnosing an integration. Printing it redacts
// the API key; reading `.apiKey` directly does not.
let baseURL = try PushFire.shared.configuration.baseURL

// This SDK's version, matching the released git tag.
let version = PushFire.sdkVersion
```

## Notification state

PushFire tracks two independent things about notifications on a device, and conflating them
is the most common integration mistake:

1. **The OS permission** — whether the user has granted this app permission to show
   notifications at all. The system owns this; the SDK can only ask for it and observe it.
2. **The PushFire preference** — whether *this app* wants PushFire to deliver notifications to
   this device, set with `setNotificationEnabled(_:)`. The developer or user owns this through
   the SDK.

`NotificationStatus` exposes both: `isPermissionGranted` (the OS state) and `isEnabled` (the
PushFire preference, only meaningful when `isPermissionGranted` is true).

Consequences that follow from the split:

- **`setNotificationEnabled(true)` can fail without a network call.** If the OS permission is
  denied, it returns `.systemPermissionDenied` immediately and does not contact the server —
  there is nothing to enable server-side if the OS will not deliver anything anyway. Send the
  user to `openNotificationSettings()` to fix that from Settings.
- **The SDK syncs automatically when the app returns to the foreground.** It observes
  `UIApplication.didBecomeActiveNotification`, re-checks the OS permission, and updates the
  server if it changed. You do not need to poll for this yourself.
- **`syncNotificationPermission()` forces that same sync immediately**, rather than waiting for
  the next foreground transition. Call it right after the user comes back from
  `openNotificationSettings()`, when you want the updated status without waiting for the
  natural foreground event:

  ```swift
  try await PushFire.shared.openNotificationSettings()
  // ...user returns to the app
  let status = try await PushFire.shared.syncNotificationPermission()
  ```

- **If the developer turned the preference off, a later OS re-grant does not turn it back on.**
  Say the app called `setNotificationEnabled(false)`, and later the user re-grants the OS
  permission from Settings. The automatic foreground sync sees the permission change but
  checks the saved PushFire preference before restoring anything — since the developer said
  off, it stays off. The developer's choice wins over an incidental OS-level change.

## Auth integration

Both auth providers drive automatic subscriber login and logout from your existing auth
state — you do not need to call `login`/`logout` yourself once one is configured.

### Firebase Auth

Add the `PushFireFirebaseAuth` product, then:

```swift
import PushFireFirebaseAuth

try await PushFire.configure(
    PushFireConfiguration(apiKey: "pf_pk_your_public_key"),
    authProvider: FirebaseAuthProvider()
)
```

### Supabase Auth

Add the `PushFireSupabaseAuth` product, then pass your existing `SupabaseClient`:

```swift
import PushFireSupabaseAuth

try await PushFire.configure(
    PushFireConfiguration(apiKey: "pf_pk_your_public_key"),
    authProvider: SupabaseAuthProvider(client: supabase)
)
```

`SupabaseAuthProvider` takes the client rather than reaching for a global singleton, so it
works with however your app constructs and holds its `SupabaseClient`.

To integrate a different auth system, implement the `AuthProvider` protocol yourself — it is
a single `events: AsyncStream<AuthEvent>` requirement, where `AuthEvent` is `.signedIn(AuthUser)`
or `.signedOut`.

### Custom push token provider

`PushFire.configure` also takes an optional `pushTokenProvider:` parameter. The SDK ships a
FirebaseMessaging-backed implementation by default; pass your own to replace it:

```swift
try await PushFire.configure(
    PushFireConfiguration(apiKey: "pf_pk_your_public_key"),
    pushTokenProvider: MyPushTokenProvider()
)
```

`PushTokenProvider` is a public protocol with three requirements: `apnsToken() async -> String?`,
`fcmToken() async -> String?`, and `tokenRefreshes: AsyncStream<String>`. This is the
equivalent of the Flutter SDK's `getFcmTokenOverride` escape hatch, for apps that need custom
token acquisition instead of the default Firebase-backed one.

## Device registration and recovery

The SDK keeps the device registered without app code:

- **Daily re-register.** The SDK calls `register-device` at least once every 24 hours, even
  when the push token and the permission did not change. It checks on `configure`, on a
  push-token refresh, and when the app becomes active. The call is idempotent for the same
  token. It also tells PushFire that the token is still in use, so PushFire does not remove
  the device as dead.
- **Device not found.** If PushFire answers `404` with code `device_not_found` (or a "device
  not found" message from an older backend) to `update-device`, `login-subscriber`,
  `logout-subscriber` or `setNotificationEnabled`, the SDK clears the stored device id,
  registers the device again with the current token, and retries the request once with the
  new id. It never retries more than once. After a failed recovery, it waits 30 seconds,
  doubling up to 1 hour, before it tries again.
- **Subscriber removed on the server.** If `register-device` reports that this device now
  belongs to a different subscriber (for example after you erase the subscriber on the
  server), the SDK clears the cached subscriber and emits `.subscriberLoggedOut`. It does not
  log the subscriber in again by itself. Call `login` again if the user is still signed in.
- **Logout after an erase.** If the server answers `subscriber_device_not_found`, the device
  is already detached from that subscriber. `logout()` clears the local session and does not
  throw.

- **Push token on another device.** If `update-device` answers `409 device_token_exists`,
  another device row in the project has the new token. The SDK registers the token and uses
  the device id that PushFire returns. It never takes over the subscriber of that row: it logs
  the device out of that subscriber, without a hash. A logged-in app then logs in again with
  its external id and its stored identity hash, and emits `.subscriberLoggedIn`. If that logout
  fails (for example `401` on a project with identity verification on), the SDK keeps the new
  device id, does not log in, logs one warning and does not try again. The device stays on the
  other subscriber until the next `login`. The SDK does this at most once per token per
  session.
- **Login and logout order.** `login` and `logout` run one at a time and wait for a
  registration in flight. A `register-device` reply that arrives after a login or a logout does
  not change the new session.
- **Failed logout.** If `logout()` fails with a network error, 408, 429 or 5xx, the SDK still
  clears the local session and throws. It keeps the request in the Keychain and sends it again
  on launch, on foreground and before the next `login`, until it succeeds. `reset()` keeps it.
- **First registration.** If the first `register-device` fails, the SDK tries again when the
  app comes to the foreground.

`PushFireError.isDeviceNotFound`, `isSubscriberDeviceNotFound`, `isSubscriberNotFound` and
`isDeviceTokenExists` classify these responses.

## Push receipts

PushFire counts each push as **delivered** and **opened** when the project has push analytics
on. The SDK sends the receipts to `track-message-events`.

- **Opened.** The SDK records it for each tap, with no app code (see
  [Notification taps](#notification-taps)).
- **Delivered, app in the foreground.** The SDK records it for each push iOS shows through
  your `userNotificationCenter(_:willPresent:withCompletionHandler:)`, with no app code (same
  proxy and same `trackNotificationOpens` switch as taps). Your delegate still decides how the
  push is shown. When your delegate has no `willPresent`, iOS sends a foreground push to
  `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` instead: call
  `PushFire.notificationReceived(userInfo:)` there (see below).
- **Delivered, app in the background or closed.** iOS runs no app code when a push arrives, so
  the receipt comes from a Notification Service Extension. PushFire sends every push with
  `mutable-content: 1`, so iOS starts the extension.
- Each message is reported delivered one time. With an extension and the same `appGroup` in
  the app, the extension claims the message in the App Group before iOS shows the push, and the
  app does not report it again.
- Only a push that PushFire sent (it carries `pf_mid`) gets a receipt.
- A receipt that fails with a network error, 408, 429 or 5xx stays in a queue. The app sends it
  on the next launch or foreground.
- When push analytics is off for the project, the API answers `403 feature_disabled`. The SDK
  drops the receipts and sends no more until the next launch. No error reaches the app.

### Foreground pushes without `willPresent`

```swift
func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any]
) async -> UIBackgroundFetchResult {
    PushFire.notificationReceived(userInfo: userInfo)
    return .noData
}
```

It returns at once and never throws, and is safe before `configure` completes. It also counts
a data push, should you send one; PushFire does not send data pushes today.

### Set up delivery receipts

1. In Xcode, add a **Notification Service Extension** target.
2. Add the **App Groups** capability to the app target and to the extension target, with the
   same group, for example `group.com.example.app`.
3. Add the `PushFireNotificationExtension` product to the extension target.
4. Pass the group to the app's configuration:

   ```swift
   try await PushFire.configure(
       PushFireConfiguration(apiKey: "pf_pk_your_public_key", appGroup: "group.com.example.app")
   )
   ```

5. In the extension, subclass `PushFireNotificationService`, and set the `PushFireAppGroup` key
   of the extension's Info.plist to the group:

   ```swift
   import PushFireNotificationExtension

   final class NotificationService: PushFireNotificationService {}
   ```

If your app already has an extension, call the helper from it instead, and then call the
content handler yourself:

```swift
import PushFireNotificationExtension
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        PushFireDelivery.reportDelivery(of: request, appGroup: "group.com.example.app") {
            contentHandler(request.content)  // or your changed content
        }
    }
}
```

`reportDelivery` returns at once and calls the closure after the report, within about 3 seconds
(`timeout`), also when the network is down. Use this callback form in `didReceive`: in Swift 6 a
`Task` there cannot capture the request and the content handler. An `async` form exists for
code that is already async. A failed report stays in the App Group, and the app sends it later. Without an
App Group, pass `apiKey:` (subclass: override `apiKey`).

## Optimal delivery

Optimal delivery sends each push at the hour a subscriber is most likely to open it. The SDK
gives PushFire what it needs automatically. You write no code.

- **Time zone.** Every `register-device` and `update-device` call sends the device's IANA
  time zone (`TimeZone.current.identifier`, for example `Europe/Madrid`) as `timezone`.
- **App-open activity.** When the app launches or becomes active, the SDK sends the device id
  and the time zone to `update-device`, at most once every 30 minutes. Any other device call in that
  window counts, so the SDK never sends a second one. PushFire records each call as an
  activity sample and learns the subscriber's best hour from them.

The ping needs a registered device. A failed ping does not throw and does not block the app;
the SDK logs it at debug level and tries again after 30 minutes. Optimal delivery needs a
PushFire backend with Optimal delivery; an older backend ignores the `timezone` field.

## Error handling

Every throwing SDK call throws `PushFireError`:

```swift
public enum PushFireError: Error, Sendable {
    case notInitialized
    case configuration(String)
    case device(String)
    case subscriber(String)
    case tag(String)
    case network(String, underlying: UnderlyingError?)
    case api(message: String, code: String?, statusCode: Int?, responseBody: String?)
    case identityVerificationRequired(message: String)
    case identityVerificationFailed(message: String)
}
```

- `notInitialized` — `PushFire.shared` was accessed before `configure` completed.
- `configuration` — invalid configuration or invalid arguments to an SDK call.
- `device` — device registration or notification-preference failure.
- `subscriber` — subscriber login, update, or logout failure.
- `tag` — tag operation failure.
- `network` — transport-level failure: timeout, offline, DNS. `underlying` carries the
  system error's `domain`, `code` and `message`, so you can tell these apart without
  matching on a localized string:

  ```swift
  catch PushFireError.network(_, let underlying) {
      if underlying?.code == NSURLErrorNotConnectedToInternet { queueForLater() }
  }
  ```

  Check `domain` before branching on `code`: the pair is only meaningful for errors with
  an `NSError` representation, which every `URLSession` failure has.
- `api` — a non-2xx response from the PushFire API, carrying the server's message, error
  code, HTTP status, and raw response body. The SDK reads `errors[].code` and
  `errors[].message`, and falls back to the top-level `message` and `error` fields of older
  backends.
- `identityVerificationRequired` — HTTP 401 `identity_verification_required`: the project
  requires an identity hash and the call had none. See "Identity verification".
- `identityVerificationFailed` — HTTP 401 `identity_verification_failed`: the identity hash
  does not match the external id.

The SDK does not retry either identity error, and the device recovery does not start for
them. `error.isIdentityVerificationError` is true for both.

```swift
do {
    try await PushFire.shared.login(externalId: "user_123")
} catch PushFireError.api(let message, let code, let statusCode, _) {
    print("API error \(statusCode.map(String.init) ?? "?"): \(message) (\(code ?? "no code"))")
} catch {
    print("PushFire error: \(error)")
}
```

## Data storage

The SDK persists its state in `UserDefaults` — `UserDefaults.standard`, or the suite named
by `PushFireConfiguration.userDefaultsSuiteName` — under these keys:

- `pushfire_subscriber_data` — the full logged-in subscriber, as JSON: `name`, `email`,
  `phone`, and any caller-supplied `metadata`.
- `pushfire_device_id` — the registered PushFire device id.
- `pushfire_fcm_token` — the current FCM token.
- `pushfire_subscriber_id` — the logged-in subscriber's PushFire id.
- `pushfire_last_permission_status` — the last-observed OS notification permission.
- `pushfire_notification_preference` — the PushFire notification preference.
- `pushfire_last_registered_at` — when `register-device` last succeeded (milliseconds since
  the epoch, as a string). The Flutter SDK uses the same key.
- `pushfire_last_device_activity_at` — when `update-device` last succeeded or the SDK last
  sent a session ping (milliseconds since the epoch, as a string). It throttles the ping.
- `pushfire_message_event_queue` — push receipts not sent yet.
- `pushfire_reported_capabilities` — the last capabilities (for example, whether the app has a
  Notification Service Extension) that PushFire accepted.

With `appGroup` set, the group's `UserDefaults` also holds `pushfire_extension_config` (the API
key, the base URL and the device id), `pushfire_extension_pending_events` (delivery receipts
that the extension could not send) and `pushfire_delivered_message_ids` (the last 100 message
ids reported delivered, so the app and the extension report each message one time).

The identity hash is not in `UserDefaults`. The SDK stores it, with the external id it
belongs to, in the Keychain: a generic-password item with service `app.pushfire.sdk` (plus
`.<userDefaultsSuiteName>` when set) and account `pushfire_identity`, readable after the
first unlock and never copied to another device. `logout()` and `reset()` remove it. A logout
that failed is kept in the same place, under account `pushfire_pending_logout`, because it
holds the hash.

`UserDefaults` storage is an unencrypted plist inside the app container. It is readable on
a jailbroken device and is included in unencrypted device backups. Setting
`userDefaultsSuiteName` widens that exposure to every extension in the app group. Weigh
this before putting sensitive values in `metadata`.

## Differences from the Flutter SDK

If you are porting an app between the Flutter and Swift SDKs, or maintaining both, these are
the places the behavior diverges:

1. **`PushFire.shared` throws instead of being a plain singleton getter.** The Flutter SDK's
   `PushFireSDK.instance` does not throw before initialization; the Swift `PushFire.shared`
   throws `PushFireError.notInitialized` until `configure` completes. Every call through it
   needs `try`, including calls that cannot themselves fail (see `openNotificationSettings()`
   above).
2. **Bulk tag operations report failures instead of only logging them.** The Flutter SDK's
   `addTags`/`updateTags` log failures internally and return only what succeeded, silently
   dropping the rest. The Swift SDK's `BulkTagResult` returns both `succeeded` and `failed`
   explicitly, so a caller can react to a partial failure instead of discovering it was silent.
3. **Workflow targeting is a single enum, not four separate methods.** The Flutter SDK exposes
   `createImmediateWorkflowForSubscribers`, `createImmediateWorkflowForSegments`,
   `createScheduledWorkflowForSubscribers`, and `createScheduledWorkflowForSegments`. The
   Swift SDK collapses all four into one `runWorkflow(_:for:at:)`, where `WorkflowRunTarget`
   (`.subscribers` or `.segments`) picks the target and an optional `at:` picks immediate vs.
   scheduled.
4. **The platform floor is iOS 16.0, not the historical iOS 15 assumption.** This was raised
   late in the project because `supabase-swift` 2.50+ requires iOS 16; capping below it would
   have made `PushFireSupabaseAuth` unresolvable for any app already depending on a current
   `supabase-swift`.
5. **The device-registration comparison compares like for like.** The Flutter
   `DeviceService.registerDevice` originally compared the saved raw OS permission against
   the effective (permission AND preference) value, so a device whose developer disabled
   notifications PATCHed on every launch even though nothing had changed. The Swift SDK was
   written to compare raw against raw; the Flutter SDK has since been fixed the same way, so
   the two now match.
6. **The notification preference is saved only after a successful server update, not before.**
   The Flutter `DeviceService.setNotificationEnabled` originally persisted the local
   preference before making the PATCH, so a failed request left local and remote state
   disagreeing. The Swift SDK persists only once the server confirms; the Flutter SDK has
   since been fixed the same way, so the two now match.
7. **Storage keys are read with a `flutter.` fallback.** `shared_preferences` prefixes every
   key it writes with `flutter.`, so an app migrating from the Flutter SDK holds its state
   under `flutter.pushfire_device_id`. The Swift SDK reads the unprefixed key first, falls
   back to the prefixed one, and adopts the value unprefixed — without this, a migrating app
   would look unregistered and create a second device row for the same physical device. If
   your app runs both SDKs at once, note that only the Swift SDK follows the fallback;
   writes are never mirrored back to the prefixed key.
8. **Products are split three ways instead of pulling in every auth SDK.** The Flutter SDK
   depends on `firebase_auth` and `supabase_flutter` regardless of whether you use them. The
   Swift SDK splits `PushFireFirebaseAuth` and `PushFireSupabaseAuth` into separate SPM
   products from the core `PushFire` library, so a consumer using neither downloads neither
   dependency.
9. **`createWorkflowExecution` rejects a 2xx response whose body is not JSON.** Of the nine
   endpoints, three decode a response body and six discard it. For `register-device` and
   `login-subscriber` both SDKs fail on an unparseable 200 — Flutter's client returns
   `{'success': true, 'raw_response': <body>}` and its service layer then throws because no
   id came back. `createWorkflowExecution` is the one case where they differ: Flutter returns
   the untyped map and the app believes the workflow ran, while the Swift SDK throws
   `PushFireError.api` with the response body in `responseBody` (when it is valid UTF-8;
   an empty body is reported as `{}`, which is what the decoder was handed) and the real
   HTTP status in `statusCode`. This is deliberate rather than an
   oversight — an HTML gateway page arriving with a 200 is not a workflow execution, and
   reporting success for one is how a broken deployment stays invisible. Porting this call
   needs attention anyway: Swift returns a typed `WorkflowExecutionResponse` where Flutter
   returns `Map<String, dynamic>`.
10. **Transport failures carry the system error's domain and code.** `PushFireError.network`
    has an `underlying: UnderlyingError?` holding `domain`, `code`, and `message`, so you can
    branch on `NSURLErrorNotConnectedToInternet` versus `NSURLErrorTimedOut` without matching
    a localized string. It is a snapshot rather than the error object because `any Error` is
    not `Sendable` and `PushFireError` crosses actor boundaries. The Flutter SDK keeps the
    original object in `originalError`; the Swift equivalent keeps what you can act on.

## License

MIT. See [LICENSE](LICENSE).
