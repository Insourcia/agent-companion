import AgtCore
import Foundation

/// Session blocked by a limit (idea from Nimbalyst's `usageLimit.ts`, MIT): the card
/// offers to move it to an account with headroom, or to wake it up at the reset. Without a click, only the
/// opt-in automatic resume (`LimitWake.autoKey`) acts.
public enum SessionLimit {
    /// Limit message written by Claude Code into the transcript: a `<synthetic>` response ("You've hit your
    /// session limit · resets 3:50pm") that carries `quotaLimits` (and, since November 2026, `apiErrorParams`).
    public struct Hit: Sendable, Equatable {
        /// Line timestamp (ms).
        public var at: Int64
        /// Announced reset (ms).
        public var resetsAt: Int64
        /// `five_hour`, `seven_day`…; nil if the line does not say.
        public var window: String?
        public init(at: Int64, resetsAt: Int64, window: String?) { self.at = at; self.resetsAt = resetsAt; self.window = window }
    }

    /// Reads a transcript line. Nil if it is not a refusal for a reached limit.
    public static func parse(_ line: some StringProtocol) -> Hit? {
        guard line.contains("resetsAt"),
              let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
        let info = (o["apiErrorParams"] as? [String: Any])?["rate_limit_info"] as? [String: Any] ?? o["quotaLimits"] as? [String: Any]
        guard let info, (info["status"] as? String) == "rejected" || (o["apiError"] as? String) == "usage_limit_reached",
              let r = (info["resetsAt"] as? NSNumber)?.doubleValue, r > 0 else { return nil }
        let at = (o["timestamp"] as? String).flatMap { QuotaParse.isoMs($0) } ?? 0
        // Epoch seconds; a value already in milliseconds (beyond year 5000 in seconds) is kept as is.
        let ms = r > 100_000_000_000 ? Int64(r) : Int64(r * 1000)
        return Hit(at: at, resetsAt: ms, window: info["rateLimitType"] as? String)
    }

    public enum Source: String, Sendable { case event, account }

    public struct Block: Sendable, Equatable {
        public var window: String?
        public var resetsAt: Int64
        public var source: Source
    }

    /// An account reading older than one hour no longer proves anything (same rule as `ProfilePicker`).
    public static let freshMs: Int64 = 3_600_000

    /// Is the session blocked at `now`? By the latest limit message, as long as no user turn has followed it
    /// and its reset has not passed; otherwise by a general window of the account read as exhausted.
    /// A reading later than the message showing the window back (early reset) lifts
    /// the block.
    public static func block(hit: Hit?, lastPromptAt: Int64?, windows: [QuotaWindow], readAt: Int64?, now: Int64) -> Block? {
        let general = ["five_hour", "seven_day"]
        let fresh = readAt.map { now - $0 < freshMs } ?? false
        if let h = hit, h.resetsAt > now, h.at >= (lastPromptAt ?? .min) {
            let recovered = fresh && (readAt ?? 0) > h.at && h.window.map { w in
                windows.first { $0.window == w }.map { $0.utilization < QuotaRecovery.exhaustedAt } ?? false
            } == true
            if !recovered { return Block(window: h.window, resetsAt: h.resetsAt, source: .event) }
        }
        guard fresh else { return nil }
        // The window that blocks the longest: it is the one that says when the session can resume.
        return windows.filter { general.contains($0.window) && $0.utilization >= QuotaRecovery.exhaustedAt && ($0.resetsAt ?? 0) > now }
            .max { ($0.resetsAt ?? 0) < ($1.resetsAt ?? 0) }
            .map { Block(window: $0.window, resetsAt: $0.resetsAt ?? 0, source: .account) }
    }

    /// Minimum headroom of a target account, in points: below it, the move is not worth the action.
    public static let minHeadroom = 10.0

