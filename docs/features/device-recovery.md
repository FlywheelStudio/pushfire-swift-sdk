# Device recovery

Version 0.2.0. Supports these backend changes (decision numbers are in the backend repo
`docs/decisions`; PR numbers can change on a restack):

- PR #205, decision 023: dead tokens marked `devices.invalidated_at`.
- PR #212, decision 018: subscriber lifecycle (erase, delete-device).
- PR #200: token unique per project.
- PR #199, decision 016: error codes.

## What it does

1. **Daily re-register.** `register-device` at least once every 24 hours, also when nothing
   changed. It clears `invalidated_at` on the server.
2. **404 recovery.** A `device_not_found` on update-device, login, logout or the notification
   preference: clear the device id, register again, retry once with the new id.
3. **Erase support.** A changed subscriber id from `register-device` clears the cached subscriber
   (decision [001](../decisions/001-no-automatic-relogin.md)).
4. **Error parsing.** `errors[].code` / `errors[].message`, then `message`, then `error`.
5. **Auth events.** `PushFireCore.handleAuthEvent` already caught and logged auto-login and
   auto-logout errors before this change.

## How it works

- `DeviceService.performRegistration`: when the token is unchanged and
  `isRegistrationDue()` is true, POST `register-device`. A changed token still PATCHes
  `update-device` (a POST would create a second device row). The time of each successful
  `register-device` goes to `pushfire_last_registered_at` (milliseconds since the epoch, UTC, as a
  string; the Flutter SDK uses the same key). A missing or unreadable time, or one more than a minute in the future, is due.
- Checks run on `configure`, on push-token refresh and when the app becomes active.
- `PushFireError.isDeviceNotFound`: HTTP 404 and code `device_not_found`, or a message with
  "device" and "not found"/"does not exist". "Subscriber device not found" is excluded. Login on
  the backend answers `not_found` + "Device not found", so the message check is needed.
- Inside a registration, `updateRecoveringInPlace` re-registers directly. Calling
  `registerDevice()` there would join its own registration task and never finish.
- Outside a registration, `recoverAndRetry` clears the id, calls `registerDevice()` and runs the
  retry once. A failed registration or retry starts a backoff (30 s, doubling, max 1 h). During
  the backoff the original 404 is rethrown with no request.
- Logout: `device_not_found` → re-register, local logout, no retry (the new device belongs to an
  anonymous subscriber). `subscriber_device_not_found` → local logout, no error.
- A recovery registration writes the default preference `true` only if none is saved, so an
  opt-out survives.

## Testing

`Tests/PushFireTests/Services/DeviceRecoveryTests.swift` (real `APIClient` over
`FakeTransport`, injected clock): due / not due / missing / future time; a changed token
PATCHes; new device id stored; stale subscriber cleared; 404 on update → register → one retry
with the new id; no deadlock inside registration; opt-out kept; no loop when register or the
retry fails; backoff; gateway 404 and `subscriber_not_found` ignored; login with the old and the
new error shape; logout cases; erase with the device kept and deleted. Error shapes are in
`Tests/PushFireTests/API/APIClientTests.swift`.

## Gotchas

- A subscriber erase (backend PR #212, decision 018) does not delete the devices. It moves each
  device to a new anonymous subscriber. The next `register-device` returns the new subscriber id,
  so the SDK takes the "subscriber changed" path and emits `.subscriberLoggedOut`. Only
  `delete-device` removes a device and starts the 404 recovery. The SDK also handles a deleted
  device after an erase, in case a later backend change deletes devices.
- A device id cleared by a failed recovery stays cleared. The next registration creates a new
  device.
