# Docs index

- [STATE.md](STATE.md) - in progress, completed, backlog
- [features/identity-verification.md](features/identity-verification.md) - identity hash header, Keychain storage, terminal 401s, workflow deprecation
- [features/optimal-delivery.md](features/optimal-delivery.md) - automatic time zone and session ping for Optimal delivery (0.3.0)
- [features/device-recovery.md](features/device-recovery.md) - daily re-register, 404 recovery, erase handling, API error parsing
- [features/session-state-and-token-conflicts.md](features/session-state-and-token-conflicts.md) - session generation, login and logout order, pending logout, 409 `device_token_exists` recovery (0.5.0)
- [features/tag-keys.md](features/tag-keys.md) - `addTag(key:value:)`, `updateTag(key:value:)`, `removeTag(key:)` (0.5.0)
- [features/push-taps-and-receipts.md](features/push-taps-and-receipts.md) - `notificationOpened(from:)` with the push link, opened and delivered receipts, Notification Service Extension (0.5.0), foreground delivered (Unreleased)
- [decisions/001-no-automatic-relogin.md](decisions/001-no-automatic-relogin.md) - the SDK clears a stale subscriber and does not log in again by itself
- [decisions/002-identity-hash-in-secure-storage.md](decisions/002-identity-hash-in-secure-storage.md) - every app SDK stores the identity hash in the Keychain or the Keystore
- [decisions/003-tag-calls-accept-tag-key.md](decisions/003-tag-calls-accept-tag-key.md) - every SDK accepts a tag key in tag calls (built here in 0.5.0)
- [decisions/004-no-bulk-tag-calls-in-the-beta-sdks.md](decisions/004-no-bulk-tag-calls-in-the-beta-sdks.md) - the React Native and Android betas ship without bulk tag calls
- [decisions/005-device-token-exists-adopt-the-device.md](decisions/005-device-token-exists-adopt-the-device.md) - on 409 `device_token_exists`, register the token, adopt the device, detach the other subscriber first (option A)
- [decisions/006-record-every-notification-open.md](decisions/006-record-every-notification-open.md) - the SDK records every notification tap through a delegate proxy, opt-out with `trackNotificationOpens` (Erik, 2026-12-08)
