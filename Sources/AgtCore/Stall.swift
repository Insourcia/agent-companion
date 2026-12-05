import Foundation

/// A session that says it is working while nothing comes out: a hung API stream, a tool waiting on something that
/// never comes. Pure decisions, no clock and no disk: the daemon (`StallMonitor` in `agcod`) feeds them.
public enum StallDetector {
    public static let enabledKey = "notifications.stall.enabled"
    public static let minutesKey = "notifications.stall.minutes"
    public static let defaultMinutes = 15
    public static let minutesRange = 5...60

    /// Threshold read from the setting, clamped to the allowed range.
    public static func minutes(_ setting: Int?) -> Int {
        min(max(setting ?? defaultMinutes, minutesRange.lowerBound), minutesRange.upperBound)
    }

    /// CPU the whole process tree (claude and its descendants) may use per minute and still count as doing nothing:
    /// 3 s per minute, 5 % of one core. Measured on 5 December 2026 (Claude Code 2.1.336, Apple Silicon), sampling
    /// with `ps` every 10 to 15 s: idle sessions used 0.3 to 0.5 s per minute with their MCP servers; a session shown
    /// as working while its tool ran silently (spinner drawn in the terminal, nothing written) about 1.4 s; sessions
    /// streaming an answer 1.5 to 3.6 s, but those write to their transcript. A build or a test run keeps at least
    /// one core busy, 60 s per minute. The cut-off is twice the silent working session, far below a build.
    public static let idleCPUMsPerMinute: Int64 = 3000

    /// Status written by Claude Code in its registry while it works on a turn (`idle`, `waiting` and `shell` are not).
    public static let workingStatus = "busy"

    /// Is the session stuck? It must say it is working; its last output (last write to its transcript, or the moment it
    /// started working if later) must be at least `thresholdMs` old; and its process tree must have used almost no
    /// CPU over the last `thresholdMs`. `cpuMs` is nil while that window has not been observed in full: no verdict.
    public static func isStalled(status: String?, lastOutputAt: Int64?, workingSince: Int64? = nil, cpuMs: Int64?,
                                 now: Int64, thresholdMs: Int64) -> Bool {
        guard status == workingStatus, let last = lastOutput(lastOutputAt, workingSince), let cpuMs else { return false }
        guard now - last >= thresholdMs else { return false }
        return cpuMs <= idleCPUMsPerMinute * max(thresholdMs / 60_000, 1)
    }

    /// Latest of the transcript write and the start of the working status: the time spent idle before the turn
    /// does not count as time without output.
    public static func lastOutput(_ lastWrite: Int64?, _ workingSince: Int64?) -> Int64? {
        switch (lastWrite, workingSince) {
        case let (w?, s?): max(w, s)
        case let (w?, nil): w
        case let (nil, s?): s
        default: nil
        }
    }

    /// "No output for 14 min" (list, detail, menu bar).
    public static func label(since: Int64, now: Int64 = nowMs()) -> String {
        let min = Int64(max(0, now - since) / 60_000)
        if min < 60 { return L(format: "No output for %lld min", min) }
        return L(format: "No output for %lld h", min / 60)
    }

    /// "no output · 14 min": the narrow activity column of the list.
    public static func short(since: Int64, now: Int64 = nowMs()) -> String {
        let min = Int64(max(0, now - since) / 60_000)
        if min < 60 { return L(format: "no output · %lld min", min) }
        return L(format: "no output · %lld h", min / 60)
    }
}

/// One notification per stall episode. An episode is identified by the session's last output: it ends only when the
/// transcript moves again. A session that stops looking stuck (CPU spike, a wait for the user) and looks stuck again
/// with the same last output is still the same episode.
public struct StallEpisodes: Sendable {
    /// Last output of the episode already notified, per session.
    var notified: [String: Int64] = [:]

    public init() {}

    /// True when a notification must go out now for this session.
    public mutating func shouldNotify(session: String, stalled: Bool, lastOutputAt: Int64) -> Bool {
        if let n = notified[session], n != lastOutputAt { notified[session] = nil }
        guard stalled, notified[session] == nil else { return false }
        notified[session] = lastOutputAt
        return true
    }

    /// Forgets sessions that are no longer live.
    public mutating func keep(only sessions: Set<String>) {
        notified = notified.filter { sessions.contains($0.key) }
    }
}

/// CPU used by a session's process tree over a sliding window. Each sample gives, per process of the tree (`pid:start`),
/// its CPU time plus that of the children it has reaped, which only grows. The activity between two samples is the sum
/// of each process's growth (a new process counts in full): a process that exits does not make the total go down,
/// and the compilers of a build, reaped by their parent, still count.
public struct TreeCPUWindow: Sendable {
    struct Sample { var at: Int64; var activity: Int64 }
    var samples: [String: [Sample]] = [:]
    var last: [String: [String: Int64]] = [:]
    /// Longest window ever asked for: older samples are dropped.
    public var keepMs: Int64

    public init(keepMs: Int64 = Int64(StallDetector.minutesRange.upperBound + 2) * 60_000) { self.keepMs = keepMs }

    public mutating func record(session: String, at: Int64, processes: [String: Int64]) {
        let before = last[session]
        var grew: Int64 = 0
        if let before {
            for (k, v) in processes { grew += max(0, v - (before[k] ?? 0)) }
        }
        last[session] = processes
        var list = samples[session] ?? []
        let total = (list.last?.activity ?? 0) + grew
        list.append(Sample(at: at, activity: total))
        if let i = list.firstIndex(where: { $0.at >= at - keepMs }), i > 0 { list.removeFirst(i - 1) }
        samples[session] = list
    }

    /// CPU used over the last `windowMs`, or nil if the samples do not go back that far yet.
    public func used(session: String, windowMs: Int64, now: Int64) -> Int64? {
        guard let list = samples[session], let newest = list.last else { return nil }
        let start = now - windowMs
        guard let base = list.last(where: { $0.at <= start }) else { return nil }
        return newest.activity - base.activity
    }

    /// Drops the history of a session (it stopped working, or ended).
    public mutating func forget(_ session: String) {
        samples[session] = nil
        last[session] = nil
    }

    public var sessions: [String] { Array(samples.keys) }
}
