import Foundation

/// The events the SDK has not sent yet.
///
/// A value type with no storage of its own, so the app and the notification extension use
/// the same rules: no duplicate, at most `capacity` events, oldest dropped first.
package struct MessageEventQueue: Sendable, Equatable {
    /// The contract's limit on kept events.
    package static let capacity = 200
    /// The contract's limit on events in one request.
    package static let batchSize = 100

    package private(set) var events: [MessageEvent]

    package init(events: [MessageEvent] = []) {
        self.events = []
        for event in events {
            append(event)
        }
    }

    package var isEmpty: Bool { events.isEmpty }

    /// Adds an event. Returns false when the queue already holds the same message and type.
    @discardableResult
    package mutating func append(_ event: MessageEvent) -> Bool {
        guard !events.contains(where: { $0.isDuplicate(of: event) }) else { return false }
        events.append(event)
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
        return true
    }

    /// The oldest events, at most one request's worth.
    package func nextBatch() -> [MessageEvent] {
        Array(events.prefix(Self.batchSize))
    }

    /// Removes events the backend accepted.
    package mutating func remove(_ sent: [MessageEvent]) {
        events.removeAll { queued in sent.contains { $0.isDuplicate(of: queued) } }
    }

    package mutating func removeAll() {
        events.removeAll()
    }

    // MARK: - Persistence

    /// The queue as a JSON string, for a key-value store.
    package func encoded() -> String? {
        guard let data = try? JSONEncoder().encode(events) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Reads a stored queue. Unreadable data gives an empty queue: a corrupt value must
    /// not stop the SDK.
    package init(encoded: String?) {
        guard let encoded,
            let events = try? JSONDecoder().decode([MessageEvent].self, from: Data(encoded.utf8))
        else {
            self.init()
            return
        }
        self.init(events: events)
    }
}
