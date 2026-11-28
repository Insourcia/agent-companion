import Foundation

/// Channels a session listens to on top of its repository's scopes (`agco bus tune`), carried over from the old bus's
/// `agent-bus-tune.sh`. A channel is a scope that matches no repository: two sessions tuned to it talk to each other
/// for the time of a topic, the others see nothing. A session tuned to `accueil` is the one that takes in what
/// nobody else expects. It is attention routing, not secrecy: every session of the recipient can read the bus.
///
/// Stored in the daemon's settings (`settingKey`), per session. An entry expires after `ttl` without a change:
/// sessions end without saying so, and a forgotten subscription would keep pulling messages into a closed session.
public struct BusChannels: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var channels: [String]
        public var updated: Int64
    }

    public static let settingKey = "bus.channels"
    public static let ttl: Int64 = 7 * 24 * 3600 * 1000

    public var sessions: [String: Entry] = [:]

    public init() {}

    /// A channel travels as a message scope: letters, digits, `.`, `_`, `-`, 64 characters at most. `all` is the
    /// broadcast, not a channel.
    public static func valid(_ channel: String) -> Bool {
        channel != "all" && channel.range(of: "^[A-Za-z0-9._-]{1,64}$", options: .regularExpression) != nil
    }

    /// Adds `channels` to the session's, keeping their order. Returns the session's channels after the change.
    @discardableResult
    public mutating func tune(session: String, channels: [String], now: Int64) -> [String] {
        prune(now: now)
        var mine = sessions[session]?.channels ?? []
        for c in channels where !mine.contains(c) { mine.append(c) }
        sessions[session] = Entry(channels: mine, updated: now)
        return mine
    }

    public mutating func forget(session: String) {
        sessions[session] = nil
    }

    /// A process's new identifier (`/clear`, compaction, `/resume`) takes over the channels of its previous ones.
    /// Returns true if something moved.
    @discardableResult
    public mutating func move(from olds: [String], to session: String, now: Int64) -> Bool {
        let moved = olds.flatMap { channels(of: $0, now: now) }
        olds.forEach { forget(session: $0) }
        guard !moved.isEmpty else { return false }
        tune(session: session, channels: moved, now: now)
        return true
    }

    public func channels(of session: String, now: Int64) -> [String] {
        guard let e = sessions[session], now - e.updated < Self.ttl else { return [] }
        return e.channels
    }

    public mutating func prune(now: Int64) {
        sessions = sessions.filter { now - $0.value.updated < Self.ttl }
    }

    /// Scopes a session receives: its repository's, plus its channels. A session whose repository declares nothing
    /// but that is tuned to a channel receives that channel and unscoped messages, like on the old bus.
    public static func merge(_ scopes: Set<String>?, _ channels: [String]) -> Set<String>? {
        guard !channels.isEmpty else { return scopes }
        return (scopes ?? []).union(channels)
    }
}
