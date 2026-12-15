import Foundation
import os

/// Whether a value in a log line may be shown in public logs.
enum LogPrivacy: Sendable {
    case `public`
    case `private`
}

/// A log line whose interpolated values are marked public or private.
///
/// Literal text and a plain `\(value)` are public. Mark anything that identifies a person or
/// a credential with `\(value, privacy: .private)`: an external id, a push token, an identity
/// hash, a tag key or a tag value. IDs that PushFire generates (device, subscriber, tag and
/// workflow ids) are public.
struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    struct Segment: Sendable, Equatable {
        let text: String
        let isPrivate: Bool
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var segments: [Segment] = []

        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) {
            segments.append(Segment(text: literal, isPrivate: false))
        }

        mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy = .public) {
            segments.append(
                Segment(text: String(describing: value), isPrivate: privacy == .private))
        }
    }

    private(set) var segments: [Segment]

    init(stringLiteral value: String) {
        segments = [Segment(text: value, isPrivate: false)]
    }

    init(stringInterpolation: StringInterpolation) {
        segments = stringInterpolation.segments
    }

    static func + (lhs: LogMessage, rhs: LogMessage) -> LogMessage {
        var joined = lhs
        joined.segments += rhs.segments
        return joined
    }

    /// The text with each private value replaced by `<private>`. Safe for public logs.
    var redacted: String {
        segments.map { $0.isPrivate ? "<private>" : $0.text }.joined()
    }

    /// The text with every value.
    var full: String {
        segments.map(\.text).joined()
    }

    var hasPrivateValues: Bool {
        segments.contains { $0.isPrivate }
    }
}

enum LogLevel: Sendable {
    case debug
    case info
    case warning
    case error
}

/// Where log lines go. `OSLogSink` in production; tests inject a recorder.
protocol LogSink: Sendable {
    func write(_ level: LogLevel, _ message: LogMessage)
}

/// Writes to `os.Logger`. The redacted text is public; the full text, only present when the
/// line has private values, is `.private`, so the system shows it as `<private>` unless
/// private data logging is on for the device.
struct OSLogSink: LogSink {
    private let logger = Logger(subsystem: "app.pushfire.sdk", category: "PushFire")

    func write(_ level: LogLevel, _ message: LogMessage) {
        let type: OSLogType
        switch level {
        case .debug: type = .debug
        case .info: type = .info
        // `Logger.warning` logs at the error level.
        case .warning, .error: type = .error
        }
        let redacted = message.redacted
        if message.hasPrivateValues {
            let full = message.full
            logger.log(level: type, "\(redacted, privacy: .public) | \(full, privacy: .private)")
        } else {
            logger.log(level: type, "\(redacted, privacy: .public)")
        }
    }
}

/// Logs SDK activity when enabled in configuration.
struct PushFireLogger: Sendable {
    private let sink: any LogSink
    private let enabled: Bool

    init(enabled: Bool, sink: any LogSink = OSLogSink()) {
        self.enabled = enabled
        self.sink = sink
    }

    func info(_ message: LogMessage) {
        write(.info, message, nil)
    }

    func debug(_ message: LogMessage, _ error: (any Error)? = nil) {
        write(.debug, message, error)
    }

    func warning(_ message: LogMessage, _ error: (any Error)? = nil) {
        write(.warning, message, error)
    }

    func error(_ message: LogMessage, _ error: (any Error)? = nil) {
        write(.error, message, error)
    }

    func apiRequest(method: String, url: String, body: Data?) {
        guard enabled else { return }
        let bodyText = body.flatMap { String(data: $0, encoding: .utf8) } ?? "<empty>"
        write(.debug, "→ \(method) \(url) \(bodyText, privacy: .private)", nil)
    }

    func apiResponse(method: String, url: String, statusCode: Int, body: Data) {
        guard enabled else { return }
        let bodyText = String(data: body, encoding: .utf8) ?? "<binary>"
        write(.debug, "← \(method) \(url) [\(statusCode)] \(bodyText, privacy: .private)", nil)
    }

    private func write(_ level: LogLevel, _ message: LogMessage, _ error: (any Error)?) {
        guard enabled else { return }
        if let error {
            sink.write(level, message + ": \(String(describing: error))")
        } else {
            sink.write(level, message)
        }
    }
}
