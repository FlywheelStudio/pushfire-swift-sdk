# 002 - The identity hash lives in secure storage

Status: Accepted (Erik, 2026-12-06). Applies to every PushFire app SDK.

## Context

The identity hash (backend decision 047) proves to the API that the app may act as one
subscriber. Anyone who reads the hash from the device can make the hash-protected calls for that
user. Plain app storage (`UserDefaults`, SharedPreferences, AsyncStorage) is not encrypted and is
included in unencrypted device backups.

## Decision

Every app SDK stores the identity hash only in secure storage: the Keychain on iOS, the Keystore
on Android.

## How this SDK does it (0.4.0)

`KeychainStore` writes one generic-password item: service `app.pushfire.sdk` (plus
`.<userDefaultsSuiteName>`), account `pushfire_identity`, accessibility
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The value is `{externalId, hash}` as JSON.
The hash is never written to `UserDefaults`. See
[features/identity-verification.md](../features/identity-verification.md).

## Alternatives considered

- Store the hash with the subscriber in `UserDefaults`: not encrypted, and readable from a
  backup.
- Keep the hash in memory only: the app must fetch it again after each launch.

## Consequences

- Keychain items survive an app uninstall, so the SDK binds the hash to its external id and never
  sends it for another user.
- The simulator Keychain needs a host app, so the Keychain round-trip test is skipped in the
  hostless test bundle.
