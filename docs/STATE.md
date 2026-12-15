# State

## In progress

| Feature | Step | WIP |
| --- | --- | --- |
| None | | |

## Completed

| Feature | Date | Doc |
| --- | --- | --- |
| Swift SDK 0.6.0, tag `0.6.0`: foreground delivered receipts (PR #23); log privacy, pending logout sent before login and kept on reset, tighter tests (PR #22) | 2026-12-15 | [features/push-taps-and-receipts.md](features/push-taps-and-receipts.md) |
| Swift SDK 0.5.0 on `feature/0.5.0`, PR to `dev`; release (release PR, tag `0.5.0`) pending: state races (#16) and 409 option A | 2026-12-08 | [features/session-state-and-token-conflicts.md](features/session-state-and-token-conflicts.md) |
| Swift SDK 0.5.0: tag calls by tag key (#18) | 2026-12-08 | [features/tag-keys.md](features/tag-keys.md) |
| Swift SDK 0.5.0: tap callback with the push link (#15), opened and delivered receipts | 2026-12-08 | [features/push-taps-and-receipts.md](features/push-taps-and-receipts.md) |
| Identity verification (0.4.0), released: tag `0.4.0`, PRs #10 and #13; backend live since 2026-12-03 | 2026-12-06 | [features/identity-verification.md](features/identity-verification.md) |
| Optimal delivery support (0.3.0), released | 2026-12-05 | [features/optimal-delivery.md](features/optimal-delivery.md) |
| Device recovery (0.2.0), released | 2026-12-02 | [features/device-recovery.md](features/device-recovery.md) |

## Open questions for Erik

- None. The 409 question is decided: option A, decision [005](decisions/005-device-token-exists-adopt-the-device.md).
- A foreground push in an app whose notification delegate has no `willPresent` goes to the app delegate and needs `PushFire.notificationReceived(userInfo:)` there. Counting it with no app code would need swizzling the app delegate, which decision 006 rejected. Keep the explicit call?

## Backlog

- Identity verification: `FirebaseAuthProvider` could call the Firebase extension's `getIdentityHash` callable (extension 0.3.0, returns `{ externalId, identityHash }`), so auto-login works with verification on.
- Push taps and receipts: test a real tap and the Notification Service Extension delivery receipt on a device with a real APNs push.
- Subscriber-scoped 404s (`subscriber_not_found` on `update-subscriber` and tag calls) do not clear the cached subscriber yet.
