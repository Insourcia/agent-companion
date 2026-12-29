import AgtCore
import Foundation

/// A window's cycle: its reset rounded to the nearest hour. The endpoint returns the same reset give or take a few
/// hundred milliseconds from one reading to the next, on either side of the exact hour (seen on 24/11:
/// `…:59:59.524` then `…:00:00.253` for the same week); the statusline gives it to the second. The truncated hour
/// therefore changed in the middle of a cycle, and the 80% alert fired twice. Rounded, it only moves with a real
/// change of cycle (windows last 5 h or 7 days).
public enum QuotaCycle {
    public static func id(_ resetsAt: Int64?) -> Int64 { resetsAt.map { ($0 + 1_800_000) / 3_600_000 } ?? 0 }
    /// Former key (truncated hour), read back so as not to repeat an alert already sent before this change.
    static func legacyID(_ resetsAt: Int64?) -> Int64 { resetsAt.map { $0 / 3_600_000 } ?? 0 }
}

/// Merges a profile's two reading sources (idea taken from Happy's `usageLimits.ts`, MIT):
/// - the endpoint returns a complete snapshot: it replaces everything before it;
/// - the statusline only carries the windows Claude Code knows about at that moment: a window missing from a
///   reading keeps its last known value, as long as its cycle is not over;
/// - an endpoint reading less than 15 min old is authoritative on its own: the statusline of an idle session repeats
///   the headers of its last response, sometimes several hours old.
public enum QuotaMerge {
    /// A window as a reading saw it.
    public struct Observation: Sendable, Equatable {
        public var window: QuotaWindow
        public var source: String
        public var readAt: Int64
        public init(_ window: QuotaWindow, source: String, readAt: Int64) {
            self.window = window; self.source = source; self.readAt = readAt
        }
    }

    public static let endpointFreshMs: Int64 = 15 * 60_000

    /// Retained windows (sorted by name), with the time of each one's reading. Nil without any observation.
    public static func merge(_ obs: [Observation], now: Int64) -> (windows: [QuotaWindow], readAt: [String: Int64], source: String, latest: Int64)? {
        guard !obs.isEmpty else { return nil }
        let endpointAt = obs.filter { $0.source == "endpoint" }.map(\.readAt).max()
        let kept: [Observation]
        if let e = endpointAt, now - e < endpointFreshMs {
            kept = obs.filter { $0.source == "endpoint" && $0.readAt == e }
        } else {
            kept = obs.filter { $0.readAt >= (endpointAt ?? .min) }
        }
        var byWindow: [String: Observation] = [:]
        for o in kept where (byWindow[o.window.window]?.readAt ?? .min) < o.readAt
            || (byWindow[o.window.window]?.readAt == o.readAt && o.source == "endpoint") {
            byWindow[o.window.window] = o
        }
        guard let latest = byWindow.values.max(by: { ($0.readAt, $0.source == "endpoint" ? 1 : 0) < ($1.readAt, $1.source == "endpoint" ? 1 : 0) }) else { return nil }
        // A value kept from an older reading only holds until the end of its cycle: past its reset,
        // nothing is known about the window anymore, and yesterday's 100% would mislead.
        let ws = byWindow.values.filter { $0.readAt == latest.readAt || ($0.window.resetsAt.map { $0 > now } ?? true) }
            .sorted { $0.window.window < $1.window.window }
        return (ws.map(\.window), Dictionary(uniqueKeysWithValues: ws.map { ($0.window.window, $0.readAt) }), latest.source, latest.readAt)
    }
}

/// "Account X available again" notification (idea from T3 Code's
/// `UsageLimitRecoveryWorker.ts`): a window read as exhausted whose reset has just passed.
/// Nothing is switched: T3 Code refuses any automatic switch between accounts ("risking TOS bans"), the action
/// stays with the user.
public enum QuotaRecovery {
    /// Threshold for an exhausted window: the endpoint returns 100, the statusline sometimes 99.6.
    public static let exhaustedAt = 99.5
    /// Past this delay after the reset, no more notification: when the daemon starts, cycles that ended
    /// long ago do not fire in a burst.
    public static let lateGraceMs: Int64 = 60 * 60_000

    /// A window cycle in which a reading taken before the reset saw it exhausted.
    public struct Cycle: Sendable, Equatable {
        public var profileID: Int64
        public var window: String
        public var resetsAt: Int64
        public init(profileID: Int64, window: String, resetsAt: Int64) {
            self.profileID = profileID; self.window = window; self.resetsAt = resetsAt
        }
    }

    public struct Event: Sendable, Equatable {
        public var profileID: Int64
        public var window: String
        public var resetsAt: Int64
        /// Keys to record as sent: the account's, once for all its profiles.
        public var keys: [String]
    }

    /// Key of a cycle: per account when known, so that two profiles of the same account yield only one.
    public static func key(_ c: Cycle, account: String?) -> String {
        "\(account.map { "a:\($0)" } ?? "p:\(c.profileID)")|\(c.window)|\(QuotaCycle.id(c.resetsAt))"
    }

    /// Notifications to send at `now`. A reset window does not make the account available if another of
    /// its windows, according to the latest reading, is still exhausted until later: nothing then, and the notification
    /// will come when that one resets. One per account and per call, even if two windows come back together.
    public static func due(cycles: [Cycle], current: [QuotaQueries.Current], accounts: [Int64: String],
                           sent: Set<String>, now: Int64) -> [Event] {
        var out: [Event] = []
        var done = Set<String>()
        for c in cycles.sorted(by: { ($0.resetsAt, $0.profileID, $0.window) < ($1.resetsAt, $1.profileID, $1.window) }) {
            guard c.resetsAt <= now, now - c.resetsAt <= lateGraceMs else { continue }
            let account = accounts[c.profileID]
            let k = key(c, account: account)
            guard !sent.contains(k), !done.contains(k) else { continue }
            let twins = account.map { a in Set(accounts.filter { $0.value == a }.map(\.key)) } ?? [c.profileID]
            // Only general windows block the account: a model-specific limit leaves the others usable.
            let stillBlocked = current.filter { twins.contains($0.profileID) }.flatMap(\.windows).contains {
                $0.window != c.window && ["five_hour", "seven_day"].contains($0.window)
                    && $0.utilization >= exhaustedAt && ($0.resetsAt.map { $0 > now } ?? false)
            }
            if stillBlocked { continue }
            // The account's other windows that came back at the same time are covered by this notification.
            let together = cycles.filter { twins.contains($0.profileID) && $0.resetsAt <= now && now - $0.resetsAt <= lateGraceMs }
                .map { key($0, account: accounts[$0.profileID]) }
            let keys = Array(Set([k] + together)).sorted()
            done.formUnion(keys)
            out.append(Event(profileID: twins.min() ?? c.profileID, window: c.window, resetsAt: c.resetsAt, keys: keys))
        }
        return out
    }

    /// Next reset of an exhausted window, to wake the service on time rather than at the next reading
    /// (up to 5 min later).
    public static func nextReset(cycles: [Cycle], now: Int64) -> Int64? {
        cycles.map(\.resetsAt).filter { $0 > now }.min()
    }
}
