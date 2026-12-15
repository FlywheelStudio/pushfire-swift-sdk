import Foundation

/// Manages tags on the logged-in subscriber.
actor TagService {
    private let apiClient: APIClient
    private let subscriberService: SubscriberService
    private let logger: PushFireLogger

    init(apiClient: APIClient, subscriberService: SubscriberService, logger: PushFireLogger) {
        self.apiClient = apiClient
        self.subscriberService = subscriberService
        self.logger = logger
    }

    /// How a call names the tag: by its id (UUID) or by its key (decision 003).
    enum TagReference: Sendable, Equatable {
        case id(String)
        case key(String)

        var label: String {
            switch self {
            case .id(let id): return id
            case .key(let key): return "key \(key)"
            }
        }
    }

    /// Exactly one of `tagId` and `tagKey` is set; the other is left out of the JSON.
    private struct TagBody: Encodable {
        let tagId: String?
        let tagKey: String?
        let subscriberId: String
        let value: String?

        init(_ tag: TagReference, subscriberId: String, value: String?) {
            switch tag {
            case .id(let id):
                tagId = id
                tagKey = nil
            case .key(let key):
                tagId = nil
                tagKey = key
            }
            self.subscriberId = subscriberId
            self.value = value
        }
    }

    // MARK: - Single

    @discardableResult
    func addTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await write(.addSubscriberTag, tagId: tagId, value: value)
    }

    @discardableResult
    func updateTag(_ tagId: String, value: String) async throws -> SubscriberTag {
        try await write(.updateSubscriberTag, tagId: tagId, value: value)
    }

    func removeTag(_ tagId: String) async throws {
        _ = try await write(.removeSubscriberTag, tagId: tagId, value: nil)
    }

    // MARK: - Single, by tag key

    /// The API's tag calls return no tag id, so the key calls return nothing.
    func addTag(key: String, value: String) async throws {
        try await send(.addSubscriberTag, tag: .key(key), value: value)
    }

    func updateTag(key: String, value: String) async throws {
        try await send(.updateSubscriberTag, tag: .key(key), value: value)
    }

    func removeTag(key: String) async throws {
        try await send(.removeSubscriberTag, tag: .key(key), value: nil)
    }

    // MARK: - Bulk

    /// Adds several tags. Pass an array of pairs rather than a dictionary so the order
    /// of the requests is deterministic and testable.
    func addTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await bulk(tags) { try await self.addTag($0, value: $1) }
    }

    func updateTags(_ tags: [(String, String)]) async throws -> BulkTagResult {
        try await bulk(tags) { try await self.updateTag($0, value: $1) }
    }

    func removeTags(_ tagIds: [String]) async throws -> BulkTagResult {
        var succeeded: [SubscriberTag] = []
        var failed: [BulkTagResult.Failure] = []

        for tagId in tagIds {
            do {
                // Go through `write` rather than `removeTag` so the successful removals
                // can be reported. Returning an empty `succeeded` would make a partial
                // failure indistinguishable from "nothing was attempted".
                succeeded.append(try await write(.removeSubscriberTag, tagId: tagId, value: nil))
            } catch let error as PushFireError where error.isIdentityVerificationError {
                // Every later tag would fail the same way: stop and surface it typed.
                throw error
            } catch {
                logger.warning("Failed to remove tag \(tagId)", error)
                failed.append(
                    BulkTagResult.Failure(tagId: tagId, message: Self.message(for: error))
                )
            }
        }

        if succeeded.isEmpty && !failed.isEmpty {
            throw PushFireError.tag(
                "Failed to remove every tag: \(failed.map(\.tagId).joined(separator: ", "))"
            )
        }

        return BulkTagResult(succeeded: succeeded, failed: failed)
    }

    // MARK: - Internals

    private func write(
        _ endpoint: Endpoint,
        tagId: String,
        value: String?
    ) async throws -> SubscriberTag {
        let subscriberId = try await send(endpoint, tag: .id(tagId), value: value)
        return SubscriberTag(tagId: tagId, subscriberId: subscriberId, value: value ?? "")
    }

    /// Sends one tag call for the logged-in subscriber. Returns the subscriber id.
    @discardableResult
    private func send(
        _ endpoint: Endpoint,
        tag: TagReference,
        value: String?
    ) async throws -> String {
        guard let subscriberId = await subscriberService.subscriberId() else {
            throw PushFireError.tag("No subscriber is logged in")
        }
        if case .key(let key) = tag, key.isEmpty || key.count > 64 {
            throw PushFireError.configuration("A tag key must be 1 to 64 characters")
        }

        logger.info("\(endpoint.rawValue): \(tag.label, privacy: .private)")

        try await apiClient.send(
            endpoint,
            body: TagBody(tag, subscriberId: subscriberId, value: value),
            identityHash: await subscriberService.identityHashForCurrentSubscriber()
        )
        return subscriberId
    }

    private func bulk(
        _ tags: [(String, String)],
        _ operation: (String, String) async throws -> SubscriberTag
    ) async throws -> BulkTagResult {
        var succeeded: [SubscriberTag] = []
        var failed: [BulkTagResult.Failure] = []

        for (tagId, value) in tags {
            do {
                succeeded.append(try await operation(tagId, value))
            } catch let error as PushFireError where error.isIdentityVerificationError {
                // Every later tag would fail the same way: stop and surface it typed.
                throw error
            } catch {
                logger.warning("Failed to write tag \(tagId)", error)
                failed.append(
                    BulkTagResult.Failure(tagId: tagId, message: Self.message(for: error))
                )
            }
        }

        if succeeded.isEmpty && !failed.isEmpty {
            throw PushFireError.tag(
                "Failed to write every tag: \(failed.map(\.tagId).joined(separator: ", "))"
            )
        }

        return BulkTagResult(succeeded: succeeded, failed: failed)
    }

    private static func message(for error: any Error) -> String {
        if case PushFireError.api(let message, _, _, _) = error {
            return message
        }
        if let pushFireError = error as? PushFireError {
            return pushFireError.description
        }
        return String(describing: error)
    }
}
