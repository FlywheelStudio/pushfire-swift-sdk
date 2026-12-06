# State

## In progress

None.

## Completed

| Feature | Date | Doc |
| --- | --- | --- |
| Identity verification (0.4.0), PR #10 open; backend live since 2026-12-03 | 2026-12-06 | [features/identity-verification.md](features/identity-verification.md) |
| Optimal delivery support (0.3.0), released | 2026-12-05 | [features/optimal-delivery.md](features/optimal-delivery.md) |
| Device recovery (0.2.0), released | 2026-12-02 | [features/device-recovery.md](features/device-recovery.md) |

## Backlog

- Identity verification: `FirebaseAuthProvider` could read the hash that the PushFire Firebase extension issues, so auto-login works with verification on. Needs the extension's contract first.
- Subscriber-scoped 404s (`subscriber_not_found` on `update-subscriber` and tag calls) do not clear the cached subscriber yet.
