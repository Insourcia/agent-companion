import AgtCore
import Foundation

/// One live session as the daemon sees it at a refresh.
public struct SessionObservation: Sendable, Equatable {
    public var sessionID: String
    /// Raw status from Claude Code's registry: `busy`, `idle`, `waiting`, or nil.
    public var status: String?
    /// What a waiting session waits for (`permission prompt`, `input needed`…), raw.
    public var waitingFor: String?
    /// Start of the current status (ms), when known: identifies one wait among several.
    public var statusSince: Int64?
    /// Last path component of the working directory.
    public var project: String?
    public var profile: String?
    /// Session title, used at the `titles` privacy level only.
    public var title: String?

    public init(sessionID: String, status: String?, waitingFor: String? = nil, statusSince: Int64? = nil,
                project: String? = nil, profile: String? = nil, title: String? = nil) {
        self.sessionID = sessionID; self.status = status; self.waitingFor = waitingFor; self.statusSince = statusSince
        self.project = project; self.profile = profile; self.title = title
    }

    /// Public state name: `working`, `idle`, `waiting`, `unknown`.
    public var state: String { SessionStateTracker.publicState(status) }
}

/// Turns successive snapshots of live sessions into events. Pure: no clock, no database.
///
/// - The first snapshot is a baseline and emits nothing, so a daemon restart does not replay every session.
/// - `session.state_changed` fires on every change of public state, with `from` and `to`.
/// - `session.waiting_input` fires once per wait: when a session enters `waiting`, or when, still waiting, it
///   starts waiting for something else. The same wait seen again on the next refresh fires nothing.
/// - `session.ended` fires when a session leaves the live list. `endReason` tells whether it was put to sleep.
public struct SessionStateTracker: Sendable {
    var previous: [String: SessionObservation] = [:]
    var hasBaseline = false

    public init() {}

    public static func publicState(_ raw: String?) -> String {
        switch raw {
        case "busy": "working"
        case "idle": "idle"
        case "waiting": "waiting"
        default: "unknown"
        }
    }

    /// `permission prompt` → `permission_prompt`. Anything outside `[a-z0-9_]` is dropped.
    public static func waitKind(_ raw: String?) -> String {
        // "bus reply:<author>": the author is not part of the kind.
        let s = (raw ?? "input needed").split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased()
            .replacingOccurrences(of: " ", with: "_") ?? ""
        let clean = String(s.unicodeScalars.filter { CharacterSet.lowercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0) || $0 == "_" }
            .map(Character.init))
        return clean.isEmpty ? "other" : clean
    }

    static func base(_ o: SessionObservation) -> [String: JSONValue] {
        var d: [String: JSONValue] = ["session_id": .string(o.sessionID)]
        if let p = o.project { d["project"] = .string(p) }
        if let p = o.profile { d["profile"] = .string(p) }
        return d
    }

    static func titles(_ o: SessionObservation) -> [String: JSONValue] {
        guard let t = o.title, !t.isEmpty else { return [:] }
        return ["title": .string(t)]
    }

    /// Events for this snapshot. `endReason(id)` is asked for each session that left: `slept` or `exited`.
    public mutating func update(_ sessions: [SessionObservation], now: Date = Date(),
                                endReason: (String) -> String = { _ in "exited" }) -> [AppEvent] {
        var current: [String: SessionObservation] = [:]
        for s in sessions { current[s.sessionID] = s }
        defer { previous = current }
        guard hasBaseline else {
            hasBaseline = true
            return []
        }
        var out: [AppEvent] = []
        for s in sessions.sorted(by: { $0.sessionID < $1.sessionID }) {
            let before = previous[s.sessionID]
            if before == nil {
                var d = Self.base(s); d["state"] = .string(s.state)
                out.append(AppEvent(.sessionStarted, data: d, titleData: Self.titles(s), occurredAt: now))
            } else if let b = before, b.state != s.state {
                var d = Self.base(s); d["from"] = .string(b.state); d["to"] = .string(s.state)
                out.append(AppEvent(.sessionStateChanged, data: d, titleData: Self.titles(s), occurredAt: now))
            }
            // A new `statusSince` with the same kind while still waiting is the same wait re-stamped by a hook
            // (Claude Code repeats its idle notification): only a change of kind, or a wait that follows another
            // state, counts as a new wait.
            let sameWait = before?.status == "waiting" && Self.waitKind(before?.waitingFor) == Self.waitKind(s.waitingFor)
            if s.status == "waiting", !sameWait {
                var d = Self.base(s); d["waiting_for"] = .string(Self.waitKind(s.waitingFor))
                if let since = s.statusSince { d["since"] = .string(AppEvent.timestamp(ms: since)) }
                out.append(AppEvent(.sessionWaitingInput, data: d, titleData: Self.titles(s), occurredAt: now))
            }
        }
        for (id, b) in previous.sorted(by: { $0.key < $1.key }) where current[id] == nil {
            var d = Self.base(b); d["last_state"] = .string(b.state); d["reason"] = .string(endReason(id))
            out.append(AppEvent(.sessionEnded, data: d, titleData: Self.titles(b), occurredAt: now))
        }
        return out
    }
}

