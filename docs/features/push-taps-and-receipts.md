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
2. **Opened receipt.** A tap on a push with `pf_mid` records `opened`.
3. **Delivered receipt.** The `PushFireNotificationExtension` product reports `delivered` from
   a Notification Service Extension: subclass `PushFireNotificationService`, or call
   `PushFireDelivery.reportDelivery(of:appGroup:apiKey:baseURL:timeout:)`.
4. **Capabilities.** The app reports `{pushAnalytics, notificationExtension}` once per change.

## How it works

- **Targets.** `PushFireAnalyticsCore` (internal, `package` access): `PushPayload`,
  `MessageEvent`, `MessageEventQueue`, `ExtensionSharedStorage`, `TrackMessageEventsRequest`.
  `PushFireNotificationExtension` uses only extension-safe API and does not link Firebase.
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

## Example app

`Example/` has a `PushFireExampleNotificationService` target (a `PushFireNotificationService`
subclass), the App Group `group.app.pushfire.example`, the URL scheme `pushfireexample`, a
"Push taps" section, and `Example/test-push.apns` for `xcrun simctl push`.

## Testing

`Tests/PushFireTests/Analytics/` (queue, payload, core types, extension detector, service, tap
API) and `Tests/PushFireNotificationExtensionTests/PushFireNotificationServiceTests.swift` (the
handler runs once, time expiry, `feature_disabled` stops the process, failed reports go to the App
Group).

## Unproven

- A real tap on a device or simulator: `simctl push` reached the running Example app, but no tap
  was made.
- The extension running and its delivery receipt reaching the backend: needs a real device and
  a real APNs push. The simulator log showed no extension run.

## Gotchas

- The extension must always call the content handler. Never make it wait for the network
  longer than the timeout.
- Do not retry `403 feature_disabled`: it is the normal answer while push analytics is off.
- A test push without `pf_mid` still returns its link from `notificationOpened`, but sends no
  receipt.
