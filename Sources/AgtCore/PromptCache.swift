import Foundation
import GRDB

/// State of a session's prompt cache, read from its last main-thread reply.
///
/// Claude Code caches the conversation prefix for 5 minutes or 1 hour; each reply that reads it starts the
/// lifetime again. The lifetime shows in the transcript: `cache_creation.ephemeral_1h_input_tokens` is stored
/// as `messages.cache_write_1h`. A message that only reads the cache does not say which lifetime applies, so
/// the last message that wrote to it decides.
public struct PromptCache: Equatable, Sendable {
    /// Time of the last reply that read or wrote the cache.
    public var lastAt: Date
    /// 300 or 3600 seconds.
    public var ttl: TimeInterval
    /// Prompt size of that reply: what the next message reads from the cache, or writes again if it expired.
    public var contextTokens: Int64
    public var model: String

    public var expiresAt: Date { lastAt.addingTimeInterval(ttl) }
    public func isWarm(at now: Date = Date()) -> Bool { now < expiresAt }
    public func remaining(at now: Date = Date()) -> TimeInterval { max(0, expiresAt.timeIntervalSince(now)) }
    public var isLong: Bool { ttl >= 3600 }

    /// Lifetime of the cache written by a reply: 1 hour as soon as part of the write is at 1 hour.
    static func ttl(cacheWrite1h: Int64) -> TimeInterval { cacheWrite1h > 0 ? 3600 : 300 }

    /// `nil` when the session has no reply with a cache breakdown (older transcripts, other agents).
    public static func load(_ db: Database, sessionID: String) throws -> PromptCache? {
        guard let last = try Row.fetchOne(db, sql: """
            SELECT ts, tokens_in, model FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND tokens_in IS NOT NULL AND cache_read IS NOT NULL
              AND model IS NOT NULL AND model NOT LIKE '<%'
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID]),
            let ts: Int64 = last["ts"], let tokens: Int64 = last["tokens_in"], let model: String = last["model"]
        else { return nil }
        let w1h = try Int64.fetchOne(db, sql: """
            SELECT cache_write_1h FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND coalesce(cache_write, 0) > 0
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID]) ?? 0
        return PromptCache(lastAt: Date(timeIntervalSince1970: Double(ts) / 1000), ttl: ttl(cacheWrite1h: w1h),
                           contextTokens: tokens, model: model)
    }

    /// The same for several sessions in one read (hibernation pass, session list).
    public static func load(_ db: Database, sessionIDs: [String]) throws -> [String: PromptCache] {
        var out: [String: PromptCache] = [:]
        for id in sessionIDs { if let c = try load(db, sessionID: id) { out[id] = c } }
        return out
    }

    /// The last stretch, when the menu bar counts down: 2 minutes of a 5-minute cache, 10 of a 1-hour one.
    public var countdownWindow: TimeInterval { isLong ? 600 : 120 }
    public func inCountdown(at now: Date) -> Bool { isWarm(at: now) && remaining(at: now) <= countdownWindow }
}

/// Which session's prompt cache the menu bar counts down, and when to look again.
public enum PromptCacheWatch {
    /// A message from the user would still read this session's cache: it is open and not working. That covers a
    /// session waiting for a permission or an answer and one that has finished its turn, by far the most common
    /// case. A working session refreshes its cache on its own at its next call.
    public static func watched(_ s: SessionSummary) -> Bool { s.state.isLive && s.liveStatus != "busy" }

    /// Among watched sessions whose cache is in its last stretch, the one that expires first.
    public static func current(_ sessions: [SessionSummary], caches: [String: PromptCache], at now: Date) -> (session: SessionSummary, cache: PromptCache)? {
        var best: (session: SessionSummary, cache: PromptCache)?
        for s in sessions where watched(s) {
            guard let c = caches[s.id], c.inCountdown(at: now) else { continue }
            if best == nil || c.expiresAt < best!.cache.expiresAt { best = (s, c) }
        }
        return best
    }

    /// When to look again. While a countdown runs: when its shown second changes (m:ss rounded up), so the count
    /// never skips a second. Otherwise: when the next watched cache enters its last stretch, a single wake-up for
    /// the hour a 1-hour cache stays calm. Nil when no watched session has a warm cache.
    public static func nextCheck(_ sessions: [SessionSummary], caches: [String: PromptCache], at now: Date) -> Date? {
        if let (_, c) = current(sessions, caches: caches, at: now) {
            let left = c.remaining(at: now)
            return now.addingTimeInterval(left - (left.rounded(.up) - 1) + 0.01)
        }
        return sessions.lazy.filter(watched).compactMap { caches[$0.id] }.filter { $0.isWarm(at: now) }
            .map { $0.expiresAt.addingTimeInterval(-$0.countdownWindow) }.min()
    }
}