/// One quota window reading.
public struct QuotaObservation: Sendable, Equatable {
    public var profileID: Int64
    /// Claude account of the profile (`profiles.account_uuid`), when known. Profiles of one account share their
    /// quotas: events are kept per account, so two profiles of one account give one event.
    public var account: String?
    /// Internal window name: `five_hour`, `seven_day`, `seven_day:<scope>`.
    public var window: String
    public var utilization: Double
    public var resetsAt: Int64?

    public init(profileID: Int64, account: String?, window: String, utilization: Double, resetsAt: Int64?) {
        self.profileID = profileID; self.account = account; self.window = window; self.utilization = utilization; self.resetsAt = resetsAt
    }

    /// Same identity as the quota recovery notices: the account, or the profile when its account is unknown.
    var owner: String { account.map { "a:\($0)" } ?? "p:\(profileID)" }
}

/// Quota crossings and resets, from successive readings. Pure.
///
/// - State is kept per account: a reading from a second profile of the same account is the same window, so it
///   fires nothing again.
/// - The first reading of a window is a baseline: a restart does not report thresholds crossed earlier.
/// - Within one cycle (identified by its reset time, rounded to the hour), each threshold fires at most once,
///   and a reading that jumps over several fires only the highest one.
/// - `quota.reset` fires when a window's reset time moves to a later cycle. The new cycle then starts from zero:
///   a reading already above a threshold right after the reset reports it.
public struct QuotaThresholdTracker: Sendable {
    public static let defaultThresholds: [Double] = [50, 75, 90, 100]

    public var thresholds: [Double]
    var last: [String: (cycle: Int64, resetsAt: Int64?, utilization: Double)] = [:]
    var sent = Set<String>()

    public init(thresholds: [Double] = defaultThresholds) { self.thresholds = thresholds }

    /// Same rounding as the app's quota alerts: a reset time that drifts by a few minutes stays one cycle.
    static func cycle(_ resetsAt: Int64?) -> Int64 { resetsAt.map { ($0 + 1_800_000) / 3_600_000 } ?? 0 }

    /// `five_hour` → `5h`, `seven_day` → `weekly`, `seven_day:opus` → `weekly:opus`.
    public static func publicWindow(_ w: String) -> String {
        if w == "five_hour" { return "5h" }
        if w == "seven_day" { return "weekly" }
        if w.hasPrefix("seven_day:") { return "weekly:" + w.dropFirst("seven_day:".count) }
        return w
    }

    static func base(_ o: QuotaObservation) -> [String: JSONValue] {
        var d: [String: JSONValue] = ["window": .string(publicWindow(o.window)), "percent": .double((o.utilization * 10).rounded() / 10)]
        // The account, shared by its profiles. A profile whose account is not read yet stands for itself.
        if let a = o.account { d["account_id"] = .string(a) } else { d["profile_id"] = .int(o.profileID) }
        if let r = o.resetsAt { d["resets_at"] = .string(AppEvent.timestamp(ms: r)) }
        return d
    }

    public mutating func update(_ readings: [QuotaObservation], now: Date = Date()) -> [AppEvent] {
        var out: [AppEvent] = []
        let ts = thresholds.sorted()
        for o in readings {
            let key = "\(o.owner)|\(o.window)"
            let c = Self.cycle(o.resetsAt)
            guard let prev = last[key] else {
                last[key] = (c, o.resetsAt, o.utilization)
                // Baseline: thresholds already reached in this cycle are considered sent.
                for t in ts where o.utilization >= t { sent.insert("\(key)|\(c)|\(Int(t))") }
                continue
            }
            // A late reading from another profile of the account, still on the previous cycle: stale, ignored.
            if o.resetsAt != nil, prev.resetsAt != nil, c < prev.cycle { continue }
            var from = prev.utilization
            if c != prev.cycle, let r = o.resetsAt, let pr = prev.resetsAt, r > pr {
                var d = Self.base(o)
                d["previous_resets_at"] = .string(AppEvent.timestamp(ms: pr))
                out.append(AppEvent(.quotaReset, data: d, occurredAt: now))
                sent = sent.filter { !$0.hasPrefix("\(key)|\(prev.cycle)|") }
                from = 0
            }
            last[key] = (c, o.resetsAt, o.utilization)
            if let t = ts.filter({ o.utilization >= $0 && from < $0 }).max(), !sent.contains("\(key)|\(c)|\(Int(t))") {
                for lower in ts where lower <= t { sent.insert("\(key)|\(c)|\(Int(lower))") }
                var d = Self.base(o)
                d["threshold"] = .int(Int64(t))
                out.append(AppEvent(.quotaThresholdCrossed, data: d, occurredAt: now))
            }
        }
        return out
    }
}
