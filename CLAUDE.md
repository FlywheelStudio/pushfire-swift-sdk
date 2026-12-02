# PushFire Swift SDK

The native Swift SDK for PushFire (Swift Package Manager, iOS 16+). It registers devices with
Firebase Cloud Messaging, logs in subscribers, manages tags and starts workflows. It calls the
PushFire REST API at `https://api.pushfire.app/functions/v1`.

## Commands

| Task | Command |
| --- | --- |
| Build | `swift build` |
| Test | `swift test` |

## Codebase map

| Path | Purpose |
| --- | --- |
| `Sources/PushFire/` | The core SDK |
| `Sources/PushFireFirebaseAuth/` | Optional: log in subscribers from Firebase Auth state |
| `Sources/PushFireSupabaseAuth/` | Optional: log in subscribers from Supabase Auth state |
| `Tests/` | XCTest suites |
| `Example/` | Sample app |

## Environment variables

None. Apps pass their PushFire public key (`pf_pk_`) at setup.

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
