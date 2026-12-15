# Changelog

## 0.6.0 - 2026-12-15

### Added

- Foreground delivery receipts, as in the Flutter SDK. The SDK reports `delivered` (origin
  `app`) for each PushFire push iOS shows while the app is in the foreground, from the
  notification delegate proxy's `willPresent`, with no app code. The app's delegate still runs
  and decides the presentation. `trackNotificationOpens: false` turns it off with open
  tracking.
- `PushFire.notificationReceived(userInfo:)` reports `delivered` for a foreground push when the
  app's notification delegate has no `willPresent` (iOS then sends the push to
  `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`). Call it there. It also
  counts a data push; PushFire does not send data pushes today.
- Each message is reported delivered one time. With `appGroup` set, the app and the
  Notification Service Extension share a claim list (`pushfire_delivered_message_ids`), so a
  push the extension reported is not reported again by the app, and the other way round.

### Fixed

- Logs no longer show the external id, the user id from an auth provider or tag keys in
  public. They are logged as private values, which the system shows as `<private>`.
- A `login` after a failed logout now sends that logout first, then logs in. Before, the login
  dropped it, and the backend login could rename or delete the old subscriber that the device
  was still linked to.

### Changed

- `reset()` now waits for a login or logout in progress before it clears local data. A logout
  that failed and was saved for retry survives `reset()` and is still sent, so the server
  unlinks the old subscriber from the device.
- With logging on, a line that holds private values is written as the redacted text, then
  ` | `, then the full text marked private. Tools that parse SDK log lines see this new format.
- A login with a saved logout first waits for that one logout request, so it can take up to one
  extra request timeout while offline.

## 0.5.0 - 2026-12-08

### Added

