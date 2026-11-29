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
        /// State of the topic each channel stands for, when the session said it (`agco bus topic`). Absent: in progress.
        public var topics: [String: Topic]?
    }

    /// A topic a session holds through a channel: in progress, or waiting for the user's decision. A finished topic
    /// is released (the channel is dropped), so that it goes back to the ordinary rules.
    public struct Topic: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case active, waiting }
        public var state: State
        /// What it waits for ("promotion !571 waits for the lead's go"): shown to whoever gets a message on the topic.
        public var note: String?
        public var updated: Int64
        public init(state: State, note: String?, updated: Int64) { self.state = state; self.note = note; self.updated = updated }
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

    /// Sets the state of a topic the session holds, tuning it to the channel if it was not. Returns its channels.
    @discardableResult
    public mutating func setTopic(session: String, channel: String, state: Topic.State, note: String?, now: Int64) -> [String] {
        let mine = tune(session: session, channels: [channel], now: now)
        var topics = sessions[session]?.topics ?? [:]
        topics[channel] = Topic(state: state, note: note.flatMap { $0.isEmpty ? nil : $0 }, updated: now)
        sessions[session]?.topics = topics
        return mine
    }

    /// The topic is finished: the session stops listening to its channel.
    @discardableResult
    public mutating func release(session: String, channel: String, now: Int64) -> [String] {
        guard var e = sessions[session] else { return [] }
        e.channels.removeAll { $0 == channel }
        e.topics?[channel] = nil
        e.updated = now
        sessions[session] = e.channels.isEmpty ? nil : e
        return sessions[session]?.channels ?? []
    }

    public func topic(of session: String, channel: String, now: Int64) -> Topic? {
        guard channels(of: session, now: now).contains(channel) else { return nil }
        return sessions[session]?.topics?[channel]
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
