import Foundation
import Testing
import UserNotifications

@testable import PushFireNotificationExtension

/// The README usage, verbatim. It must compile in Swift 6 language mode: a `Task` in
/// `didReceive` cannot capture the request and the content handler.
final class DocumentedUsageNotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        PushFireDelivery.reportDelivery(of: request, appGroup: "group.com.example.app") {
            contentHandler(request.content)  // or your changed content
        }
    }
}

@Test func callbackFormReportsThenCallsTheCompletionOneTime() async throws {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let calls = CallCounter()

    PushFireDelivery.report(
        messageId: "pfm_1", storage: nil, apiKey: "pf_pk_k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession(), completion: { calls.add() })

    for _ in 0..<200 where calls.value == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
    try await Task.sleep(nanoseconds: 20_000_000)
    #expect(calls.value == 1)
    #expect(transport.recorded.count == 1)
}

@Test func callbackFormCallsTheCompletionAtOnceForAnotherSender() {
    let transport = FakeDeliveryTransport(.status(200, "{}"))
    let calls = CallCounter()

    PushFireDelivery.report(
        messageId: nil, storage: nil, apiKey: "pf_pk_k", baseURL: nil, timeout: 3,
        transport: transport, session: DeliverySession(), completion: { calls.add() })

    #expect(calls.value == 1)
    #expect(transport.recorded.isEmpty)
}

final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}