- Tap callback (issue #15). Call `PushFire.notificationOpened(from:)` in
  `userNotificationCenter(_:didReceive:withCompletionHandler:)`. It returns a
  `PushFireNotificationOpened` with `link` (a `URL?`), `data` (the full `userInfo`) and
  `messageId`. It returns nil for the dismiss action. `notificationOpened(userInfo:)` does
  the same from the payload. Both are static and work before `configure` completes.
- Push link. PushFire puts the link of a push in `data.link`, a string at the top level of
  `userInfo` (backend decision 051). `PushFireNotificationOpened.link` is that value as a
  `URL`, or nil when it is missing or has no scheme. The SDK does not open the link:
  route it yourself.
- Push receipts. A tap on a PushFire push (it carries `pf_mid`) sends an `opened` receipt to
  `track-message-events`. A failed receipt stays in a queue and goes out on the next launch or
  foreground.
- Automatic open tracking, on by default (`PushFireConfiguration.trackNotificationOpens`).
  `configure` puts a proxy in front of the app's `UNUserNotificationCenterDelegate`. The proxy
  records every tap that iOS delivers after `configure` starts, then passes the call on to the
  app's delegate unchanged. It stays in front when the app sets a new delegate. A tap that
  starts the app is recorded when `configure` starts on the main thread during launch. Each
  message counts as opened one time, also when the app calls `notificationOpened(from:)` too.
  `UNUserNotificationCenter.current().delegate` returns the proxy. Pass
  `trackNotificationOpens: false` to keep the delegate untouched.
- Delivery receipts. The new `PushFireNotificationExtension` product reports `delivered` from a
  Notification Service Extension. Subclass `PushFireNotificationService`, or call
  `PushFireDelivery.reportDelivery(of:appGroup:apiKey:baseURL:timeout:completion:)` from your
  own extension (an `async` form without `completion` also exists). The report waits at most 3 seconds, never throws, and the extension always shows
  the notification. Set `PushFireConfiguration.appGroup` in the app, and the same App Group in
  the extension, so the extension can read the API key and the device id.
- Tag calls by tag key (issue #18): `addTag(key:value:)`, `updateTag(key:value:)` and
  `removeTag(key:)`. The key is the one you see in the console (1 to 64 characters). They
  return nothing, because the API returns no tag id for a key. The tag id methods do not
  change.
- `PushFireError.isSubscriberNotFound` and `isDeviceTokenExists`.

### Changed

- When push analytics is off for the project, the API answers `403 feature_disabled`. The SDK
  drops the receipts, sends no more until the next launch, and reports no error to the app.
  Any other 4xx (except 408 and 429) drops the batch the same way, so there is no retry loop.
- New push token already on another device (`409 device_token_exists`): the SDK now registers
  the token and uses the device id that PushFire returns. It never takes over the other
  subscriber: it first logs the device out of that subscriber, without a hash. A logged-in app
  then logs in again with its external id and stored identity hash. If that logout fails (for
  example `401` on a project with identity verification on), the SDK keeps the device id, does
  not log in, logs one warning and does not retry. One recovery per token per session. Up to
  0.4.0 the SDK kept the old token for good.
- State races (issue #16):
  - A `register-device` reply that arrives after a login or a logout no longer overwrites the
    new session.
  - `login` and `logout` wait for a registration in flight and run one at a time.
  - A `logout` that fails with a network error, 408, 429 or 5xx still clears the local session.
    The SDK keeps the request in the Keychain and sends it again on launch and on foreground.
  - A first registration that failed is tried again when the app comes to the foreground.
- The session ping sends only the device id and the time zone to `update-device`.

## 0.4.0 - 2026-12-06

## 0.4.0 - 2026-12-06

### Added

- Identity verification. `login(externalId:identityHash:...)` takes the identity hash your
  server computes (HMAC-SHA256 of the external id with the project's identity secret). The
  SDK stores it in the Keychain with the external id and sends it as the
  `X-PushFire-Identity-Hash` header on `login-subscriber`, `logout-subscriber`,
  `update-subscriber` and the three tag calls. It never sends a stored hash for another
  external id. `logout()` and `reset()` remove it. The SDK does not compute the hash.
- `setIdentityHash(_:externalId:)` stores a new hash without a new login, for a secret
  rotation, or before an auth provider logs the user in.
- `PushFireError.identityVerificationRequired` and `.identityVerificationFailed`, for HTTP 401
  with code `identity_verification_required` or `identity_verification_failed`, and
  `PushFireError.isIdentityVerificationError`. Both are terminal: no retry, and a bulk tag
  call stops at the first one. An identity error after a device recovery does not start the
  recovery backoff.
- README: "Identity verification" section.

### Changed

- `PushFireError` has two new cases. A `switch` over `PushFireError` with no `default` must
  handle them.
- README and doc comments: `apiKey` is the public key (`pf_pk_…`), with a warning never to
  ship a secret key (`pf_sk_…`) in an app.

### Deprecated

- `runWorkflow(_:for:at:)` and `createWorkflowExecution(_:)`. Starting a workflow needs the
  secret key; call `create-workflow-execution` from your server. The next major version
  removes them.

The PushFire API checks the hash when the project turns on Settings → Identity verification.

## 0.3.0

### Added

- Automatic time zone on device calls: every `register-device` and `update-device` body
  includes `timezone`, the device's IANA time zone (`TimeZone.current.identifier`).
  `Device.timezone` exposes it.
- Session ping on launch and foreground, at most every 30 minutes: the SDK sends the full
  device to `update-device`. Any other device call in the window counts, so it never calls
  twice. Optimal delivery uses these calls to learn each subscriber's best hour. A failed
  ping is logged at debug level and never throws. The throttle time is stored under
  `pushfire_last_device_activity_at`.

Needs PushFire backend with Optimal delivery. An older backend ignores the new field.

## 0.2.0

### Added

- Daily re-register: the SDK calls `register-device` at least once every 24 hours, even when
  the push token and the permission did not change. It checks on `configure`, on a token
  refresh and when the app becomes active, and stores the last success time under
  `pushfire_last_registered_at`. PushFire marks a device whose token fails as invalidated;
  `register-device` clears the mark, so a device in use is not purged as dead.
- Recovery from a deleted device: on `404 device_not_found` (or a "device not found" message
  from an older backend) from `update-device`, `login-subscriber`, `logout-subscriber` or
  `setNotificationEnabled`, the SDK clears the stored device id, registers again and retries
  once with the new id. One recovery per operation; after a failed recovery it backs off for
  30 seconds, doubling up to 1 hour. A gateway 404 and `subscriber_not_found` do not start a
  recovery.
- `PushFireError.isDeviceNotFound` and `isSubscriberDeviceNotFound`.

### Changed

- If `register-device` returns a subscriber id that differs from the cached one (for example
  after a server-side subscriber erase), the SDK clears the cached subscriber and emits
  `.subscriberLoggedOut`. It does not log in again by itself.
- `logout()` no longer throws on `subscriber_device_not_found`: the device is already
  detached, so the SDK clears the local session and returns.
- Error parsing reads `errors[0].code` and the joined `errors[].message` first, then
  `message`, then `error`. Before, `message` and `error` came first and `code` was read only
  from the top level, so the code was always nil for the current API error shape.
- A recovery registration keeps a saved `setNotificationEnabled(false)`. The default
  preference is written only when none is saved.

## 0.1.0

Initial release.

- Automatic device registration with FCM tokens
- Subscriber login, update, and logout
- Tag management, single and bulk, with partial-failure reporting
- Notification permission and PushFire preference management, with automatic
  foreground sync
- Workflow executions, immediate and scheduled
- Event stream for device, subscriber, and token changes
- Optional automatic subscriber login via Firebase Auth or Supabase Auth
