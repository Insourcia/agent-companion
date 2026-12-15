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
}
