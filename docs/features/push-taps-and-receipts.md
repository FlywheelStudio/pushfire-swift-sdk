# Push taps and receipts

Version 0.5.0 (PR to `dev`, release pending). Issue #15 (tap callback). Backend contract:
`track-message-events` (backend decision 049, `docs/features/push-analytics.md`), push link
(backend decision 051, PR #253). Ported from the uncommitted draft in
`~/Developer/PushFire/sdks/swift-push-analytics`.

## What it does

1. **Tap callback.** `PushFire.notificationOpened(from:)` (static) returns a
   `PushFireNotificationOpened` with `link`, `data` and `messageId`, or nil for the dismiss
   action. `notificationOpened(userInfo:)` does the same from the payload. The link is
   `data.link`, the top-level `link` string of `userInfo`, kept only when it has a scheme. The
   SDK never opens it.
2. **Opened receipt.** A tap on a push with `pf_mid` records `opened`, with no app code
   (Erik, 2026-12-08: record all opens). `trackNotificationOpens` (default true) turns it off.
3. **Delivered receipt.** The `PushFireNotificationExtension` product reports `delivered` from
   a Notification Service Extension: subclass `PushFireNotificationService`, or call
   `PushFireDelivery.reportDelivery(of:appGroup:apiKey:baseURL:timeout:completion:)` (an `async`
   form exists for async code; a `Task` in `didReceive` does not compile in Swift 6).
4. **Foreground delivered receipt** (Unreleased, after 0.5.0). Matches the Flutter SDK, which
   reports `delivered` from `FirebaseMessaging.onMessage`. The proxy's `willPresent` records
   `delivered` (origin `app`) for a push with `pf_mid`, then forwards to the app's delegate.
   `PushFire.notificationReceived(userInfo:)` does the same for a foreground push that iOS
   sends to `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` because the
   app's delegate has no `willPresent`. It also counts a data push; the backend never sets
   `content-available`, so PushFire sends none today.
5. **Capabilities.** The app reports `{pushAnalytics, notificationExtension}` once per change.

## How it works

- **Targets.** `PushFireAnalyticsCore` (internal, `package` access): `PushPayload`,
  `MessageEvent`, `MessageEventQueue`, `ExtensionSharedStorage`, `TrackMessageEventsRequest`.
  `PushFireNotificationExtension` uses only extension-safe API and does not link Firebase.
- **Automatic tap capture.** `PushFire.configure` installs `NotificationOpenTracker` on the main
  thread before its first `await`. The tracker sets a `NotificationDelegateProxy` as the
  `UNUserNotificationCenter` delegate and keeps the app's delegate weakly. It watches the
  `delegate` key (KVO) and wraps a new delegate on the next main run loop turn (not inside the
  change notification, so Firebase Messaging, which watches the same key, sees the changes in
  order). At most 20 rewraps, then a warning, so two wrapping libraries cannot loop.
  - The proxy implements `didReceive` (record, then forward or complete), `willPresent` and
    `openSettingsFor`. `responds(to:)` for the two optional methods mirrors the app's delegate:
    Firebase Messaging swizzles a method only when the delegate responds, and an added method
    with no original would swallow the app's `willPresent`.
  - Firebase Messaging swizzles one delegate at a time (`FIRMessagingRemoteNotificationsProxy`):
    when the proxy goes in, it unswizzles the app's class and swizzles the proxy class, so it
    handles each notification one time.
- **Foreground delivery.** `willPresent` only reaches the proxy when the app's delegate
  implements it (the `responds(to:)` mirror stays): without it iOS sends a foreground push to
  `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`, and Firebase
  Messaging does not swizzle `willPresent` for the same reason. That path (and data pushes,
  which PushFire does not send today) is not captured automatically: catching them would need swizzling the app delegate, which
  decision 006 rejected. Flutter gets them through FlutterFire's own app delegate hooks.
- **One delivered per message.** `deliveredMessageIds` in `PushFire` (in-process, like
  `openedMessageIds`). Across processes, `ExtensionSharedStorage.claimDelivery(of:)` keeps the
  last 100 ids in `pushfire_delivered_message_ids`. The extension claims before it sends (after
  the per-process `feature_disabled` check); `MessageAnalyticsService.record` claims each
  app-origin `delivered` event and drops it when the id is taken. The extension runs before iOS
  shows the push, so it claims first. The claim is read-modify-write, not atomic across
  processes; the backend keeps the first receipt per message and type anyway. Without an App
  Group there is no cross-process dedupe.
- **One count per message.** `PushFire.recordMessageEvent` keeps the message ids already opened
  in this process (`openedMessageIds`) and skips a second `opened`. The proxy and the app's own
  `notificationOpened(from:)` call for the same tap send one receipt.
- **Before configure.** A cold-start tap reaches the delegate before `configure` ends. The
  facade keeps events in `eventsBeforeConfigure` and hands them over in `install(_:)`.
- **`MessageAnalyticsService`** (actor). Persistent queue (`pushfire_message_event_queue`), one
  flush at a time. It flushes on record, on start (background task) and on foreground.
  - `403 feature_disabled`: drop the queue and the extension's pending events, stop until the
    next launch, mark the capabilities as reported (the backend records them while the flag is
    off). No error to the app.
  - Any other 4xx except 408 and 429: drop the batch, stop until the next launch. The endpoint
    never answers 404 for a message id, so there is no 404 retry loop.
  - Network error, 408, 429, 5xx: keep the events.
- **App Group.** With `PushFireConfiguration.appGroup`, the app writes
  `pushfire_extension_config` (API key, base URL, device id) before registration and on each
  flush. The extension reads it, and writes failed reports to
  `pushfire_extension_pending_events`, which the app absorbs on its next flush.
- **Extension.** `PendingDelivery` calls the content handler exactly once, from the report task
  or from `serviceExtensionTimeWillExpire`. Default timeout 3 s. A `403 feature_disabled` sets a
  per-process flag (`DeliverySession`) so the extension sends no more reports.
- **`mutable-content`.** The backend worker (`engine/queues/send-push-notifications/worker.ts`,
  main / v1.35.0, the only FCM send path) sets `apns.payload.aps.mutable-content: 1` and
  `pf_mid` on every push, so iOS starts the extension.

## Taps captured automatically

- Every tap (default and custom actions) that iOS delivers after `configure` starts.
- Taps after the app sets a new delegate (rewrapped on the next main run loop turn).
- The tap that starts the app, when `configure` starts on the main thread during launch, before
  iOS delivers the tap.
- Not captured: the dismiss action; a tap delivered before `configure` starts (for example
  `configure` after a login screen); every tap with `trackNotificationOpens: false`; taps after
  the 20-rewrap limit.

## Example app

`Example/` has a `PushFireExampleNotificationService` target (a `PushFireNotificationService`
subclass), the App Group `group.app.pushfire.example`, the URL scheme `pushfireexample`, a
"Push taps" section, and `Example/test-push.apns` for `xcrun simctl push`.

## Testing

`Tests/PushFireTests/Analytics/` (queue, payload, core types, extension detector, service, tap
API; `NotificationOpenTrackerTests`: proxy in front, forwarding, no app delegate, optional
methods mirror the app, later delegate rewrapped, rewrap limit, cold-start tap reported once,
warm tap with the app also calling reported once, dismiss not counted, foreground push
recorded and forwarded with the app's options, foreground delivered sent, other sender not
sent, proxy and app call sent once, a push the extension claimed not sent, a second `notificationReceived` after the first send
not sent again, `notificationReceived` sent),
`MessageAnalyticsServiceTests` (delivered kept offline and flushed, `feature_disabled` stops
delivered, extension claim skips the app's delivered, app claims for the extension) and `Tests/PushFireNotificationExtensionTests/PushFireNotificationServiceTests.swift` (the
handler runs once, time expiry, `feature_disabled` stops the process, failed reports go to the App
Group, the extension claims the message, a message the app claimed is not sent, the claim list
keeps the newest 100).

## Unproven

- Automatic capture of the launch tap on a device: the order of iOS's launch tap and the
  `configure` task is not tested on a real launch. Unit tests cover a tap that reaches the proxy
  before `configure` completes.
- Coexistence with Firebase Messaging swizzling on a device: the analysis comes from the Firebase
  source (`FIRMessagingRemoteNotificationsProxy.m`), not from a run.

- A real tap on a device or simulator: `simctl push` reached the running Example app, but no tap
  was made.
- The extension running and its delivery receipt reaching the backend: needs a real device and
  a real APNs push. The simulator log showed no extension run.

- Foreground delivery on a device: `willPresent` through the proxy with Firebase Messaging
  swizzling, and the extension's claim being visible to the app in the same second, are covered
  by unit tests only.

## Gotchas

- The extension must always call the content handler. Never make it wait for the network
  longer than the timeout.
- Do not retry `403 feature_disabled`: it is the normal answer while push analytics is off.
- A test push without `pf_mid` still returns its link from `notificationOpened`, but sends no
  receipt.
