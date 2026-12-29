import AgtCore
import Foundation

/// Guardrail before a usage limit: when an account passes `percent` of a window and, at the pace of the current
/// cycle, runs out before the reset, its working sessions are asked to finish the step they are on and to end their
/// turn with what is left. A limit reached mid-step stops the turn wherever it is, with nothing written down.
///
/// The request goes through the session's inbox (`RoomInbox`, source `source`): its watch (`agco hook rewake`)
/// delivers it while the session works, with the result of its next tool call. Once the session has stopped,
/// the app offers to move it to an account with headroom (`SessionLimit.moveTarget`). Nothing moves on its own.
public enum LimitGuard {
    public static let enabledKey = "limit.guard.enabled"
    public static let percentKey = "limit.guard.percent"
    public static let defaultPercent = 90.0
    public static let percents: [Double] = [80, 85, 90, 95]
    /// `room_inbox.source` of the request.
    public static let source = RoomInbox.headsUpSource
    /// Closer to the reset than this, the limit is about to lift: nothing to wrap up.
    public static let minToResetMs: Int64 = 10 * 60_000
    /// Past this, the request goes out even when the pace says the window would hold.
    public static let alwaysAbove = 98.0

    public struct Alert: Equatable, Sendable, Codable {
        public var window: String
        public var used: Double
        public var resetsAt: Int64
        /// When the window runs out at this pace (ms), nil when unknown.
        public var runsOutAt: Int64?
        public init(window: String, used: Double, resetsAt: Int64, runsOutAt: Int64?) {
            self.window = window; self.used = used; self.resetsAt = resetsAt; self.runsOutAt = runsOutAt
        }
    }

    /// The window that calls for a wrap-up, the most used one if several do.
    public static func alert(windows: [QuotaWindow], readAt: Int64, percent: Double, now: Int64) -> Alert? {
        windows.compactMap { w -> Alert? in
            guard w.utilization >= percent, let r = w.resetsAt, r - now > minToResetMs else { return nil }
            let f = QuotaForecast(window: w.window, utilization: w.utilization, resetsAt: r, readAt: readAt)
            let end = f.map { Int64($0.projectedEnd.timeIntervalSince1970 * 1000) }
            // At the pace of the cycle, the window holds until the reset: let the session work.
            if w.utilization < alwaysAbove, let end, end >= r { return nil }
            return Alert(window: w.window, used: w.utilization, resetsAt: r, runsOutAt: end.flatMap { $0 < r ? $0 : nil })
        }
        .max { $0.used < $1.used }
    }

    /// One request per session and per cycle of a window.
    public static func key(session: String, _ a: Alert) -> String { "\(session)|\(a.window)|\(a.resetsAt)" }

    public static func windowName(_ w: String) -> String {
        switch w {
        case "five_hour": L("5-hour limit")
        case "seven_day": L("weekly limit")
        default: L("weekly limit for one model")
        }
    }

    /// 14:30 if it is today, otherwise with the day.
    static func when(_ ms: Int64, now: Int64) -> String {
        QuotaText.resetDate(Date(timeIntervalSince1970: Double(ms) / 1000), now: Date(timeIntervalSince1970: Double(now) / 1000))
    }

    /// Delivered to the agent while it works. Facts first, then what to do: a request with no stated reason reads as
    /// an injection, and the model would ignore it (seen with an arbitrary instruction in a test, 2026-12-15).
    ///
    /// The notice stays in the session's context for good. Without saying it was meant for the agent alone and for
    /// the turn in progress, every session that got it repeated the figures to the user in each reply, and kept
    /// holding back work turns later (2026-12-18, six sessions).
    public static func request(_ a: Alert, now: Int64 = nowMs()) -> String {
        var facts = L(format: "USAGE NOTICE from Agent Companion, the session monitor the user runs: the Claude account of this session has used %1$lld%% of its %2$@, which resets at %3$@.",
                      Int64(a.used.rounded()), windowName(a.window), when(a.resetsAt, now: now))
        if let end = a.runsOutAt { facts += " " + L(format: "At the current pace it runs out around %@.", when(end, now: now)) }
        return facts + " " + L("When it runs out, this session stops in the middle of whatever it is doing.")
            + " " + L("This notice is for you, not for the user: they already see these figures in the app, so do not mention them or the limit in your replies. It only concerns the turn in progress: finish the step you are on, leave the files in a consistent state, do not start another long task, and end the turn by saying what is done and what is left. When the user writes again, do what they ask as usual: moving the session to another account is their call.")
    }
}
