import Foundation
import GRDB

/// State of a session's prompt cache, read from its last main-thread reply.
///
/// Claude Code caches the conversation prefix for 5 minutes or 1 hour; each request that reads it starts the
/// lifetime again. The lifetime shows in the transcript: `cache_creation.ephemeral_1h_input_tokens` is stored
/// as `messages.cache_write_1h`. A message that only reads the cache does not say which lifetime applies, so
/// the last message that wrote to it decides.
///
/// Claude Code's idle compaction (`idleCompaction` in settings.json, on by default) ends that lifetime earlier for a
/// large conversation: an idle session whose context is above 200,000 tokens is compacted 54 minutes after its last
/// request, 6 minutes before its 1-hour cache expires. Measured on 176 idle compactions between 31/10 and 20/12/2026
/// (Claude Code 2.1.34x–2.1.353): all started 3,240 s after the last main-thread request, none below 200,000 tokens.
/// The compaction replaces the conversation with a summary: the cached prefix no longer serves any message.
public struct PromptCache: Equatable, Sendable {
    /// When the last request that read or wrote the cache was sent.
    public var lastAt: Date
    /// 300 or 3600 seconds.
    public var ttl: TimeInterval
    /// Prompt size of that reply: what the next message reads from the cache, or writes again if it expired.
    public var contextTokens: Int64
    public var model: String
    /// When Claude Code compacts the conversation if the session is still idle by then. `nil` when it will not:
    /// context too small, setting off, session waiting for an answer or not running.
    public var compactsAt: Date? = nil

    public var expiresAt: Date { lastAt.addingTimeInterval(ttl) }
    /// When a message stops reading this context from the cache: the compaction when one is coming, otherwise
    /// expiry. Every countdown counts down to it.
    public var deadline: Date { compactsAt.map { min($0, expiresAt) } ?? expiresAt }
    public func isWarm(at now: Date = Date()) -> Bool { now < deadline }
    public func remaining(at now: Date = Date()) -> TimeInterval { max(0, deadline.timeIntervalSince(now)) }
    public var isLong: Bool { ttl >= 3600 }
    /// The deadline is a compaction rather than the end of the cache.
    public var endsInCompaction: Bool { compactsAt.map { $0 < expiresAt } ?? false }

    /// Lifetime of the cache written by a reply: 1 hour as soon as part of the write is at 1 hour.
    static func ttl(cacheWrite1h: Int64) -> TimeInterval { cacheWrite1h > 0 ? 3600 : 300 }

    /// Context above which an idle session is compacted (`compactMetadata.preTokens`: the last prompt plus its
    /// reply), and how long after the last request.
    static let idleCompactionTokens: Int64 = 200_000
    static let idleCompactionDelay: TimeInterval = 3240

    /// `nil` when the session has no reply with a cache breakdown (older transcripts, other agents), or when it was
    /// compacted since: the next message sends the summary, there is no cached context left to save.
    public static func load(_ db: Database, sessionID: String) throws -> PromptCache? {
        guard let last = try Row.fetchOne(db, sql: """
            SELECT ts, tokens_in, tokens_out, model FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND tokens_in IS NOT NULL AND cache_read IS NOT NULL
              AND model IS NOT NULL AND model NOT LIKE '<%'
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID]),
            let ts: Int64 = last["ts"], let tokens: Int64 = last["tokens_in"], let model: String = last["model"]
        else { return nil }
        let compacted = try Int64.fetchOne(db, sql: """
            SELECT 1 FROM messages
            WHERE session_id = ? AND ts > ? AND subagent_id IS NULL AND type = 'system' AND role = 'compact_boundary'
            LIMIT 1
            """, arguments: [sessionID, ts]) != nil
        if compacted { return nil }
        // The request left right after the line it answers (a prompt or a tool result), whereas the reply's first
        // line is written once its first block is complete. Measured against the `api-request` lines of 64,558
        // requests: 0.06 s early in the median instead of 3.3 s late, 33 s late for 1 % of them. Ten minutes at most,
        // for a request that waited on something else.
        let sent = try Int64.fetchOne(db, sql: """
            SELECT max(ts) FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND type = 'user' AND ts <= ? AND ts >= ?
            """, arguments: [sessionID, ts, ts - 600_000]) ?? ts
        let w1h = try Int64.fetchOne(db, sql: """
            SELECT cache_write_1h FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND coalesce(cache_write, 0) > 0
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID]) ?? 0
        var cache = PromptCache(lastAt: Date(timeIntervalSince1970: Double(sent) / 1000), ttl: ttl(cacheWrite1h: w1h),
                                contextTokens: tokens, model: model)
        // Only a running process compacts, and only once its turn is over: not while it waits for an answer.
        let live = try Row.fetchOne(db, sql: """
            SELECT lp.status, p.config_dir FROM live_processes lp LEFT JOIN profiles p ON p.id = lp.profile_id
            WHERE lp.session_id = ? ORDER BY lp.seen_at DESC LIMIT 1
            """, arguments: [sessionID])
        if let live, (live["status"] as String?) != "waiting", cache.isLong,
           tokens + ((last["tokens_out"] as Int64?) ?? 0) > idleCompactionTokens,
           IdleCompactionSetting.isOn(configDir: live["config_dir"]) {
            cache.compactsAt = cache.lastAt.addingTimeInterval(idleCompactionDelay)
        }
        return cache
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

/// `idleCompaction` in a profile's settings.json: on unless set to false, the default Claude Code's own notice
/// implies (« turn off with "idleCompaction": false »). Read again when the file changes.
enum IdleCompactionSetting {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: (modified: Date, on: Bool)] = [:]

