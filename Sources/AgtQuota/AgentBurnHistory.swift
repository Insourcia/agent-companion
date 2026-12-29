import Foundation

/// Agent Burn removal criterion (spec §9, gap 44): for 7 days, the same values as Agent Burn within 1 point,
/// for both profiles. Agent Burn records each reading (roughly one per minute) in
/// `~/Library/Application Support/Agent Burn/quota-readings.csv`; we read it without writing to it and match it
/// against our `quota_readings` table, day by day. The count therefore runs on its own, without reading both at once.
public enum AgentBurnHistory {
    /// An Agent Burn reading for one window. `configDir` is the profile it was reading: the first directory of
    /// its `CLAUDE_CONFIG_DIR` list, the only one it queries.
    public struct Reading: Equatable, Sendable {
        public let at: Int64
        public let configDir: String
        public let window: String
        public let used: Double
        public let resetsAt: Int64?
        public init(at: Int64, configDir: String, window: String, used: Double, resetsAt: Int64?) {
            self.at = at; self.configDir = configDir; self.window = window; self.used = used; self.resetsAt = resetsAt
        }
    }

    /// One of our readings (`quota_readings` table joined with `profiles`).
    public struct Ours: Equatable, Sendable {
        public let configDir: String
        public let window: String
        public let used: Double
        public let resetsAt: Int64?
        public let readAt: Int64
        public init(configDir: String, window: String, used: Double, resetsAt: Int64?, readAt: Int64) {
            self.configDir = configDir; self.window = window; self.used = used; self.resetsAt = resetsAt; self.readAt = readAt
        }
    }

    /// A compared window: `nil` on one side when one of the two readings lacks the window.
    public struct Pair: Equatable, Sendable {
        public let at: Int64
        public let window: String
        public let ours: Double?
        public let theirs: Double?
        public let gapMs: Int64
        public var diff: Double? { ours.flatMap { o in theirs.map { abs(o - $0) } } }
    }

    /// Summary of a profile over one local day.
    public struct Day: Equatable, Sendable {
        public let configDir: String
        public let day: String
        public var pairs = 0
        public var mismatches = 0
        /// Windows present on one side only (also counted in `mismatches`).
        public var missing = 0
        public var maxDiff = 0.0
        public var worst: Pair?
        public var ok: Bool { pairs > 0 && mismatches == 0 }
    }

    /// Windows Agent Burn reads for Claude (it does not keep per-model limits).
    public static let windows = ["five_hour", "seven_day"]

