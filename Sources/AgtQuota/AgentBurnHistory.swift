import Foundation

/// Critère de retrait d'Agent Burn (spec §9, écart 44) : pendant 7 jours, mêmes valeurs qu'Agent Burn à 1 point
/// près, pour les deux profils. Agent Burn note chaque relevé (environ un par minute) dans
/// `~/Library/Application Support/Agent Burn/quota-readings.csv` ; on le lit sans y écrire et on le croise avec
/// notre table `quota_readings`, jour par jour. Le décompte se fait donc seul, sans relever les deux en même temps.
public enum AgentBurnHistory {
    /// Un relevé d'Agent Burn pour une fenêtre. `configDir` est le profil qu'il relevait : le premier dossier de
    /// sa liste `CLAUDE_CONFIG_DIR`, le seul qu'il interroge.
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

    /// Un de nos relevés (table `quota_readings` jointe à `profiles`).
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

    /// Une fenêtre comparée : `nil` d'un côté quand l'un des deux relevés n'a pas la fenêtre.
    public struct Pair: Equatable, Sendable {
        public let at: Int64
        public let window: String
        public let ours: Double?
        public let theirs: Double?
        public let gapMs: Int64
        public var diff: Double? { ours.flatMap { o in theirs.map { abs(o - $0) } } }
    }

    /// Bilan d'un profil sur un jour local.
    public struct Day: Equatable, Sendable {
        public let configDir: String
        public let day: String
        public var pairs = 0
        public var mismatches = 0
        /// Fenêtres présentes d'un seul côté (comptées aussi dans `mismatches`).
        public var missing = 0
        public var maxDiff = 0.0
        public var worst: Pair?
        public var ok: Bool { pairs > 0 && mismatches == 0 }
    }

    /// Fenêtres qu'Agent Burn relève pour Claude (il ne garde pas les limites par modèle).
    public static let windows = ["five_hour", "seven_day"]

    public static var defaultFile: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Agent Burn/quota-readings.csv")
    }

    // MARK: lecture du CSV

    /// Lit le CSV d'Agent Burn ; ne garde que les relevés Claude postérieurs à `since` (ms).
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
    /// Agent Burn ne relève que le premier dossier de la liste.
    public static func activeDir(_ source: String) -> String? { configuredDirs(source).first }

    /// Tous les dossiers Claude de la liste d'Agent Burn, dans son ordre.
    public static func configuredDirs(_ source: String) -> [String] {
        guard let part = source.split(separator: "|").first(where: { $0.hasPrefix("claude=") }) else { return [] }
        return part.dropFirst("claude=".count).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map(normalize)
    }

    /// Profils que suit Agent Burn d'après son dernier relevé : ceux que le critère concerne. Il n'en relève qu'un
    /// à la fois (le premier) ; les autres ne se comparent que lorsqu'il bascule sur eux.
    public static func trackedDirs(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let header = lines.first, let last = lines.last, last != header,
              let i = fields(header).firstIndex(of: "source") else { return [] }
        let f = fields(last)
        return i < f.count ? configuredDirs(f[i]) : []
    }

    /// Chemin absolu sans `~` ni barre finale, pour comparer les dossiers des deux côtés.
    public static func normalize(_ dir: String) -> String {
        ((dir as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    /// Champs d'une ligne CSV (guillemets doubles, `""` pour un guillemet).
    static func fields(_ line: Substring) -> [String] {
        var out: [String] = []
        var cur = ""
        var quoted = false
        var it = line.makeIterator()
        while let c = it.next() {
            if quoted {
                if c == "\"" {
                    // `""` dans un champ entre guillemets : un guillemet littéral.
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

    // MARK: croisement

    /// Associe chaque relevé d'Agent Burn à notre relevé le plus proche du même profil (au plus `maxGapMs`) et
    /// compare les fenêtres `five_hour` et `seven_day`. Une fenêtre présente d'un seul côté compte comme un écart ;
    /// une paire dont les réinitialisations diffèrent de plus d'une heure (la fenêtre a basculé entre les deux
    /// relevés) est ignorée. Résultat trié par profil puis par jour.
    public static func compare(theirs: [Reading], ours: [Ours], tolerance: Double = 1, maxGapMs: Int64 = 180_000,
                               calendar: Calendar = .current) -> [Day] {
        // Nos relevés, par profil puis par lot (même read_at) : fenêtre → relevé.
        var batches: [String: [Int64: [String: Ours]]] = [:]
        for o in ours where windows.contains(o.window) {
            batches[normalize(o.configDir), default: [:]][o.readAt, default: [:]][o.window] = o
        }
        let times = batches.mapValues { $0.keys.sorted() }
        // Ceux d'Agent Burn, par lot (profil, instant).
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
                    // Le pire écart montré : une fenêtre absente d'un côté l'emporte sur un écart chiffré.
                    guard let diff = p.diff else {
                        d.mismatches += 1; d.missing += 1
                        if d.worst?.diff != nil || d.worst == nil { d.worst = p }
                        continue
                    }
                    if diff > tolerance { d.mismatches += 1 }
                    if diff >= d.maxDiff { d.maxDiff = diff; if d.worst?.diff != nil || d.worst == nil { d.worst = p } }
                }
                // Un jour sans paire retenue n'existe pas : il ne doit pas casser une série conforme.
                if d.pairs > 0 { days[key] = d }
            }
        }
        return days.values.sorted { ($0.configDir, $0.day) < ($1.configDir, $1.day) }
    }

    /// Jours conformes consécutifs d'un profil, en remontant depuis `today` (un jour sans comparaison interrompt
    /// la série, sauf `today` lui-même, encore en cours).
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
