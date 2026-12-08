# 003 - Tag calls accept a tag key

Status: Accepted (Erik, 2026-12-06). Applies to every PushFire SDK. Built in this SDK in 0.5.0.

## Context

The tag endpoints (`add-subscriber-tag`, `update-subscriber-tag`, `remove-subscriber-tag`)
accept exactly one of `tagId` and `tagKey` (backend decision 017, released in backend v1.31.0).
A tag key is a readable name that is unique per project, so an app does not need to look up the
tag's UUID first.

## Decision

Every SDK accepts a `tagKey` in its tag calls.

## Status in this SDK

Built in 0.5.0 (issue #18): `addTag(key:value:)`, `updateTag(key:value:)` and `removeTag(key:)`.
The names use a Swift argument label instead of the Android `addTagByKey` style. `TagService`
sends exactly one of `tagId` and `tagKey`. A key must be 1 to 64 characters (the API limit);
the SDK refuses another length before any request.

The key calls return nothing. The tag endpoints reply with a message only, no tag id, and the
public `SubscriberTag.tagId` is a non-optional `String`, so the SDK cannot fill a
`SubscriberTag` for a key call. The tag-id calls keep their `SubscriberTag` result.

The bulk calls (`addTags`, `updateTags`, `removeTags`) stay tag-id only.

## Consequences

- Apps on 0.4.0 must pass the tag id.
- The tag-key calls are additive: the tag-id calls stay, source-compatible.