    public static var defaultFile: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Agent Burn/quota-readings.csv")
    }

    // MARK: reading the CSV

    /// Reads Agent Burn's CSV; keeps only Claude readings later than `since` (ms).
    public static func parse(_ text: String, since: Int64 = 0) -> [Reading] {
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let header = lines.next() else { return [] }
        let names = fields(header)
        func col(_ n: String) -> Int? { names.firstIndex(of: n) }
        guard let iAt = col("observed_at_ms"), let iSource = col("source"), let iAgent = col("agent"),
              let iMinutes = col("window_minutes"), let iUsed = col("used_percent") else { return [] }
        let iReset = col("resets_at")
        var out: [Reading] = []
        while let line = lines.next() {
            let f = fields(line)
            guard f.count > max(iAt, iSource, iAgent, iMinutes, iUsed), let at = Int64(f[iAt]), at >= since else { continue }
            let window: String
            switch (f[iAgent], f[iMinutes]) {
            case ("claude", "10080"): window = "seven_day"
            case ("claude-session", "300"): window = "five_hour"
            default: continue
            }
            guard let used = Double(f[iUsed]), let dir = activeDir(f[iSource]) else { continue }
            let reset = iReset.flatMap { $0 < f.count ? isoMs(f[$0]) : nil }
            out.append(Reading(at: at, configDir: dir, window: window, used: used, resetsAt: reset))
        }
        return out
    }

    /// `|/Users/x/.codex|claude=/Users/x/.claude-2,/Users/x/.claude-1` → `/Users/x/.claude-2`.
    /// Agent Burn only reads the first directory of the list.
    public static func activeDir(_ source: String) -> String? { configuredDirs(source).first }

    /// All Claude directories in Agent Burn's list, in its order.
    public static func configuredDirs(_ source: String) -> [String] {
        guard let part = source.split(separator: "|").first(where: { $0.hasPrefix("claude=") }) else { return [] }
        return part.dropFirst("claude=".count).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map(normalize)
    }

    /// Profiles Agent Burn follows according to its latest reading: the ones the criterion applies to. It only reads
    /// one at a time (the first); the others are only compared once it switches to them.
    public static func trackedDirs(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let header = lines.first, let last = lines.last, last != header,
              let i = fields(header).firstIndex(of: "source") else { return [] }
        let f = fields(last)
        return i < f.count ? configuredDirs(f[i]) : []
    }

    /// Absolute path without `~` or trailing slash, to compare directories on both sides.
    public static func normalize(_ dir: String) -> String {
        ((dir as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    /// Fields of a CSV line (double quotes, `""` for a quote).
    static func fields(_ line: Substring) -> [String] {
        var out: [String] = []
        var cur = ""
        var quoted = false
        var it = line.makeIterator()
        while let c = it.next() {
            if quoted {
                if c == "\"" {
                    // `""` inside a quoted field: a literal quote.
                    var peek = it
                    if peek.next() == "\"" { cur.append("\""); it = peek } else { quoted = false }
                } else { cur.append(c) }
            } else if c == "\"" { quoted = true }
            else if c == "," { out.append(cur); cur = "" }
            else { cur.append(c) }
        }
        out.append(cur)
        return out
    }

    nonisolated(unsafe) private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

    static func isoMs(_ s: String) -> Int64? {
        guard let d = isoFrac.date(from: s) ?? iso.date(from: s) else { return nil }
        return Int64((d.timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: matching

    /// Pairs each Agent Burn reading with our closest reading of the same profile (at most `maxGapMs` away) and
    /// compares the `five_hour` and `seven_day` windows. A window present on one side only counts as a mismatch;
    /// a pair whose resets differ by more than an hour (the window rolled over between the two readings) is
    /// ignored. Result sorted by profile, then by day.
    public static func compare(theirs: [Reading], ours: [Ours], tolerance: Double = 1, maxGapMs: Int64 = 180_000,
                               calendar: Calendar = .current) -> [Day] {
        // Our readings, by profile then by batch (same read_at): window → reading.
        var batches: [String: [Int64: [String: Ours]]] = [:]
        for o in ours where windows.contains(o.window) {
            batches[normalize(o.configDir), default: [:]][o.readAt, default: [:]][o.window] = o
        }
        let times = batches.mapValues { $0.keys.sorted() }
        // Agent Burn's, by batch (profile, instant).
        var theirBatches: [String: [Int64: [String: Reading]]] = [:]
        for r in theirs { theirBatches[r.configDir, default: [:]][r.at, default: [:]][r.window] = r }

        let dayFormat = DateFormatter()
        dayFormat.calendar = calendar; dayFormat.timeZone = calendar.timeZone
        dayFormat.locale = Locale(identifier: "en_US_POSIX"); dayFormat.dateFormat = "yyyy-MM-dd"

        var days: [String: Day] = [:]
        for (dir, byTime) in theirBatches {
            guard let sorted = times[dir], let ourByTime = batches[dir] else { continue }
            for (at, theirWindows) in byTime {
                guard let t = nearest(sorted, at), abs(t - at) <= maxGapMs, let ourWindows = ourByTime[t] else { continue }
                let day = dayFormat.string(from: Date(timeIntervalSince1970: Double(at) / 1000))
                let key = "\(dir)|\(day)"
                var d = days[key] ?? Day(configDir: dir, day: day)
                for w in windows {
                    let a = ourWindows[w], b = theirWindows[w]
                    if a == nil && b == nil { continue }
                    if let ra = a?.resetsAt, let rb = b?.resetsAt, abs(ra - rb) > 3_600_000 { continue }
                    let p = Pair(at: at, window: w, ours: a?.used, theirs: b?.used, gapMs: abs(t - at))
                    d.pairs += 1
                    // The worst gap shown: a window missing on one side wins over a numeric gap.
                    guard let diff = p.diff else {
                        d.mismatches += 1; d.missing += 1
                        if d.worst?.diff != nil || d.worst == nil { d.worst = p }
                        continue
                    }
                    if diff > tolerance { d.mismatches += 1 }
                    if diff >= d.maxDiff { d.maxDiff = diff; if d.worst?.diff != nil || d.worst == nil { d.worst = p } }
                }
                // A day with no retained pair does not exist: it must not break a compliant streak.
                if d.pairs > 0 { days[key] = d }
            }
        }
        return days.values.sorted { ($0.configDir, $0.day) < ($1.configDir, $1.day) }
    }

    /// Consecutive compliant days for a profile, counting back from `today` (a day without a comparison breaks
    /// the streak, except `today` itself, still in progress).
    public static func streak(_ days: [Day], configDir: String, today: String, calendar: Calendar = .current) -> Int {
        let mine = Dictionary(days.filter { $0.configDir == normalize(configDir) }.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a })
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        guard var date = f.date(from: today) else { return 0 }
        var n = 0
        var first = true
        while true {
            let key = f.string(from: date)
            if let d = mine[key], d.ok { n += 1 }
            else if !(first && mine[key] == nil) { break }
            first = false
            guard let prev = calendar.date(byAdding: .day, value: -1, to: date) else { break }
            date = prev
        }
        return n
    }

    static func nearest(_ sorted: [Int64], _ x: Int64) -> Int64? {
        guard !sorted.isEmpty else { return nil }
        var lo = 0, hi = sorted.count
        while lo < hi { let m = (lo + hi) / 2; if sorted[m] < x { lo = m + 1 } else { hi = m } }
        let cands = [lo - 1, lo].filter { $0 >= 0 && $0 < sorted.count }.map { sorted[$0] }
        return cands.min { abs($0 - x) < abs($1 - x) }
    }
}
