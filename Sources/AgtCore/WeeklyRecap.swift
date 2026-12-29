import Foundation
import GRDB

/// Append-only journal of sleeps and wakes (`sleep_history`, migration v31), kept 14 days for the weekly recap.
/// `sleep_states` only says which sessions are asleep right now.
public enum SleepHistory {
    public static let retention: Int64 = 14 * 86_400_000

    public enum Event: String, Sendable { case sleep, wake }

    /// One event, in the caller's write transaction, then the rows past the retention are dropped.
    public static func record(_ db: Database, sessionID: String, event: Event, reason: String? = nil,
                              freedBytes: Int64? = nil, at: Int64 = nowMs()) throws {
        try db.execute(sql: "INSERT INTO sleep_history(at, session_id, event, reason, freed_bytes) VALUES(?,?,?,?,?)",
                       arguments: [at, sessionID, event.rawValue, reason, freedBytes])
        try db.execute(sql: "DELETE FROM sleep_history WHERE at < ?", arguments: [at - retention])
    }
}

/// What Agent Companion did over the last seven days (rolling), from the sleep history and the journal of leftover
/// processes stopped: numbers only, nothing that names a session, a folder or an account, so that it can be shared.
public struct WeeklyRecap: Codable, Sendable, Equatable {
    public static let window: Int64 = 7 * 86_400_000

    /// Start and end of the window (ms).
    public var from: Int64
    public var to: Int64
    /// Set when the history starts inside the window (it began with the update that brought the recap): the numbers
    /// then cover less than seven days.
    public var counted_since: Int64?

    public var sleeps = 0
    public var sleeps_manual = 0
    public var sleeps_auto = 0
    /// Memory the sessions held when they were put to sleep (footprint of the session and its subprocesses).
    public var sleep_freed_bytes: Int64 = 0
    public var sleep_freed_manual_bytes: Int64 = 0
    public var sleep_freed_auto_bytes: Int64 = 0
    /// Sessions resumed after a sleep (from the app, the command line, or `claude --resume` in a terminal).
    public var wakes = 0

    /// Process trees left running by closed sessions and stopped, and the processes they held.
    public var leftover_stops = 0
    public var leftover_stops_manual = 0
    public var leftover_stops_auto = 0
    public var leftover_processes = 0
    public var leftover_freed_bytes: Int64 = 0

    /// Sleeps and leftover processes together.
    public var freed_bytes: Int64 = 0

    public var isEmpty: Bool { sleeps == 0 && wakes == 0 && leftover_stops == 0 }

    public init(from: Int64, to: Int64) {
        self.from = from
        self.to = to
    }

    /// The seven days ending at `now`: both ends included.
    public static func compute(_ db: Database, now: Int64 = nowMs()) throws -> WeeklyRecap {
        var r = WeeklyRecap(from: now - window, to: now)
        let args: StatementArguments = [r.from, r.to]
        for row in try Row.fetchAll(db, sql: """
            SELECT event, reason, count(*) AS n, COALESCE(sum(freed_bytes), 0) AS bytes FROM sleep_history
            WHERE at >= ? AND at <= ? GROUP BY event, reason
            """, arguments: args) {
            let n: Int = row["n"], bytes: Int64 = row["bytes"]
            switch (row["event"] as String, row["reason"] as String?) {
            case ("sleep", "auto"): r.sleeps_auto += n; r.sleep_freed_auto_bytes += bytes
            case ("sleep", _): r.sleeps_manual += n; r.sleep_freed_manual_bytes += bytes
            case ("wake", _): r.wakes += n
            default: break
            }
        }
        r.sleeps = r.sleeps_manual + r.sleeps_auto
        r.sleep_freed_bytes = r.sleep_freed_manual_bytes + r.sleep_freed_auto_bytes
        for row in try Row.fetchAll(db, sql: """
            SELECT reason, count(*) AS n, COALESCE(sum(processes), 0) AS p, COALESCE(sum(freed_bytes), 0) AS bytes
            FROM leftover_kills WHERE at >= ? AND at <= ? GROUP BY reason
            """, arguments: args) {
            let n: Int = row["n"]
            if (row["reason"] as String) == "auto" { r.leftover_stops_auto += n } else { r.leftover_stops_manual += n }
            r.leftover_processes += row["p"] as Int
            r.leftover_freed_bytes += row["bytes"] as Int64
        }
        r.leftover_stops = r.leftover_stops_manual + r.leftover_stops_auto
        r.freed_bytes = r.sleep_freed_bytes + r.leftover_freed_bytes
        if let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='sleep_history.since'"),
           let since = Int64(raw.trimmingCharacters(in: .whitespaces)), since > r.from {
            r.counted_since = min(since, r.to)
        }
        return r
    }

    // MARK: Formatting, shared by the app, the image and the command line

    /// "38.4 GB", "850 MB", "0 bytes" (not "Zero kB"): the system's memory formatter, in the interface language.
    public static func bytes(_ b: Int64) -> String {
        b.formatted(.byteCount(style: .memory, spellsOutZero: false).locale(Lang.locale))
    }

    public static func number(_ n: Int) -> String { n.formatted(.number.locale(Lang.locale)) }

    /// "Nov 28 – Dec 5", "28 nov. – 5 déc.": the days the window covers (from `counted_since` when the history is
    /// shorter than the window).
    public func dateRange(timeZone: TimeZone = .current) -> String {
        let start = Date(timeIntervalSince1970: Double(counted_since ?? from) / 1000)
        let end = Date(timeIntervalSince1970: Double(to) / 1000)
        var style = Date.IntervalFormatStyle(locale: Lang.locale, timeZone: timeZone).day().month(.abbreviated)
        let cal = Calendar(identifier: .gregorian)
        if cal.component(.year, from: start) != cal.component(.year, from: Date()) { style = style.year() }
        return (start..<max(start, end)).formatted(style)
    }
}

/// The recap's lines, in the same words in the app, the image and the command line.
extension WeeklyRecap {
    public struct Line: Sendable, Equatable {
        public var label: String
        public var value: String
        public var detail: String?
    }

    public var memoryLine: Line {
        Line(label: L("Memory freed"), value: Self.bytes(freed_bytes),
             detail: freed_bytes > 0 ? L(format: "%@ from sleeping sessions, %@ from leftover processes",
                                         Self.bytes(sleep_freed_bytes), Self.bytes(leftover_freed_bytes)) : nil)
    }

    public var sleepLine: Line {
        Line(label: L("Sessions put to sleep"), value: Self.number(sleeps),
             detail: sleeps > 0 ? L(format: "%lld by hand, %lld automatically", Int64(sleeps_manual), Int64(sleeps_auto)) : nil)
    }

    public var leftoverLine: Line {
        Line(label: L("Leftover processes stopped"), value: Self.number(leftover_processes),
             detail: leftover_stops == 0 ? nil
                : leftover_stops == 1 ? L("in 1 process tree left by a closed session")
                : L(format: "in %lld process trees left by closed sessions", Int64(leftover_stops)))
    }

    public var wakeLine: Line {
        Line(label: L("Sessions woken up"), value: Self.number(wakes), detail: wakes > 0 ? L("resumed where they left off") : nil)
    }

    public var lines: [Line] { [memoryLine, sleepLine, leftoverLine, wakeLine] }

    /// "Counted since Dec 5": the history is younger than the window.
    public var partialNote: String? {
        counted_since.map { L(format: "Counted since %@", Date(timeIntervalSince1970: Double($0) / 1000)
            .formatted(.dateTime.day().month(.abbreviated).locale(Lang.locale))) }
    }
}
