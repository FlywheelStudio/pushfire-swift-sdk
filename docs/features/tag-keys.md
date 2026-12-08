# Tag calls by tag key

Version 0.5.0 (PR to `dev`, release pending). Issue #18, decision
[003](../decisions/003-tag-calls-accept-tag-key.md).

## What it does

`addTag(key:value:)`, `updateTag(key:value:)` and `removeTag(key:)` send `tagKey` instead of
`tagId` to the three tag endpoints. They return nothing: the API returns no tag id for a key.
The tag id methods do not change. The bulk calls take tag ids only (decision 004).

## How it works

- `TagService` builds a `TagReference {id, key}`. `TagBody` encodes exactly one of `tagId` and
  `tagKey`.
- A key that is empty or longer than 64 characters throws `PushFireError.configuration` before
  any request (the backend accepts 1 to 64 characters).
- The identity hash header goes on these calls as on the id calls.

## Testing

`Tests/PushFireTests/Services/TagServiceTests.swift` (body has `tagKey` and no `tagId`, length
checks, hash header) and `Tests/PushFireTests/PushFireFacadeDelegationTests.swift`.
