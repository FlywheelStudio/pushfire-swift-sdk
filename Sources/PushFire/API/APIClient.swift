import Foundation

/// Sends requests to the PushFire API.
actor APIClient {
    private let config: PushFireConfiguration
    private let transport: any HTTPTransport
    private let logger: PushFireLogger

    init(config: PushFireConfiguration, transport: any HTTPTransport, logger: PushFireLogger) {
        self.config = config
        self.transport = transport
        self.logger = logger
    }

    /// Sends a request and decodes the response.
    ///
    /// `identityHash`, when set, goes out as the `X-PushFire-Identity-Hash` header.
    func send<Body: Encodable, Response: Decodable>(
        _ endpoint: Endpoint,
        body: Body,
        identityHash: String? = nil
    ) async throws -> Response {
        let (data, statusCode) = try await perform(
            endpoint, body: body, identityHash: identityHash)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw PushFireError.api(
                message: "Could not decode the response",
                code: nil,
                // The real status, not nil: without it a 200 carrying an HTML gateway
                // page is indistinguishable from a 204, and a nil status reads as though
                // no HTTP response happened at all.
                statusCode: statusCode,
                responseBody: String(data: data, encoding: .utf8)
            )
        }
    }

    /// Sends a request and discards the response body.
    func send<Body: Encodable>(
        _ endpoint: Endpoint,
        body: Body,
        identityHash: String? = nil
    ) async throws {
        _ = try await perform(endpoint, body: body, identityHash: identityHash)
    }

    /// The header that carries the identity hash. See decision 047 in the backend repo.
    static let identityHashHeader = "X-PushFire-Identity-Hash"

    private func perform<Body: Encodable>(
        _ endpoint: Endpoint,
        body: Body,
        identityHash: String?
    ) async throws -> (data: Data, statusCode: Int) {
        let url = config.baseURL.appendingPathComponent(endpoint.path)

        var request = URLRequest(url: url)
        request.httpMethod = endpoint.method
        request.timeoutInterval = config.timeout
        // The charset is explicit because the Dart SDK's http client appends it for a
        // String body, and the two SDKs must put the same bytes on the wire.
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        // Not logged: `apiRequest` logs the URL and body only.
        if let identityHash, !identityHash.isEmpty {
            request.setValue(identityHash, forHTTPHeaderField: Self.identityHashHeader)
        }
        do {
            request.httpBody = try JSONEncoder().encode(Envelope(data: body))
        } catch {
            // Caller-supplied metadata can contain values (e.g. `JSONValue.double(.nan)`)
            // that make `JSONEncoder` throw a raw `EncodingError`. Every throwing SDK
            // call is documented to throw `PushFireError`, so that error must not
            // escape here.
            throw PushFireError.configuration(
                "Could not encode the request body: \(error.localizedDescription)",
                underlying: PushFireError.Underlying(error)
            )
        }

        logger.apiRequest(method: endpoint.method, url: url.absoluteString, body: request.httpBody)

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as PushFireError {
            throw error
        } catch {
            logger.error("Network error during \(endpoint.method) \(endpoint.path)", error)
            throw PushFireError.network(
                error.localizedDescription,
                underlying: PushFireError.Underlying(error)
            )
        }

        logger.apiResponse(
            method: endpoint.method,
            url: url.absoluteString,
            statusCode: response.statusCode,
            body: data
        )

        guard (200..<300).contains(response.statusCode) else {
            let apiError = Self.decodeError(statusCode: response.statusCode, body: data)
            // The response body above is logged at debug level and marked `.private`, so
            // without this line a shipped app gives no usable trace of a 401 or 422. The
            // message here is the server's own, already extracted, and carries no
            // credentials.
            logger.error(
                "\(endpoint.method) \(endpoint.path) failed with HTTP \(response.statusCode)",
                apiError
            )
            throw apiError
        }

        return (data.isEmpty ? Data("{}".utf8) : data, response.statusCode)
    }

    /// Wraps a body in the backend's `{"data": ...}` envelope.
    private struct Envelope<T: Encodable>: Encodable {
        let data: T
    }

    /// Extracts the error code and the most useful error message the server gave us.
    ///
    /// The API (backend PR #199 and later) sends
    /// `{"error": "...", "errors": [{"code": "...", "message": "..."}]}`. Older backends
    /// send `{"error": "..."}` or `{"message": "..."}`, and validation errors
    /// `{"errors": [{"path": "...", "message": "..."}]}`.
    ///
    /// Message precedence: the joined `errors[].message`, then `message`, then `error`,
    /// then the raw body, then a status fallback. The code is `errors[0].code`, then a
    /// top-level `code`. It mirrors the Dart client. A value of an unexpected type is
    /// skipped, so an unknown shape cannot fail the parse.
    static func decodeError(statusCode: Int, body: Data) -> PushFireError {
        let raw = String(data: body, encoding: .utf8)
        var message = ""
        var code: String?

        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let joined = joinValidationErrors(json["errors"]) {
                message = joined
            } else if let value = json["message"] as? String, !value.isEmpty {
                message = value
            } else if let value = json["error"] as? String, !value.isEmpty {
                message = value
            } else {
                message = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            code = firstErrorCode(json["errors"]) ?? (json["code"] as? String)
        } else {
            message = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        if message.isEmpty {
            message = "API request failed with status \(statusCode)"
        }

        if statusCode == 401 {
            switch code {
            case "identity_verification_required":
                return .identityVerificationRequired(message: message)
            case "identity_verification_failed":
                return .identityVerificationFailed(message: message)
            default:
                break
            }
        }

        return .api(message: message, code: code, statusCode: statusCode, responseBody: raw)
    }

    /// The first `code` string in an `errors` array, if any.
    private static func firstErrorCode(_ errors: Any?) -> String? {
        guard let list = errors as? [Any] else { return nil }
        return list.lazy.compactMap { ($0 as? [String: Any])?["code"] as? String }.first
    }

    /// Joins messages from a validation-style `errors` array, e.g.
    /// `{"errors":[{"path":"data.phone","message":"Phone is required"}]}`.
    /// Returns nil when `errors` is not a non-empty array carrying messages.
    private static func joinValidationErrors(_ errors: Any?) -> String? {
        guard let list = errors as? [Any], !list.isEmpty else { return nil }
        let messages = list.compactMap { ($0 as? [String: Any])?["message"] as? String }
            .filter { !$0.isEmpty }
        return messages.isEmpty ? nil : messages.joined(separator: "; ")
    }
}
