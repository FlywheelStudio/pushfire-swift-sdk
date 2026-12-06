# Docs index

- [STATE.md](STATE.md) - in progress, completed, backlog
- [features/identity-verification.md](features/identity-verification.md) - identity hash header, Keychain storage, terminal 401s, workflow deprecation
- [features/optimal-delivery.md](features/optimal-delivery.md) - automatic time zone and session ping for Optimal delivery (0.3.0)
- [features/device-recovery.md](features/device-recovery.md) - daily re-register, 404 recovery, erase handling, API error parsing
- [decisions/001-no-automatic-relogin.md](decisions/001-no-automatic-relogin.md) - the SDK clears a stale subscriber and does not log in again by itself
- [decisions/002-identity-hash-in-secure-storage.md](decisions/002-identity-hash-in-secure-storage.md) - every app SDK stores the identity hash in the Keychain or the Keystore
- [decisions/003-tag-calls-accept-tag-key.md](decisions/003-tag-calls-accept-tag-key.md) - every SDK accepts a tag key in tag calls (not built here yet)
- [decisions/004-no-bulk-tag-calls-in-the-beta-sdks.md](decisions/004-no-bulk-tag-calls-in-the-beta-sdks.md) - the React Native and Android betas ship without bulk tag calls
