import Foundation

/// The `track-message-events` call, for a process that does not link the full SDK.
package enum TrackMessageEventsRequest {
    package static let path = "track-message-events"
    package static let defaultBaseURL = URL(string: "https://api.pushfire.app/functions/v1/")!

    private struct Envelope: Encodable {
        let data: TrackMessageEventsBody
    }

    /// Builds the request with the same headers and envelope the SDK's `APIClient` sends.
    package static func make(
        baseURL: URL,
        apiKey: String,
        body: TrackMessageEventsBody,
        timeout: TimeInterval
    ) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(Envelope(data: body))
        return request
    }

    /// Whether a reply says push analytics is off for the project.
    ///
    /// The backend replies `403` with `{"error": "...", "errors": [{"code":
    /// "feature_disabled", ...}]}`. A top-level `code` is accepted too.
    package static func isFeatureDisabled(statusCode: Int?, body: Data?) -> Bool {
        guard statusCode == 403, let body,
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        if json["code"] as? String == featureDisabledCode { return true }
        let errors = json["errors"] as? [[String: Any]] ?? []
        return errors.contains { $0["code"] as? String == featureDisabledCode }
    }

    /// Whether a failed reply can succeed later: no reply, 408, 429 or 5xx. Any other 4xx
    /// (a bad body, a bad key, a missing function) fails the same way on every retry.
    package static func isRetryable(statusCode: Int?) -> Bool {
        guard let statusCode else { return true }
        return statusCode >= 500 || statusCode == 408 || statusCode == 429 || statusCode == 0
    }

    private static let featureDisabledCode = "feature_disabled"
}
