# 006 - Record every notification open without app code

Status: Accepted (Erik, 2026-12-08). Built in this SDK in 0.5.0.

## Context

Up to the first 0.5.0 build, the SDK sent an `opened` receipt only when the app called
`PushFire.notificationOpened(from:)`. An app that did not call it reported no opens, so push
analytics undercounted.

## Decision

The SDK records every tap it can see, with no app code beyond `configure`.

- `configure` puts a proxy in front of the app's `UNUserNotificationCenterDelegate`. The proxy
  records the tap and passes every call to the app's delegate unchanged.
- The proxy goes back in front when the app sets a new delegate.
- Each message counts as opened one time per process, also when the app calls
  `notificationOpened(from:)` for the same tap.
- Opt-out: `PushFireConfiguration(trackNotificationOpens: false)`.

## Alternatives considered

- **Method swizzling on the app delegate's class.** Rejected: Firebase Messaging swizzles the
  same methods and restores its saved implementation when the delegate changes. Two swizzlers on
  one class can drop each other's code.
- **Keep the explicit call only.** Rejected by Erik: opens must not depend on app code.

## Consequences

- `UNUserNotificationCenter.current().delegate` returns the proxy, not the app's object.
- A tap that iOS delivers before `configure` starts is not recorded automatically. Start
  `configure` on the main thread during launch.
- Tests: `Tests/PushFireTests/Analytics/NotificationOpenTrackerTests.swift`.
