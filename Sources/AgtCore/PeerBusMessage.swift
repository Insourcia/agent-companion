import Foundation

/// A bus message as the node carries it between members of a peer-to-peer team (item of kind `message`): the
/// sealed content of `SpaceChannel.sealMessage` and its subject, which says whether it is for the team
/// (`msg.equipe`, team key) or for some Macs (`msg.direct`, enveloped for each of them).
public struct PeerBusMessage: Codable, Sendable, Equatable {
    public static let kind = "message"
    public var v = 1
    public var subject: String
    public var sealed: String

    public init(subject: String, sealed: Data) { self.subject = subject; self.sealed = String(decoding: sealed, as: UTF8.self) }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> PeerBusMessage? {
        guard let m = try? JSONDecoder().decode(PeerBusMessage.self, from: data), m.v == 1,
              m.subject == SpaceChannel.teamSubject || m.subject == SpaceChannel.directSubject else { return nil }
        return m
    }
}

/// Replay guard for a peer-to-peer team. There is no stream to timestamp messages: a message can arrive days after it
/// was signed (send queue). It passes if its identifier is new and its signed time is neither in the future (beyond
/// the clock skew) nor older than the longest a queue keeps it. A member who sends again an old message of someone
/// else's is refused: its identifier is known, or its time is too old.
public struct PeerReplayGuard: Codable, Equatable, Sendable {
    public static let skewMs: Int64 = 10 * 60_000
    /// Longest a node keeps an item in its queue (60 days, `teambus.maxTTL`), plus a margin.
    public static let maxAgeMs: Int64 = 62 * 86_400_000

    /// Identifier → signed time, for messages still within `maxAgeMs`.
    public private(set) var seen: [String: Int64] = [:]

    public init() {}

    /// nil if the message is accepted (and remembered), otherwise why it is refused.
    public mutating func refusal(id: String, sentAt t: Int64, now: Int64 = nowMs()) -> String? {
        if seen[id] != nil { return L("already received") }
        if t > now + Self.skewMs { return L("signed in the future") }
        if t < now - Self.maxAgeMs { return L("signed too long ago") }
        seen[id] = t
        seen = seen.filter { $0.value >= now - Self.maxAgeMs }
        return nil
    }
}
