# Identity verification

Version 0.4.0, released 2026-12-06 (tag `0.4.0`). Supports backend decision 047 (backend repo
`docs/decisions/047-identity-verification.md`, live in production since 2026-12-03, off for every
project until the project turns it on). Existing projects keep unverified access until 2027-12-03.
SDK decisions: [002](../decisions/002-identity-hash-in-secure-storage.md) (secure storage),
[003](../decisions/003-tag-calls-accept-tag-key.md) (tag keys, not built yet).

## What it does

1. **Header.** `login(externalId:identityHash:...)` sends the hash as `X-PushFire-Identity-Hash`.
   The SDK stores it and sends it on `login-subscriber`, `logout-subscriber`,
   `update-subscriber`, `add-subscriber-tag`, `update-subscriber-tag` and
   `remove-subscriber-tag`. `register-device` and `update-device` get no header: they name no
   subscriber.
2. **Refresh.** `setIdentityHash(_:externalId:)` replaces the stored hash (secret rotation), or
   stores one before an auth provider logs the user in. Nil removes it.
3. **Typed, terminal errors.** HTTP 401 with `identity_verification_required` or
   `identity_verification_failed` becomes `PushFireError.identityVerificationRequired` /
   `.identityVerificationFailed`. No retry.
4. **Deprecations.** `runWorkflow` and `createWorkflowExecution` need the secret key; they are
   deprecated and go in the next major version.

The SDK never computes the hash. The identity secret must not ship in an app.

## How it works

- `SecureStore` (protocol) and `KeychainStore` (live): one generic-password item, service
  `app.pushfire.sdk` (plus `.<userDefaultsSuiteName>`), account `pushfire_identity`,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The value is `IdentityCredential`
  `{externalId, hash}` as JSON.
- `SubscriberService`:
  - `login`: the passed hash, else the stored hash if its `externalId` matches. After a
    successful login it writes `{externalId, hash}` again, or removes a stored hash for
    another user. It writes again because a device recovery inside the login can run
    `handleRegisteredSubscriber`, which clears the cached subscriber and the hash.
  - `updateSubscriber`, `logout`, and `TagService` send the stored hash for the cached
    subscriber's `externalId`. `logout` reads it before `clear()`.
  - `clear()` removes the hash, so logout, `reset()` and a server-side detach all drop it.
  - A hash that is not 64 hex characters throws `PushFireError.configuration` before any
    request.
- `APIClient.send(_:body:identityHash:)` sets the header. The logger never prints headers.
- `APIClient.decodeError` maps the two 401 codes. Any other 401 stays `.api`.
- `TagService` bulk calls rethrow an identity error at once instead of collecting it per tag.
- `DeviceService.recoverAndRetry`: an identity error from the retry counts as a recovery
  success (the device was registered), so it does not start the 30-second backoff.
- Auth providers: `handleAuthEvent` calls `login` with no hash, so it uses a stored hash for
  that user if there is one.

## Gotchas

- **A wrong hash fails even while verification is off.** The Keychain keeps items after the
  app is deleted. So the hash is bound to its external id and never sent for another user.
- **Auth-provider auto-login.** With verification on, the automatic login fails
  (logged, not thrown) unless the app stored the hash first. The app can call
  `login(externalId:identityHash:)` itself.
- **The simulator Keychain needs a host app.** The round-trip test is skipped in the hostless
  test bundle (`-34018`).
- **Open state races (issue #16).** A late `register-device` reply, a failed logout and an
  unretried first registration can leave the device or subscriber state out of date. Not fixed
  in 0.4.0.
- **Source break.** Two new `PushFireError` cases break an exhaustive `switch` without
  `default` in app code.

## Testing

`Tests/PushFireTests/Services/IdentityVerificationTests.swift`:

- header sent when passed or stored, not sent when none, never sent for another external id;
- every gated endpoint carries the hash; logout sends it, then clears it; `clearLocalData`
  clears it;
- `setIdentityHash` refresh, pre-login, nil, and validation (no request for a bad value);
- 401 codes map to the typed errors, one request only, nothing stored; bulk tags stop;
- 404, re-register, then a 401: three requests, and the next recovery runs without backoff;
- Keychain query and attributes; round trip where the Keychain is reachable;
- the five contract test vectors with CryptoKit HMAC (test code only).

`PushFireCoreTests.authSignInSendsAHashSetBeforehandForThatUser` covers auto-login.