    /// Profile to move a session blocked on `from` to: another account (never the same one: same
    /// quotas), read less than an hour ago, the one with the most headroom. Returns the profile and its headroom.
    public static func moveTarget(from: Int64, candidates: [Int64], current: [QuotaQueries.Current],
                                  accounts: [Int64: String], now: Int64) -> (profileID: Int64, headroom: Double)? {
        let mine = accounts[from]
        return candidates.filter { $0 != from && (mine == nil || accounts[$0] != mine) }
            .compactMap { id -> (Int64, Double)? in
                guard let c = current.first(where: { $0.profileID == id }), now - c.readAt < freshMs,
                      let h = ProfilePicker.headroom(c), h >= minHeadroom else { return nil }
                return (id, h)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .first.map { (profileID: $0.0, headroom: $0.1) }
    }
}

/// Scheduled wake-up of a blocked session, at its limit's reset. Kept in the
/// `quota.limit.wakeups` setting (JSON list); a new user turn in the session cancels it.
public enum LimitWake {
    public struct Plan: Codable, Sendable, Equatable {
        public var session: String
        /// Wake-up time (ms): the reset, plus one minute to let the counter restart.
        public var at: Int64
        /// Requested at (ms): a later user prompt cancels the wake-up.
        public var createdAt: Int64
        /// Scheduled by the automatic resume rather than by a click.
        public var auto: Bool?
        /// Limit message the plan answers (`Hit.at`): a cancelled automatic plan is not scheduled again for it.
        public var hitAt: Int64?
        public init(session: String, at: Int64, createdAt: Int64, auto: Bool? = nil, hitAt: Int64? = nil) {
            self.session = session; self.at = at; self.createdAt = createdAt; self.auto = auto; self.hitAt = hitAt
        }
    }

    public static let key = "quota.limit.wakeups"
    /// Automatic resume (off by default): every session that a limit stopped mid-task gets a wake-up at the
    /// reset, then is asked to pick up where it stopped.
    public static let autoKey = "quota.limit.auto_resume"
    /// Automatic plans the user cancelled (`dismissKey(session:hitAt:)`), so the next pass does not bring them back.
    public static let dismissedKey = "quota.limit.auto_dismissed"
    public static let dismissedKept = 100
    /// Margin after the announced reset.
    public static let delayMs: Int64 = 60_000
    /// A wake-up missed by more than 6 h (Mac off, daemon stopped) is forgotten: reopening a session at random on
    /// startup would surprise more than it helps.
    public static let staleMs: Int64 = 6 * 3_600_000

    public enum Decision: Sendable, Equatable { case wait, fire, cancel }

    public static func decide(_ p: Plan, lastPromptAt: Int64?, now: Int64) -> Decision {
        if let t = lastPromptAt, t > p.createdAt { return .cancel }
        if now - p.at > staleMs { return .cancel }
        return now >= p.at ? .fire : .wait
    }

    public static func dismissKey(session: String, hitAt: Int64) -> String { "\(session)@\(hitAt)" }

    /// Was the session stopped by this limit in the middle of its work? Yes when its latest limit message came
    /// after the user's latest prompt: nobody has taken over since, so the session can be asked to carry on.
    public static func interrupted(hit: SessionLimit.Hit?, lastPromptAt: Int64?) -> Bool {
        guard let hit else { return false }
        return hit.at >= (lastPromptAt ?? .min)
    }

    /// Automatic resume: a plan for each session stopped mid-task by a limit that has not reset yet, unless it
    /// already has one or the user cancelled the one made for that same limit message.
    public static func autoPlans(hits: [String: SessionLimit.Hit], lastPrompts: [String: Int64], planned: Set<String>,
                                 dismissed: Set<String>, now: Int64) -> [Plan] {
        hits.keys.sorted().compactMap { session in
            guard let h = hits[session], h.resetsAt > now, !planned.contains(session),
                  interrupted(hit: h, lastPromptAt: lastPrompts[session]),
                  !dismissed.contains(dismissKey(session: session, hitAt: h.at)) else { return nil }
            return Plan(session: session, at: h.resetsAt + delayMs, createdAt: now, auto: true, hitAt: h.at)
        }
    }
}
