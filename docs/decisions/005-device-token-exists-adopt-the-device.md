# 005 - On 409 `device_token_exists`, register the token and adopt that device

Status: Accepted (Erik, 2026-12-07). Option A. Applies to every PushFire app SDK. Built in this
SDK in 0.5.0. Makes an exception to [001](001-no-automatic-relogin.md).

## Context

`update-device` refuses a new push token with HTTP 409 `device_token_exists` when another device
row in the project already has that token (backend: tokens are unique per project,
`private_update_device`). Up to 0.4.0 the SDK logged a warning and kept the old token. The next
launch sent the same request and got the same 409, so the device could stay on a dead token for
good.

`register-device` with a token that the project already has returns the existing row's
`deviceId` and its `subscriberId` (`private_register_device_with_anonymous_subscriber`, backend
migration `20261202030000_push_token_hygiene_and_retry.sql`). That subscriber can be another app
user.

## Decision

When `update-device` returns 409 `device_token_exists`:

1. Call `register-device` with the new token. Adopt the returned device id and store the new
   token.
2. Do not let the generic "subscriber changed" path (decision 001) run for this reply. It would
   clear the cached subscriber and its identity hash first.
3. After the registration ends, and only if no login or logout ran since the request went out
   (the session generation, issue #16):
   - **Same subscriber** as the cached one: nothing more to do.
   - **Another subscriber, any app state**: first detach the device from it. Call
     `logout-subscriber` for the adopted device and the returned subscriber, without a hash, so
     the server moves the device to a new anonymous subscriber. Never adopt the other subscriber.
   - **Logged in** (a cached external id), and only after the detach succeeded: log in again on
     the adopted device with that external id and the identity hash stored for it. The cached
     profile stays. If the login fails, clear the cached subscriber and emit
     `.subscriberLoggedOut` (the decision 001 fallback).
   - **Logged in, and the detach failed** (for example 401): keep the adopted device id and the
     cached subscriber, do not log in, log one warning, do not retry.
   - **Logged in, and the reply names no subscriber**: log in again directly.

   Why detach first: the backend login RPC
   (`private_login_subscriber_with_anonymous_replacement`) treats the device's current
   subscriber as anonymous even when it has an external id. A login straight over another user's
   subscriber renames or deletes that user. The React Native SDK does the same
   (`handleTokenOwner`, `src/core/subscriberService.ts`).
4. One recovery per token per session. A second 409 for the same token is not recovered again:
   the SDK keeps the old token for that session, as in 0.4.0.

## Logout with the public key

`logout-subscriber` runs `private_check_subscriber_identity` for a client key. It returns `ok`
when the project has identity verification off and no hash is sent, and for an anonymous
subscriber. It returns 401 `identity_verification_required` when verification is on and the
other subscriber has an external id (backend PR #263, decision 052). The SDK cannot fix that 401: it has no hash for another user.

Safest behavior for that case: keep the adopted device id (the push token reaches this phone
through that row whatever the SDK stores, so refusing the row changes nothing for privacy), log a
warning, and do not retry. The device stays linked to the other subscriber until the app logs a
user in, which moves the device to the app's own subscriber. For an anonymous app, a network error,
408, 429 or 5xx on this logout is saved as a pending logout and sent again (issue #16). For a
logged-in app, every failed detach is final for the session: the SDK must not log in over the
other subscriber, and a pending logout cannot carry the later login.

## Alternatives considered

- **Keep the old token (0.4.0).** Rejected: the device can stay on a dead token for good.
- **Option B, adopt the device and its subscriber as they are.** Rejected: an anonymous app would
  silently act as another user.
- **Delete the other device row.** Not possible with the public key (`delete-device` rejects it),
  and it would erase another install's state.

## Consequences

- A logged-in user keeps the session across the token change when the detach succeeds. When it
  fails, the device stays on the other subscriber until the next login.
- An anonymous app on a verification-on project can stay linked to another identified subscriber
  until a login. Same as an app reinstall today, where register-device returns the old
  subscriber and the SDK has nothing cached to compare.
- Tests: `Tests/PushFireTests/Services/DeviceTokenConflictTests.swift`.
