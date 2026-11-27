import AgtCore
import AgtLive
import Foundation
import GRDB

/// Hibernation automatique (spec §5.2), portée de `ccsleep --auto` : endort les sessions inactives au-delà d'un
/// délai, hors des N plus récentes et des épinglées. L'inactivité se lit sur le dernier message et sur le temps
/// CPU du processus, jamais sur le mtime. Délai, budget, sessions protégées et fréquence des passes suivent la
/// pression mémoire de macOS (`MemoryPressure`, écart 93), relevée chaque minute.
public final class Hibernation: @unchecked Sendable {
    public let lifecycle: Lifecycle
    let queue = DispatchQueue(label: "agcod.hibernation", qos: .utility)
    var timer: DispatchSourceTimer?
    var pressureSource: DispatchSourceMemoryPressure?
    public let gauge = MemoryPressure.Gauge()
    private var lastPassAt: Int64 = nowMs()
    private let passLock = NSLock()
    /// Restriction aux sessions listées (identifiants ou préfixes), pour les essais : `AGT_HIBERNATE_ONLY`.
    public var only: [String]? = ProcessInfo.processInfo.environment["AGT_HIBERNATE_ONLY"]
        .map { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }

    static let commandChild = try! NSRegularExpression(pattern: "^/bin/(?:zsh|bash|sh) -c .*shell-snapshots/")

    public init(lifecycle: Lifecycle) { self.lifecycle = lifecycle }

    public struct Settings: Codable, Sendable {
        public var enabled = true
        public var idleHours = 24.0
        public var keepRecent = 5
        public var intervalMinutes = 10.0
        /// Suivre la pression mémoire (écart 93). Coupé : les mêmes règles quelle que soit la mémoire libre.
        public var adaptive = true
        public var sensitivity = MemoryPressure.Sensitivity.normale.rawValue
        /// Sous pression pleine : délai d'inactivité minimal et sessions récentes encore protégées.
        public var floorMinutes = 30.0
        public var keepFloor = 3
        /// `act` endort ; `observe` note seulement ce qui aurait été endormi (portée de `ccsleep --auto observe`).
        public var mode = "act"
        /// Règle : un budget mémoire (`econome`, `equilibre`, `large`), ou `heures` (seuils fixes ci-dessus).
        public var policy = Level.equilibre.rawValue
    }

    /// Budget mémoire selon la machine (écart 89) : les sessions vivantes peuvent occuper une part de la RAM.
    /// Sous le budget, rien n'est endormi avant `maxIdleHours` ; au-dessus, les plus inactives d'abord, jusqu'à
    /// redescendre à 80 % du budget. La pression mémoire réduit le budget et le délai minimal (écart 93).
    /// Une grosse machine n'endort presque jamais, une petite agit vite.
    public typealias Level = HibernationLevel

    /// Budget en octets pour une machine de `ram` octets ; `factor` vient de la pression (1 au calme).
    public static func budget(_ level: Level, ram: Int64, factor: Double = 1) -> Int64 {
        Int64(Double(ram) * level.fraction * factor)
    }

    /// Choix sous budget. `candidates` triées de la plus inactive à la moins inactive, `idleMs` dans le même ordre ;
    /// seules celles sans raison sont en jeu. Celles qu'on garde reçoivent « sous le budget mémoire ».
    /// `total` : mémoire de toutes les sessions vivantes. Rend la mémoire restante après la passe.
    @discardableResult
    public static func applyBudget(_ candidates: inout [Candidate], idleMs: [Int64], level: Level, budget: Int64, total: Int64) -> Int64 {
        var left = total
        let over = total > budget
        let target = budget * 8 / 10
        for i in candidates.indices where candidates[i].reason == nil {
            if let max = level.maxIdleHours, Double(idleMs[i]) >= max * 3600_000 { left -= candidates[i].rss_bytes; continue }
            if over && left > target { left -= candidates[i].rss_bytes } else { candidates[i].reason = L("sous le budget mémoire") }
        }
        return left
    }

    /// Journal du mode observe (une ligne JSON par passe), lu par `report`.
    public var observeLog: URL?
    /// Journal de `ccsleep --auto` (lecture seule), pour que le bilan continue l'historique.
    public var legacyLog = URL(fileURLWithPath: NSHomeDirectory() + "/.local/state/cc-tabs/auto.jsonl")

