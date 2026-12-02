# CLAUDE.md

PushFire Swift SDK (SPM package `pushfire-swift-sdk`, iOS 16+). It registers the device's FCM
token with the PushFire API (Supabase edge functions at `https://api.pushfire.app/functions/v1/`)
and manages the subscriber session and tags. No backend of its own.

## Commands

See `CONTRIBUTING.md`. In short:

- Lint: `xcrun swift-format lint --recursive --strict Sources Tests Example/PushFireExample`
- Build: `xcodebuild build -scheme PushFire -destination 'platform=iOS Simulator,name=iPhone 17 Pro'`
- Test: `xcodebuild test -scheme PushFire-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro'`
  (count the `Test run with N tests` lines, one per bundle; never use `-only-testing`)
- Never push a release tag: SPM versions are git tags.

## Map

- `Sources/PushFire/` - core: `PushFire.swift` (facade), `Core/` (actor, events), `API/`
  (HTTP client, error parsing), `Services/` (device, subscriber, tag, workflow), `Models/`,
  `Platform/` (store, permission, token, lifecycle; `Live/` implementations)
- `Sources/PushFireFirebaseAuth/`, `Sources/PushFireSupabaseAuth/` - optional auth providers
- `Tests/` - Swift Testing suites with fakes (no network)
- `Example/` - sample app (XcodeGen)

## Conventions

- Base branch `dev`. Bump `PushFire.sdkVersion` and add a `CHANGELOG.md` entry per release.
- Docs: `docs/INDEX.md`. No environment variables: the app passes the API key in
  `PushFireConfiguration`.
