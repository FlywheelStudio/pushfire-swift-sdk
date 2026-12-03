# State

## In progress

None.

## Completed

| Feature | Date | Doc |
| --- | --- | --- |
| Identity verification (unreleased), PR open, backend not deployed | 2026-12-03 | [features/identity-verification.md](features/identity-verification.md) |
| Device recovery (0.2.0) | 2026-12-01 | [features/device-recovery.md](features/device-recovery.md) |

## Backlog

- Identity verification: `FirebaseAuthProvider` could read the hash that the PushFire Firebase extension issues, so auto-login works with verification on. Needs the extension's contract first.
- Subscriber-scoped 404s (`subscriber_not_found` on `update-subscriber` and tag calls) do not clear the cached subscriber yet.