    static func isOn(configDir: String?) -> Bool {
        guard let configDir else { return true }
        let path = (configDir as NSString).appendingPathComponent("settings.json")
        let modified = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
        lock.lock(); defer { lock.unlock() }
        if let k = known[path], k.modified == modified { return k.on }
        var on = true
        if let data = FileManager.default.contents(atPath: path),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let v = o["idleCompaction"] as? Bool {
            on = v
        }
        known[path] = (modified, on)
        return on
    }
}

/// Which session's prompt cache the menu bar counts down, and when to look again. The session list shows a
/// countdown for the same sessions, so the two never disagree.
public enum PromptCacheWatch {
    /// A message from the user would still read this session's cache: it is open and not working. That covers a
    /// session waiting for a permission or an answer and one that has finished its turn, by far the most common
    /// case. A working session refreshes its cache on its own at its next call, or cannot be helped while a long
    /// tool runs; Claude Code also reports a session as working while it compacts it.
    public static func watched(_ s: SessionSummary) -> Bool { s.state.isLive && (s.liveStatus != "busy" || s.isWaiting) }

    /// Among watched sessions whose cache is in its last stretch, the one whose deadline comes first.
    public static func current(_ sessions: [SessionSummary], caches: [String: PromptCache], at now: Date) -> (session: SessionSummary, cache: PromptCache)? {
        var best: (session: SessionSummary, cache: PromptCache)?
        for s in sessions where watched(s) {
            guard let c = caches[s.id], c.inCountdown(at: now) else { continue }
            if best == nil || c.deadline < best!.cache.deadline { best = (s, c) }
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
            .map { $0.deadline.addingTimeInterval(-$0.countdownWindow) }.min()
    }
}

/// Cache countdowns the user dismissed, shared by the app (menu bar, lists) and the iTerm toolbelt. Each entry is keyed
/// to the request that warmed the cache: the next request starts a new cache, and its countdown shows again.
/// Display only: hibernation still reads every cache.
public enum CacheDismissals {
    static let key = "prompt_cache.dismissed"

    public static func read(_ db: Database) throws -> [String: Int64] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]),
              let d = try? JSONDecoder().decode([String: Int64].self, from: Data(s.utf8)) else { return [:] }
        return d
    }

    static func stamp(_ c: PromptCache) -> Int64 { Int64((c.lastAt.timeIntervalSince1970 * 1000).rounded()) }

    /// Records the dismissal of the session's current cache, and drops entries whose cache has since been replaced.
    @discardableResult
    public static func dismiss(_ db: Database, sessionID: String) throws -> Bool {
        guard let c = try PromptCache.load(db, sessionID: sessionID) else { return false }
        var all = try read(db)
        all[sessionID] = stamp(c)
        let current = try PromptCache.load(db, sessionIDs: Array(all.keys))
        all = all.filter { id, at in current[id].map(stamp) == at }
        let json = String(data: try JSONEncoder().encode(all), encoding: .utf8) ?? "{}"
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key, json])
        return true
    }

    /// The caches whose countdown is still shown.
    public static func visible(_ caches: [String: PromptCache], dismissed: [String: Int64]) -> [String: PromptCache] {
        caches.filter { dismissed[$0.key] != stamp($0.value) }
    }

    public static func loadVisible(_ db: Database, sessionIDs: [String]) throws -> [String: PromptCache] {
        visible(try PromptCache.load(db, sessionIDs: sessionIDs), dismissed: (try? read(db)) ?? [:])
    }
}