    /// Réglage de départ d'une installation neuve : les passes observent. Rien n'est endormi tant que l'utilisateur
    /// n'a pas choisi dans l'assistant de démarrage (endormir, observer, ne rien faire). Le démon l'appelle quand il
    /// vient de créer la base ; une base existante garde son réglage, même jamais écrit.
    public static func seedFreshInstall(_ db: DatabasePool) {
        _ = try? db.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO settings(key, value) VALUES('hibernation.mode', '\"observe\"')")
        }
    }

    public func settings() -> Settings {
        var s = Settings()
        let rows = (try? lifecycle.db.read { db in
            try Row.fetchAll(db, sql: "SELECT key, value FROM settings WHERE key LIKE 'hibernation.%'")
        }) ?? []
        for r in rows {
            let k: String = r["key"], v: String = r["value"] ?? ""
            switch k {
            case "hibernation.enabled": s.enabled = v == "true"
            case "hibernation.idle_hours": s.idleHours = Double(v) ?? s.idleHours
            case "hibernation.keep_recent": s.keepRecent = Int(v) ?? s.keepRecent
            case "hibernation.interval_minutes": s.intervalMinutes = Double(v) ?? s.intervalMinutes
            case "hibernation.mode": s.mode = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == "observe" ? "observe" : "act"
            case "hibernation.policy": s.policy = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "hibernation.adaptive": s.adaptive = v != "false"
            case "hibernation.sensitivity":
                let t = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if MemoryPressure.Sensitivity(rawValue: t) != nil { s.sensitivity = t }
            case "hibernation.floor_minutes": s.floorMinutes = Double(v) ?? s.floorMinutes
            case "hibernation.keep_floor": s.keepFloor = Int(v) ?? s.keepFloor
            default: break
            }
        }
        if !rows.contains(where: { ($0["key"] as String) == "hibernation.policy" }) {
            // Première lecture : des seuils changés à la main gardent la règle en heures, sinon le budget.
            s.policy = s.idleHours != 24 ? "heures" : Level.equilibre.rawValue
            _ = try? lifecycle.db.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO settings(key, value) VALUES('hibernation.policy', ?)", arguments: ["\"\(s.policy)\""])
            }
        }
        return s
    }

    /// Relevé de la pression chaque minute ; une passe quand son intervalle (raccourci par la pression) est écoulé.
    /// Une alerte critique de macOS déclenche une passe tout de suite, à 2 min au moins de la précédente.
    public func start() {
        gauge.sample()
        let p = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        p.setEventHandler { [weak self] in
            guard let self else { return }
            let s = self.gauge.sample()
            if s.level >= 4, nowMs() - self.passedAt() >= 120_000 { self.tick() }
        }
        p.resume()
        pressureSource = p
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.gauge.sample()
            let s = self.settings()
            if nowMs() - self.passedAt() >= Int64(self.effect(s).effect.intervalMinutes * 60_000) { self.tick() }
        }
        t.resume()
        timer = t
    }

    func passedAt() -> Int64 { passLock.lock(); defer { passLock.unlock() }; return lastPassAt }

    /// Pression lissée, dernier relevé et effet sur une passe. Adaptation coupée : effet du calme.
    public func effect(_ s: Settings) -> (pressure: Double, latest: MemoryPressure.Gauge.Sample, effect: MemoryPressure.Effect) {
        let sens = MemoryPressure.Sensitivity(rawValue: s.sensitivity) ?? .normale
        let r = gauge.reading(sens)
        let p = s.adaptive ? r.pressure : 0
        let calm = Level(rawValue: s.policy)?.minIdleHours ?? s.idleHours
        return (r.pressure, r.latest, MemoryPressure.effect(pressure: p, calmHours: calm, floorMinutes: s.floorMinutes,
                                                             keepRecent: s.keepRecent, keepFloor: s.keepFloor,
                                                             intervalMinutes: s.intervalMinutes))
    }

    /// Effet au calme et sous pression pleine, avec les réglages `s`.
    public func bounds(_ s: Settings) -> (calm: MemoryPressure.Effect, full: MemoryPressure.Effect) {
        let calmHours = Level(rawValue: s.policy)?.minIdleHours ?? s.idleHours
        func fx(_ p: Double) -> MemoryPressure.Effect {
            MemoryPressure.effect(pressure: p, calmHours: calmHours, floorMinutes: s.floorMinutes, keepRecent: s.keepRecent,
                                  keepFloor: s.keepFloor, intervalMinutes: s.intervalMinutes)
        }
        return (fx(0), s.adaptive ? fx(1) : fx(0))
    }

    public struct Candidate: Codable, Sendable {
        public var session_id: String
        public var title: String
        public var idle_h: Double
        /// Empreinte mémoire de la session et de ses enfants (le nom vient du format de `ccsleep --auto`).
        public var rss_bytes: Int64
        public var reason: String?      // nil : à endormir
    }

    public struct Plan: Codable, Sendable {
        public var at: Int64
        public var enabled: Bool
        public var mode: String?
        /// Pression d'au moins 50 % (le format de `ccsleep --auto` n'avait qu'un oui ou non).
        public var pressure: Bool
        public var threshold_h: Double
        public var keep_recent: Int
        public var restricted_to: [String]?
        public var candidates: [Candidate]
        public var slept: [String]?
        public var freed_bytes: Int64?
        public var policy: String? = nil
        /// Budget mémoire de la passe (règle à budget), RAM de la machine, mémoire des sessions vivantes.
        public var budget_bytes: Int64? = nil
        public var ram_bytes: Int64? = nil
        public var total_bytes: Int64? = nil
        /// Pression lissée (0 à 1, même adaptation coupée), mémoire libre et alerte de macOS, réglages de l'adaptation,
        /// sessions récentes protégées au calme, intervalle des passes à cette pression.
        public var pressure_index: Double? = nil
        public var free_pct: Int? = nil
        public var macos_level: Int? = nil
        public var adaptive: Bool? = nil
        public var sensitivity: String? = nil
        public var keep_recent_calm: Int? = nil
        public var interval_min: Double? = nil
        /// Les deux bornes de l'adaptation : effet au calme et sous pression pleine (les Réglages les affichent
        /// côte à côte). Sans adaptation, les deux valent l'effet au calme.
        public var calm: MemoryPressure.Effect? = nil
        public var full: MemoryPressure.Effect? = nil
    }

    /// Calcule ce que ferait une passe (sans rien arrêter).
    public func plan(overrides: Settings? = nil) -> Plan {
        let s = overrides ?? settings()
        let (pressureIndex, latest, fx) = effect(s)
        let level = Level(rawValue: s.policy)
        let threshold = fx.thresholdHours * 3600_000
        let keepRecent = fx.keepRecent
        let live = lifecycle.live.refreshNow().filter { ($0.entry.kind ?? "interactive") == "interactive" }
        let now = nowMs()
        let starts = live.map(\.startSec)
        let rows = (try? lifecycle.db.read { db -> [String: Row] in
            var out: [String: Row] = [:]
            for l in live {
                if let r = try Row.fetchOne(db, sql: "SELECT last_message_at, pinned FROM sessions WHERE id=?", arguments: [l.entry.sessionId]) {
                    out[l.entry.sessionId] = r
                }
            }
            return out
        }) ?? [:]
        let table = Processes.all()
        let myID = ProcessInfo.processInfo.environment["CLAUDE_CODE_SESSION_ID"]

        struct Item { var l: LiveSession; var idle: Int64 }
        var items: [Item] = []
        for l in live {
            // Démarrage groupé (≥ 5 sessions à ±5 min : restauration ou redémarrage) : il ne compte pas comme activité.
            let bulk = starts.filter { abs($0 - l.startSec) <= 300 }.count >= 5
            let last: Int64 = rows[l.entry.sessionId]?["last_message_at"] ?? 0
            var activity = max(last, bulk ? 0 : Int64(l.startSec) * 1000)
            if let cpu = lifecycle.live.cpuActiveAt(pid: l.entry.pid, startSec: l.startSec) { activity = max(activity, cpu) }
            items.append(Item(l: l, idle: now - activity))
        }
        let recent = Set(items.sorted { $0.idle < $1.idle }.prefix(keepRecent).map(\.l.entry.sessionId))
        var cands: [Candidate] = []
        let ordered = items.sorted(by: { $0.idle > $1.idle })
        for it in ordered {
            let id = it.l.entry.sessionId
            var reason: String?
            if let only, !only.contains(where: { id.hasPrefix($0) }) { continue }
            if id == myID { reason = L("session appelante") }
            else if it.idle <= Int64(threshold) { reason = L("active récemment") }
            else if recent.contains(id) { reason = L(format: "parmi les %lld plus récentes", keepRecent) }
            else if it.l.entry.status == "waiting" { reason = L("attend ta réponse") }
            // Le dernier Stop a laissé des tâches de fond (hook `agco hook Stop`) : elles réveilleront la session.
            else if it.l.hook?.hasBackgroundWork == true { reason = L("tâches de fond en cours") }
            else if it.l.entry.status != "idle" { reason = L("occupée") }
            else if (rows[id]?["pinned"] as Int64? ?? 0) != 0 { reason = L("épinglée") }
            else if rows[id]?["last_message_at"] as Int64? == nil { reason = L("sans transcript") }
            else if hasRunningCommand(it.l, table: table) { reason = L("commande en cours") }
            else if !ScheduledWakeups.pending(db: lifecycle.db, session: id, profileID: it.l.profileID,
                                                   processStart: Int64(it.l.startSec) * 1000, now: now).isEmpty {
                reason = L("réveil programmé")
            }
            let title = (try? lifecycle.db.read { db in try Queries.summary(db, id: id)?.title }) ?? nil
            cands.append(Candidate(session_id: id, title: title ?? id, idle_h: (Double(it.idle) / 3600_000 * 10).rounded() / 10,
                                   rss_bytes: it.l.memory + it.l.childrenMemory, reason: reason))
        }
        var plan = Plan(at: now, enabled: s.enabled, mode: s.mode, pressure: s.adaptive && pressureIndex >= 0.5,
                        threshold_h: (threshold / 360_000).rounded() / 10, keep_recent: keepRecent,
                        restricted_to: only, candidates: cands, slept: nil, freed_bytes: nil, policy: s.policy)
        plan.pressure_index = (pressureIndex * 100).rounded() / 100
        plan.free_pct = latest.freePct
        plan.macos_level = latest.level
        plan.adaptive = s.adaptive
        plan.sensitivity = s.sensitivity
        plan.keep_recent_calm = s.keepRecent
        plan.interval_min = fx.intervalMinutes
        (plan.calm, plan.full) = bounds(s)
        if let level {
            // `cands` suit `ordered`, sauf les sessions hors de `only` : on réaligne par identifiant.
            let idle = Dictionary(ordered.map { ($0.l.entry.sessionId, $0.idle) }, uniquingKeysWith: { a, _ in a })
            let ram = Int64(ProcessInfo.processInfo.physicalMemory)
            let total = live.reduce(Int64(0)) { $0 + $1.memory + $1.childrenMemory }
            let budget = Self.budget(level, ram: ram, factor: fx.budgetFactor)
            Self.applyBudget(&plan.candidates, idleMs: plan.candidates.map { idle[$0.session_id] ?? 0 }, level: level, budget: budget, total: total)
            plan.budget_bytes = budget
            plan.ram_bytes = ram
            plan.total_bytes = total
        }
        return plan
    }

    /// Un enfant direct exécute une commande (outil Bash, tâche de fond, Monitor).
    func hasRunningCommand(_ l: LiveSession, table: [Processes.Info]) -> Bool {
        for c in table where c.ppid == l.entry.pid {
            let line = Processes.arguments(c.pid).joined(separator: " ")
            if Self.commandChild.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return true }
        }
        return false
    }

    /// Une passe : endort les candidates retenues si l'hibernation est active.
    @discardableResult
    public func tick(overrides: Settings? = nil) -> Plan {
        passLock.lock(); lastPassAt = nowMs(); passLock.unlock()
        var p = plan(overrides: overrides)
        guard p.enabled else { record(p); return p }
        if p.mode == "observe" { record(p); appendObserve(p); return p }
        let chosen = p.candidates.filter { $0.reason == nil }.map(\.session_id)
        if !chosen.isEmpty {
            let r = lifecycle.sleep(chosen, note: "hibernation automatique", reason: .auto)
            p.slept = r.slept
            p.freed_bytes = r.freedBytes
            notify(p, slept: r.slept, freed: r.freedBytes)
        }
        record(p)
        return p
    }

    /// Une session : sa notification, avec « Réveiller ». Plusieurs (les passes se rapprochent sous pression) :
    /// une seule notification, qui dit pourquoi et combien de mémoire est rendue.
    func notify(_ p: Plan, slept: [String], freed: Int64) {
        let titles = slept.map { id in p.candidates.first { $0.session_id == id }?.title ?? id }
        if slept.count == 1 { return lifecycle.onNotify(L("Session endormie"), titles[0], slept[0]) }
        guard slept.count > 1 else { return }
        let size = ByteCountFormatter.string(fromByteCount: freed, countStyle: .memory)
        let names = titles.prefix(4).map { "« \($0) »" }.joined(separator: ", ") + (titles.count > 4 ? "…" : "")
        let title = L(format: "%lld sessions endormies", slept.count)
        let pct = Int64(((p.pressure_index ?? 0) * 100).rounded())
        let body = p.adaptive == true && pct >= 5
            ? L(format: "Pression mémoire %lld %% : %@ libérés. %@", pct, size, names)
            : L(format: "%@ libérés. %@", size, names)
        lifecycle.onNotify(title, body, nil)
    }

    /// Même format que `ccsleep --auto` : `at` ISO 8601, `mode`, `pressure`, `candidates` (à endormir), `spared`.
    func appendObserve(_ p: Plan) {
        guard let url = observeLog else { return }
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(p.at) / 1000))
        let line: [String: Any] = [
            "at": iso, "mode": "observe", "pressure": p.pressure ? 2 : 1, "threshold_h": p.threshold_h,
            "pressure_index": p.pressure_index ?? 0, "free_pct": p.free_pct ?? -1,
            "live": p.candidates.count, "live_mb": p.candidates.reduce(0) { $0 + Int($1.rss_bytes / 1_048_576) },
            "candidates": p.candidates.filter { $0.reason == nil }.map {
                ["session_id": $0.session_id, "idle_h": $0.idle_h, "mb": Int($0.rss_bytes / 1_048_576), "title": $0.title] as [String: Any] },
            "spared": p.candidates.compactMap { c in c.reason.map { ["session_id": c.session_id, "reason": $0] } },
        ]
        guard var d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        d.append(0x0A)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: d)
    }

    public struct ReportRow: Codable, Sendable {
        public var session_id: String
        public var title: String
        public var flagged_at: Int64
        public var idle_h: Double
        public var mb: Int
        /// Premier message après le repérage (ms), nil si la session n'a pas repris.
        public var back_at: Int64?
    }

    public struct Report: Codable, Sendable {
        public var runs: Int
        public var first_at: Int64?
        public var last_at: Int64?
        public var modes: [String]
        public var pressure_runs: Int
        public var median_candidates_mb: Int
        public var max_candidates_mb: Int
        public var slept: Int
        public var spared: [String: Int]
        public var rows: [ReportRow]
    }

    /// Bilan des passes notées (journal de l'ancien `ccsleep --auto`, puis celui du démon).
    public func report() -> Report {
        let iso = ISO8601DateFormatter()
        var entries: [[String: Any]] = []
        for url in [legacyLog, observeLog].compactMap({ $0 }) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { entries.append(o) }
            }
        }
        func ms(_ e: [String: Any]) -> Int64 { (e["at"] as? String).flatMap { iso.date(from: $0) }.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0 }
        entries.sort { ms($0) < ms($1) }
        var flagged: [String: ReportRow] = [:]
        var spared: [String: Set<String>] = [:]
        var slept = Set<String>()
        var perRun: [Int] = []
        for e in entries {
            let cands = (e["candidates"] as? [[String: Any]]) ?? []
            perRun.append(cands.reduce(0) { $0 + (($1["mb"] as? Int) ?? 0) })
            for c in cands {
                guard let id = c["session_id"] as? String, flagged[id] == nil else { continue }
                flagged[id] = ReportRow(session_id: id, title: (c["title"] as? String) ?? id, flagged_at: ms(e),
                                        idle_h: (c["idle_h"] as? Double) ?? 0, mb: (c["mb"] as? Int) ?? 0, back_at: nil)
            }
            for s in (e["spared"] as? [[String: Any]]) ?? [] {
                if let r = s["reason"] as? String, let id = s["session_id"] as? String { spared[r, default: []].insert(id) }
            }
            for id in (e["slept"] as? [String]) ?? [] { slept.insert(id) }
        }
        var rows = Array(flagged.values).sorted { $0.flagged_at < $1.flagged_at }
        _ = try? lifecycle.db.read { db in
            for i in rows.indices {
                rows[i].back_at = try Int64.fetchOne(db, sql: "SELECT min(ts) FROM messages WHERE session_id=? AND ts > ? AND type='user'",
                                                     arguments: [rows[i].session_id, rows[i].flagged_at])
            }
        }
        perRun.sort()
        return Report(runs: entries.count, first_at: entries.first.map(ms), last_at: entries.last.map(ms),
                      modes: Array(Set(entries.compactMap { $0["mode"] as? String })).sorted(),
                      pressure_runs: entries.filter { (($0["pressure"] as? Int) ?? 1) >= 2 }.count,
                      median_candidates_mb: perRun.isEmpty ? 0 : perRun[perRun.count / 2], max_candidates_mb: perRun.last ?? 0,
                      slept: slept.count, spared: spared.mapValues(\.count), rows: rows)
    }

    func record(_ p: Plan) {
        guard let d = try? JSONEncoder.sorted.encode(p) else { return }
        _ = try? lifecycle.db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('hibernation.last_run', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [String(decoding: d, as: UTF8.self)])
        }
    }
}
