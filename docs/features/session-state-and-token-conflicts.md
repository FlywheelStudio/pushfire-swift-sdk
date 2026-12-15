# Session state races and push token conflicts

Version 0.5.0 (PR to `dev`, release pending). Covers issue #16 (state races) and the
`409 device_token_exists` recovery, decision [005](../decisions/005-device-token-exists-adopt-the-device.md)
(option A, Erik, 2026-12-07). Ports the React Native and Android beta fixes.

## What it does

1. **Late register reply.** A `register-device` reply that arrives after a login or a logout
   does not change the new session.
2. **Order.** `login`, `logout` and the pending-logout retry run one at a time. `login` and
   `logout` wait for a registration in flight.
3. **Failed logout.** A logout that fails with a network error, 408, 429 or 5xx still clears the
   local session and throws. The SDK saves the request and sends it again on launch, on each
   foreground, and when `register-device` returns that subscriber. A new login sends it once
   first, then goes on whatever the result: the backend login treats the device's current
   subscriber as anonymous and would rename or delete it. `reset()` keeps it, also one saved
   by its own failed logout, so the server still unlinks the old subscriber (as in Flutter).
4. **First registration.** Foreground registers when no device id is stored.
5. **409 `device_token_exists`.** When `update-device` refuses a new token because another
   device row has it, the SDK registers the token and adopts the returned device id. It never
   adopts another subscriber. See decision 005 for the full rules.

## How it works

- **Session generation.** `SubscriberService` owns a counter. Login and logout bump it at the
  start, at the persist point and at the end (`defer`). `DeviceService.create` reads it before
  `register-device` and passes it to the observer. `handleRegisteredSubscriber(_:requestGeneration:)`
  ignores a reply from an older generation.
- **`exclusive`.** Swift actors re-enter at each `await`, so the actor alone does not keep a
  login and a logout apart. `exclusive` chains each call on the previous one (`sessionTail`).
- **Pending logout.** `PendingLogout {deviceId, subscriberId, hash}` in the Keychain under
  `pushfire_pending_logout` (it holds the hash, decision 002). `isFinal` decides what is not
  saved: identity and configuration errors, and every 4xx except 404, 408 and 429.
  `subscriber_device_not_found` and `subscriber_not_found` count as success. When
  `register-device` returns another subscriber, the pending logout is dropped.
- **Ping body.** The session ping sends `{id, timezone}` only. The backend `update-device`
  schema is partial (`deviceUpdateSchema.partial()`), so the ping no longer needs the stored
  token and no longer overwrites a token or a permission change in flight.
- **409 adoption.** `DeviceService.adoptDevice` runs on the token-changed branch. It allows one
  attempt per token per session (`tokenConflictAttempts`), calls `register-device` without the
  observer, and stores an `AdoptedDevice {deviceId, subscriberId, generation}`.
  `PushFireCore.reconcileAdoptedDevice()` runs after every core-level registration
  (auto-register, token refresh, permission sync, permission request), never inside one, and
  hands it to `SubscriberService.reconcileAdoptedDevice`:
  - A login or logout since the adoption wins: nothing more happens.
  - Same subscriber as the cached one: nothing more happens.
  - Another subscriber: `logout-subscriber` for the adopted device and that subscriber, with no
    hash (detach). An anonymous app ends there.
  - A logged-in app logs in again (`login-subscriber` with the cached external id and its
    stored hash) only after the detach succeeded. A failed login clears the cached subscriber
    and emits `.subscriberLoggedOut` (decision 001 fallback).
  - A failed detach: the device id stays adopted, one warning, no retry. Only an anonymous app
    with a transient error saves a pending logout.

## External services

`register-device`, `update-device` (409 `device_token_exists`), `logout-subscriber` (401
`identity_verification_required` for an identified subscriber with no hash when verification is
on, backend PR #263, decision 052), `login-subscriber`.

## Testing

- `Tests/PushFireTests/Services/StateRaceTests.swift` (22 tests): login and logout wait for a
  registration; a reply in flight during a login does not clear the new session or its hash;
  only the current generation counts; failed (and timed-out) logout saved and retried; transient
  vs final errors; identity error not saved; `subscriber_device_not_found` ends it; a login
  sends it first and goes on when it fails; another subscriber drops it; start and foreground
  retry it; a server move clears the hash and emits `.subscriberLoggedOut`; `reset()` keeps
  it, also when its logout fails; foreground registers after a failed first registration.
- `Tests/PushFireTests/Services/DeviceTokenConflictTests.swift` (13 tests): 409 → register →
  adopt; a repeated 409 does not loop; anonymous + other subscriber → detach, no takeover;
  identity 401 on the detach keeps the device and stays anonymous; network failure saved;
  logged-in → detach, then login with the hash; logged-in + failed detach (401, 503) → no login,
  no retry; own subscriber → no login; failed re-login clears the session; a newer session wins.
- `Tests/PushFireTests/Fakes/GatedTransport.swift` holds a request until the test releases it.

## Gotchas

- Never call `login` straight over another subscriber in the 409 path. The backend RPC
  `private_login_subscriber_with_anonymous_replacement` treats an identified current subscriber
  as anonymous and renames or deletes it. Detach first.
- Normal `login()` is unchanged.
- The 401 on the detach is not proven against a real backend from this SDK. The unit tests use
  the backend's documented response.
