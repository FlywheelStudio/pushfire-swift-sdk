# State

## In progress

| Feature | Step | WIP |
| --- | --- | --- |
| Swift SDK 0.5.0: state races (#16), 409 option A, tag keys (#18), push receipts, tap callback (#15) | Build on `feature/0.5.0` | [wip/0.5.0.md](wip/0.5.0.md) |

## Completed

| Feature | Date | Doc |
| --- | --- | --- |
| Identity verification (0.4.0), released: tag `0.4.0`, PRs #10 and #13; backend live since 2026-12-03 | 2026-12-06 | [features/identity-verification.md](features/identity-verification.md) |
| Optimal delivery support (0.3.0), released | 2026-12-05 | [features/optimal-delivery.md](features/optimal-delivery.md) |
| Device recovery (0.2.0), released | 2026-12-02 | [features/device-recovery.md](features/device-recovery.md) |

## Open questions for Erik

- **409 `device_token_exists`, all SDKs (not decided).** When `update-device` refuses a new token
  because another device in the project has it, this SDK logs a warning and keeps the old token
  (`DeviceService.registerDevice` stores the new token only after a successful call). The next
  launch sends the same request and gets the same 409, so the device can stay on a dead token.
  Should every SDK register the new token and use the returned device ID instead?

## Backlog

- Identity verification: `FirebaseAuthProvider` could call the Firebase extension's `getIdentityHash` callable (extension 0.3.0, returns `{ externalId, identityHash }`), so auto-login works with verification on.
- Tag calls by tag key (decision [003](decisions/003-tag-calls-accept-tag-key.md)). 0.4.0 sends `tagId` only.
- Check three device and subscriber state races: late register reply, failed logout, unretried first registration (issue #16). The
  React Native and Android beta PRs (not merged) fix the same races.
- Subscriber-scoped 404s (`subscriber_not_found` on `update-subscriber` and tag calls) do not clear the cached subscriber yet.
