# Changelog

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
