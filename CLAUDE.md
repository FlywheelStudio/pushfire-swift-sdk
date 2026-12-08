# CLAUDE.md

PushFire Swift SDK (SPM package `pushfire-swift-sdk`, iOS 16+). It registers the device's FCM
token with the PushFire API (Supabase edge functions at `https://api.pushfire.app/functions/v1/`)
and manages the subscriber session and tags. No backend of its own.

## Commands

See `CONTRIBUTING.md`. In short:

- Lint: `xcrun swift-format lint --recursive --strict Sources Tests Example/PushFireExample Example/NotificationService`
- Build: `xcodebuild build -scheme PushFire -destination 'platform=iOS Simulator,name=iPhone 17 Pro'`
- Test: `xcodebuild test -scheme PushFire-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro'`
  (count the `Test run with N tests` lines, one per bundle; never use `-only-testing`)
- Never push a release tag: SPM versions are git tags.

## Map

- `Sources/PushFire/` - core: `PushFire.swift` (facade), `Core/` (actor, events), `API/`
  (HTTP client, error parsing), `Services/` (device, subscriber, tag, workflow), `Models/`,
  `Platform/` (store, permission, token, lifecycle; `Live/` implementations)
- `Sources/PushFireFirebaseAuth/`, `Sources/PushFireSupabaseAuth/` - optional auth providers
- `Sources/PushFireAnalyticsCore/` - internal target (`package` access): push payload, message events, queue, App Group storage
- `Sources/PushFireNotificationExtension/` - product for a Notification Service Extension: delivery receipts, no Firebase
- `Tests/` - Swift Testing suites with fakes (no network); four bundles, including `PushFireNotificationExtensionTests`
- `Example/` - sample app (XcodeGen)

## Conventions

- Base branch `dev`. Bump `PushFire.sdkVersion` and add a `CHANGELOG.md` entry per release.
- Docs: `docs/INDEX.md`. No environment variables: the app passes the API key in
  `PushFireConfiguration`.

## Changelog (every production release)

Every production release gets a public changelog entry at https://www.pushfire.app/changelog, in
the same session. A production release is a new version tag that Swift Package Manager resolves (for example `0.2.0`).

1. Verify the change is live for users: deployed, and its feature flag (if any) on in production.
   Flagged-off work gets no entry until the flag is on.
2. Write the entry as a Sanity draft. Follow `pushfire-cms` `content/changelog/README.md`
   ([GitHub](https://github.com/FlywheelStudio/pushfire-cms/blob/main/content/changelog/README.md)).
   Write in human terms: what changed, who it helps, how to use it. No commit hashes or internal
   names. Only SDK entries show a version number.
3. Update every public docs guide the change affects (Sanity drafts). When the API changes, also
   update `pushfire-website` `src/app/openapi.json` and `src/lib/llms-txt.ts`.
4. Major release (new surface or integration, breaking change, pricing change): draft a launch blog
   post with setup steps, examples and an FAQ. Link the post and the entry both ways.
5. Tell Erik which drafts are ready. Erik publishes; Claude never publishes.

Release-please PRs keep their generated text. Do not put this checklist in the release PR.
