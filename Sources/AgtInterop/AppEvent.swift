import AgtCore
import Foundation

/// Public, versioned event emitted by the daemon for outside tools (webhooks, socket subscribers, `agco events`).
///
/// This is a public contract, documented in `docs/integrations.md`: field names and type names only change with a
/// new `schema` number. The database schema, by contrast, is internal and may change at any release.
///
/// An event carries two sets of fields. `data` holds metadata (ids, project name, states, numbers) and is always
/// sent. `titleData` holds human-written labels (session title) and is only merged into `data` when the receiver
/// asked for the `titles` privacy level. No event ever carries prompt text, message bodies or transcript content.
public struct AppEvent: Sendable, Equatable {
    public static let schemaVersion = 1

    public var id: String
    public var type: String
    public var occurredAt: Date
    public var data: [String: JSONValue]
    public var titleData: [String: JSONValue]

    public init(type: String, data: [String: JSONValue], titleData: [String: JSONValue] = [:],
                id: String = UUID().uuidString.lowercased(), occurredAt: Date = Date()) {
        self.id = id; self.type = type; self.occurredAt = occurredAt; self.data = data; self.titleData = titleData
    }

    public init(_ type: AppEventType, data: [String: JSONValue], titleData: [String: JSONValue] = [:],
                id: String = UUID().uuidString.lowercased(), occurredAt: Date = Date()) {
        self.init(type: type.rawValue, data: data, titleData: titleData, id: id, occurredAt: occurredAt)
    }

    /// The envelope as sent to a receiver at the given privacy level.
    public func envelope(privacy: PrivacyLevel) -> JSONValue {
        var d = data
        if privacy == .titles { for (k, v) in titleData { d[k] = v } }
        return .object([
            "schema": .int(Int64(Self.schemaVersion)),
            "id": .string(id),
            "type": .string(type),
            "occurred_at": .string(Self.timestamp(occurredAt)),
            "privacy": .string(privacy.rawValue),
            "data": .object(d),
        ])
    }

    /// Envelope bytes: compact JSON with sorted keys, so the signed body is stable.
    public func encoded(privacy: PrivacyLevel) -> Data {
        (try? JSONEncoder.agtLine.encode(envelope(privacy: privacy))) ?? Data()
    }

    /// ISO 8601 in UTC with milliseconds: `2026-11-28T09:41:07.123Z`.
    public static func timestamp(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }

    public static func timestamp(ms: Int64) -> String { timestamp(Date(timeIntervalSince1970: Double(ms) / 1000)) }
}

/// Event types of schema 1. A receiver should ignore types it does not know: new ones may be added without a
/// schema bump, existing ones keep their fields.
public enum AppEventType: String, CaseIterable, Sendable {
    case sessionStarted = "session.started"
    case sessionStateChanged = "session.state_changed"
    case sessionWaitingInput = "session.waiting_input"
    case sessionEnded = "session.ended"
    case quotaThresholdCrossed = "quota.threshold_crossed"
    case quotaReset = "quota.reset"
    case busMessageReceived = "bus.message_received"
    case taskFailed = "task.failed"
    /// Sent only by "Send test event": never produced by the daemon on its own, and never filtered out.
    case integrationTest = "integration.test"

    /// Types a user can pick in an integration's filter.
    public static var selectable: [AppEventType] { allCases.filter { $0 != .integrationTest } }
}

/// What an event may reveal beyond metadata.
public enum PrivacyLevel: String, CaseIterable, Sendable, Codable {
    /// Ids, project folder name, profile label, states, numbers. Default.
    case metadata
    /// Metadata plus the session title. Never the prompt text, even when the title is missing.
    case titles
}

/// Type filters such as `session.*`, `quota.threshold_crossed` or `*`.
public enum EventPattern {
    public static func matches(_ type: String, _ pattern: String) -> Bool {
        let p = pattern.trimmingCharacters(in: .whitespaces)
        if p == "*" { return true }
        if p.hasSuffix(".*") { return type.hasPrefix(String(p.dropLast(1))) }
        return type == p
    }

    /// Empty filter: every type.
    public static func matches(_ type: String, any patterns: [String]) -> Bool {
        patterns.isEmpty || patterns.contains { matches(type, $0) }
    }

    /// A pattern is valid when it is `*`, a known type, or a known prefix followed by `.*`.
    public static func isValid(_ pattern: String) -> Bool {
        if pattern == "*" { return true }
        let types = AppEventType.allCases.map(\.rawValue)
        if pattern.hasSuffix(".*") {
            let prefix = String(pattern.dropLast(1))
            return types.contains { $0.hasPrefix(prefix) }
        }
        return types.contains(pattern)
    }
}
