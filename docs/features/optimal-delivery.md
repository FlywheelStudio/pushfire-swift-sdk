# Optimal delivery support

Version 0.3.0. Supports backend decision 045 (Optimal delivery), backend PR #220. Release the
SDK after that backend change is on production.

## What it does

1. **Time zone.** Every `register-device` (POST) and `update-device` (PATCH) body includes
   `timezone`, the IANA zone from `TimeZone.current.identifier`. The backend ignores an invalid
   value. Production strips unknown keys today, so sending it early is harmless.
2. **Session ping.** On launch and on `didBecomeActive`, the SDK PATCHes `update-device` with
   the full device body, at most once every 30 minutes. The backend records an activity sample
   (at most one per UTC hour) for every successful device call and learns each subscriber's
   best hour from them.

## How it works

- `DeviceInfo.timezone` comes from `SystemDeviceInfoProvider`. Every `Device` the
  `DeviceService` builds carries it, including the register-device body (`withoutId`).
- `DeviceService.sendSessionPingIfDue()` skips when no device id or token is stored, or while a
  registration is in flight. It builds the full body (`update-device` is not a partial patch):
  stored id and token, device info, `pushNotificationEnabled` = OS permission and the PushFire
  preference, and `timezone`.
- `isSessionPingDue()` looks at the later of `pushfire_last_registered_at` and
  `pushfire_last_device_activity_at`. `update()` stamps the activity key on success, so a
  permission sync, a token change or a daily re-register counts as the ping. A stored time more
  than a minute in the future (clock moved back) is ignored.
- The ping stamps the key before the call, so a failing ping waits for the next window instead
  of retrying on every foreground.
- `PushFireCore.start()` starts the ping in a background task after auto-registration (it never holds up `configure`), because the first
  `didBecomeActive` of a cold launch can fire before the foreground observer listens. The
  foreground observer runs `syncNotificationPermission()` and then the ping. The public
  `syncNotificationPermission()` sends no ping.
- No 404 recovery in the ping: the daily re-register recovers a deleted device.

## Testing

`Tests/PushFireTests/Services/DeviceServiceSessionPingTests.swift` (injected clock): time zone
in register, update and preference bodies; `timezone` key and nil omission in encoding; full
ping body; 30-minute throttle (29 min skips, 30 min sends); throttle survives a relaunch; recent
register or update counts as the ping; no ping without a device; failed ping does not throw and
waits; future time ignored. `PushFireCoreTests`: launch ping then no foreground ping; foreground
ping when due.

## Gotchas

- The JSON key is `timezone` (lowercase z). The backend strips unknown keys, so a wrong key
  fails silently.
- `foregroundSyncsPermissionChange` expects exactly two requests. The shared throttle is what
  keeps a permission-change PATCH and a ping from both going out.
