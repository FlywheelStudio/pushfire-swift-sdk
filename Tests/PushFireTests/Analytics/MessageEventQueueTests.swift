import Foundation
import PushFireAnalyticsCore
import Testing

private func event(
    _ id: String,
    _ type: MessageEvent.Kind = .opened,
    origin: MessageEvent.Origin = .app
) -> MessageEvent {
    MessageEvent(messageId: id, type: type, occurredAt: Date(), origin: origin)
}

@Test func queueDropsADuplicateMessageAndType() {
    var queue = MessageEventQueue()

    let first = queue.append(event("pfm_b_1"))
    let again = queue.append(event("pfm_b_1"))
    // The origin is not part of the identity: the backend records one delivery.
    let delivered = queue.append(event("pfm_b_1", .delivered))
    let deliveredAgain = queue.append(event("pfm_b_1", .delivered, origin: .extension))

    #expect(first)
    #expect(!again)
    #expect(delivered)
    #expect(!deliveredAgain)
    #expect(queue.events.count == 2)
}

@Test func queueKeepsTheNewest200Events() {
    var queue = MessageEventQueue()
    for index in 0..<250 {
        queue.append(event("pfm_b_\(index)"))
    }

    #expect(queue.events.count == 200)
    // The 50 oldest are gone.
    #expect(queue.events.first?.messageId == "pfm_b_50")
    #expect(queue.events.last?.messageId == "pfm_b_249")
}

@Test func batchHoldsAtMost100OldestEvents() {
    var queue = MessageEventQueue()
    for index in 0..<150 {
        queue.append(event("pfm_b_\(index)"))
    }

    let batch = queue.nextBatch()
    #expect(batch.count == 100)
    #expect(batch.first?.messageId == "pfm_b_0")

    queue.remove(batch)
    #expect(queue.events.count == 50)
    #expect(queue.events.first?.messageId == "pfm_b_100")
}

@Test func queueSurvivesEncodingAndDecoding() {
    var queue = MessageEventQueue()
    queue.append(event("pfm_b_1"))
    queue.append(event("pfm_a_2", .delivered, origin: .extension))

    let restored = MessageEventQueue(encoded: queue.encoded())

    #expect(restored == queue)
}

@Test func unreadableStoredQueueGivesAnEmptyQueue() {
    #expect(MessageEventQueue(encoded: nil).isEmpty)
    #expect(MessageEventQueue(encoded: "not json").isEmpty)
    #expect(MessageEventQueue(encoded: #"{"events":1}"#).isEmpty)
}
