import Foundation

@testable import PushFire

/// Replays canned responses per endpoint, and can hold the first request to one endpoint
/// until the test releases it. Used to put a request "in flight" while another call runs.
actor GatedTransport: HTTPTransport {
    private var responses: [String: [FakeTransport.Response]]
    private var gatedPath: String?
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var recorded: [URLRequest] = []

    init(_ responses: [String: [FakeTransport.Response]], holdFirst path: String? = nil) {
        self.responses = responses
        self.gatedPath = path
    }

    var paths: [String] { recorded.map { $0.url?.lastPathComponent ?? "" } }

    /// Lets the held request go on.
    func release() {
        released = true
        gate?.resume()
        gate = nil
    }

    /// True once the held request has arrived.
    var isHolding: Bool { gate != nil }

    nonisolated func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handle(request)
    }

    private func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recorded.append(request)
        let path = request.url?.lastPathComponent ?? ""
        if path == gatedPath, !released {
            gatedPath = nil
            await withCheckedContinuation { gate = $0 }
        }
        guard var queue = responses[path], !queue.isEmpty else {
            throw PushFireError.network("GatedTransport has no response for \(path)")
        }
        let next = queue.removeFirst()
        responses[path] = queue
        let http = HTTPURLResponse(
            url: request.url!, statusCode: next.statusCode, httpVersion: nil, headerFields: nil)!
        return (next.body, http)
    }
}

/// Polls `condition` until it is true or two seconds pass.
func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return false
}
