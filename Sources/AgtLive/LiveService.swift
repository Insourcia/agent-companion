import AgtCore
import Foundation
import GRDB

/// État vivant (spec §5.1) : toutes les 5 s et à chaque événement sur `sessions/`, la table
/// `live_processes` est recalculée depuis le registre, les processus et iTerm.
public final class LiveService: @unchecked Sendable {
    public let db: DatabasePool
    let queue = DispatchQueue(label: "agcod.live", qos: .utility)
    var timer: DispatchSourceTimer?
    var lastSignature = ""
    var current: [LiveSession] = []
    var currentTabs: [ITerm.Tab] = []
    /// Liste des onglets des terminaux, lue par AppleScript sur sa propre file : le relevé des processus (toutes les
    /// 5 s, et `refreshNow` des requêtes) n'attend jamais un terminal lent ou une vérification d'autorisation.
    let tabsQueue = DispatchQueue(label: "agcod.live.tabs", qos: .utility)
    var tabsByKind: [TerminalKind: [ITerm.Tab]] = [:]
    var tabsInFlight = false
    var tabsReadAt: Int64 = 0
    var tabsTTYKey = ""
    /// Relecture des onglets sans changement des terminaux des sessions : la liste ne sert qu'à nommer l'onglet
    /// d'une session (vue, mise au premier plan), et chaque lecture interroge le terminal par Apple Events.
    static let tabsMaxAgeMs: Int64 = 30_000
    public var iterm: ITerm?
    /// Terminal de macOS, lu en plus d'iTerm : une session peut tourner dans l'un ou l'autre.
    public var terminal: ITerm?
    public var onChange: (([String]) -> Void)?
    /// Profils découverts par l'environnement des processus (CLAUDE_CONFIG_DIR).
    public var onConfigDirsSeen: ((Set<String>) -> Void)?
    /// Sessions endormies qui tournent de nouveau (reprises à la main ou par `wake`).
    public var onWoke: (([String]) -> Void)?
    /// Called after each refresh with the live sessions it found (outbound events, `EventHub`).
    public var onSnapshot: (([LiveSession]) -> Void)?
    var tick = 0
    let lock = NSLock()
    /// Mesures de la vue Performance, une par minute.
    let perf = PerfSampler()
    /// Dernier instant où le processus a consommé du CPU de façon notable, par (pid, démarrage).
    var cpuSeen: [String: (cpuMs: Int64, at: Int64, activeAt: Int64)] = [:]
    /// Seuil d'activité : plus de 3 s de CPU depuis l'échantillon précédent pris au moins 60 s plus tôt.
    static let cpuActiveDeltaMs: Int64 = 3000

    /// Dossier des `claude -p` lancés par l'app (moteur LLM, test de fusion) : leurs processus ne sont pas des
    /// sessions de l'utilisateur (§7.4), ni eux ni leurs sous-dossiers.
    public var excludedCwd: String?

    public init(db: DatabasePool) { self.db = db }

    func isExcluded(_ cwd: String?) -> Bool {
        guard let ex = excludedCwd, let c = cwd.map(normalizeCwd) else { return false }
        return c == ex || c.hasPrefix(ex + "/")
    }

    /// Retire les lignes de session vides créées par ces processus avant que l'exclusion existe.
    public func purgeExcluded() {
        guard let ex = excludedCwd else { return }
        _ = try? db.write { db in
            try db.execute(sql: """
                DELETE FROM sessions WHERE message_count=0 AND id NOT IN (SELECT session_id FROM session_copies)
                  AND project_id IN (SELECT id FROM projects WHERE cwd=? OR cwd LIKE ?)
                """, arguments: [ex, ex + "/%"])
        }
    }

    public func start(interval: TimeInterval = 5) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: interval, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.refresh() }
        t.resume()
        timer = t
    }

    public func refreshSoon() { queue.async { self.refresh() } }

    public func snapshot() -> [LiveSession] {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func tabs() -> [ITerm.Tab] {
        lock.lock(); defer { lock.unlock() }
        return currentTabs
    }

    public func refreshNow() -> [LiveSession] {
        queue.sync { refresh() }
        return snapshot()
    }

    /// Dernière activité CPU vue pour ce processus (ms), ou nil si jamais observée.
    public func cpuActiveAt(pid: Int32, startSec: Int) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        let a = cpuSeen["\(pid):\(startSec)"]?.activeAt
        return a == 0 ? nil : a
    }

    /// Relit les onglets quand les terminaux des sessions ont changé, ou après 30 s ; jamais deux lectures à la fois.
    func scheduleTabsIfNeeded(ttyKey: String, now: Int64) {
        lock.lock()
        let due = !tabsInFlight && (ttyKey != tabsTTYKey || now - tabsReadAt >= Self.tabsMaxAgeMs)
        if due { tabsInFlight = true; tabsTTYKey = ttyKey }
        lock.unlock()
        guard due else { return }
        tabsQueue.async { [self] in
            var read: [TerminalKind: [ITerm.Tab]] = [:]
            for driver in [iterm, terminal].compactMap({ $0 }) {
                // nil : terminal illisible pour l'instant, sa liste précédente reste.
                guard var part = driver.sessionsIfAllowed() else { continue }
                // Numéro de fenêtre stable (rang de l'identifiant AppleScript, par terminal), comme le CLI.
                let windowIDs = Array(Set(part.map(\.window))).sorted()
                for i in part.indices { part[i].window = (windowIDs.firstIndex(of: part[i].window) ?? 0) + 1 }
                read[driver.kind] = part
            }
            lock.lock()
            let before = currentTabs
            for (k, v) in read { tabsByKind[k] = v }
            currentTabs = TerminalKind.allCases.flatMap { tabsByKind[$0] ?? [] }
            let changed = currentTabs != before
            tabsInFlight = false
            tabsReadAt = nowMs()
            lock.unlock()
            // Les onglets nommés dans `live_processes` suivent au relevé suivant, tout de suite s'ils ont changé.
            if changed { refreshSoon() }
        }
    }

    public func live(sessionID: String) -> LiveSession? {
        snapshot().first { $0.entry.sessionId == sessionID }
    }

    /// Applique aux sessions vivantes ce que les hooks en savent : une attente signalée par un hook (Notification,
    /// PreToolUse d'une question) passe dans le statut tant que le registre n'a pas changé après elle.
    static func overlayHooks(_ live: inout [LiveSession], _ states: [String: HookState]) {
        for i in live.indices {
            guard let h = states[live[i].entry.sessionId] else { continue }
            live[i].hook = h
            let e = live[i].entry
            if e.status != "waiting", let w = HookOverlay.waiting(status: e.status, waitingFor: e.waitingFor, statusUpdatedAt: e.statusUpdatedAt, hook: h) {
                live[i].entry.status = "waiting"
                live[i].entry.waitingFor = w.what
                live[i].entry.statusUpdatedAt = w.since
            }
        }
    }

    /// Lecture du premier plan en cours (une à la fois, sur la file des onglets).
    var focusInFlight = false

    /// Un tour fini n'est « non lu » que jusqu'à ce que l'onglet passe au premier plan. Quand une session non lue
    /// existe et qu'un terminal est l'application de devant, le démon regarde quel onglet est devant (un script
    /// court, sans demande d'autorisation) et note le passage. Rien n'est lu tant qu'aucune session n'est non lue.
    func trackFocus(_ live: [LiveSession]) {
        // Toutes les 10 s : un passage plus bref devant l'onglet ne compte pas comme une lecture.
        guard tick % 2 == 0 else { return }
        let unread = live.filter { $0.hook?.unread == true && $0.tty != nil }
        guard !unread.isEmpty else { return }
        lock.lock()
        let busy = focusInFlight
        if !busy { focusInFlight = true }
        lock.unlock()
        guard !busy else { return }
        tabsQueue.async { [self] in
            defer { lock.withLock { focusInFlight = false } }
            guard let tty = frontTTY(), let s = unread.first(where: { $0.tty == tty }) else { return }
            if (try? db.write({ db in
                try db.execute(sql: "UPDATE session_hooks SET focused_at=? WHERE session_id=?", arguments: [nowMs(), s.entry.sessionId])
            })) != nil {
                onChange?(["session_hooks"])
            }
        }
    }

    /// tty de l'onglet au premier plan, dans iTerm ou dans Terminal.
    public func frontTTY() -> String? {
        for driver in [iterm, terminal].compactMap({ $0 }) {
            if let t = driver.frontTTY() { return t }
        }
        return nil
    }

    func refresh() {
        tick += 1
        guard let profiles = try? db.read({ try ProfileRow.fetchAll($0) }) else { return }
        var live = Registry.live(profiles: profiles).filter { !isExcluded($0.entry.cwd) }
        let hookStates = (try? db.read { db in
            try HookState.fetchAll(db, keys: live.map(\.entry.sessionId))
        }) ?? []
        Self.overlayHooks(&live, Dictionary(hookStates.map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a }))
        let now = nowMs()
        scheduleTabsIfNeeded(ttyKey: live.compactMap(\.tty).sorted().joined(separator: ","), now: now)
        let tabs = self.tabs()
        let byTTY = Dictionary(tabs.compactMap { t in t.tty.map { ($0, t) } }, uniquingKeysWith: { a, _ in a })
        lock.lock()
        current = live
        var seen: [String: (cpuMs: Int64, at: Int64, activeAt: Int64)] = [:]
        for s in live {
            let k = "\(s.entry.pid):\(s.startSec)"
            if var prev = cpuSeen[k] {
                if now - prev.at >= 60_000 {
                    if s.cpuMs - prev.cpuMs > Self.cpuActiveDeltaMs { prev.activeAt = now }
                    prev.cpuMs = s.cpuMs; prev.at = now
                }
                seen[k] = prev
            } else {
                seen[k] = (s.cpuMs, now, 0)
            }
        }
        cpuSeen = seen
        lock.unlock()
        // Découverte de profils par CLAUDE_CONFIG_DIR, toutes les minutes environ.
        if tick % 12 == 1 { onConfigDirsSeen?(Registry.configDirsInUse()) }
        let sig = live.map { "\($0.entry.pid):\($0.entry.sessionId):\($0.entry.status ?? ""):\($0.entry.waitingFor ?? ""):\($0.memory / 50_000_000):\($0.tty.flatMap { byTTY[$0]?.id } ?? "")" }
            .sorted().joined(separator: "|")
        var woke: [String] = []
        do {
            try db.write { db in
                try db.execute(sql: "DELETE FROM live_processes")
                // Copies de « Demander à cette session… » (`claude -p` le temps d'une question) : ni vivantes ni listées.
                let forks = Set(try String.fetchAll(db, sql: "SELECT fork_id FROM ask_forks"))
                for s in live where !forks.contains(s.entry.sessionId) {
                    let tab = s.tty.flatMap { byTTY[$0] }
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO live_processes(pid, proc_start, session_id, profile_id, status, name, tty, cwd, version,
                          iterm_session_id, iterm_window, iterm_tab, rss_bytes, children_rss_bytes, cpu_time_ms, seen_at, waiting_for, status_since)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """, arguments: [s.entry.pid, s.startSec, s.entry.sessionId, s.profileID, s.entry.status, s.entry.name,
                                         s.tty, s.entry.cwd.map(normalizeCwd), s.entry.version, tab?.id, tab?.window, tab?.tab,
                                         s.memory, s.childrenMemory, s.cpuMs, now,
                                         s.entry.status == "waiting" ? (s.entry.waitingFor ?? "input needed") : nil,
                                         s.entry.statusUpdatedAt])
                    // Une session vivante sans transcript encore ingéré apparaît quand même.
                    var projectID: Int64?
                    if let cwd = s.entry.cwd {
                        try db.execute(sql: "INSERT INTO projects(cwd) VALUES(?) ON CONFLICT(cwd) DO NOTHING", arguments: [normalizeCwd(cwd)])
                        projectID = try Int64.fetchOne(db, sql: "SELECT id FROM projects WHERE cwd=?", arguments: [normalizeCwd(cwd)])
                    }
                    try db.execute(sql: """
                        INSERT INTO sessions(id, project_id, cwd, started_at) VALUES(?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET project_id=COALESCE(sessions.project_id, excluded.project_id),
                          cwd=COALESCE(sessions.cwd, excluded.cwd)
                        """, arguments: [s.entry.sessionId, projectID, s.entry.cwd.map(normalizeCwd), Int64(s.startSec) * 1000])
                }
                // Une session endormie qui tourne de nouveau n'est plus endormie. Le délai de 10 s couvre
                // l'arrêt en cours (l'état est écrit avant le signal).
                let asleep = try Row.fetchAll(db, sql: "SELECT session_id, slept_at FROM sleep_states")
                let liveIDs = Set(live.map(\.entry.sessionId))
                for r in asleep {
                    let sid: String = r["session_id"]
                    let at: Int64 = r["slept_at"] ?? 0
                    if liveIDs.contains(sid), let s = live.first(where: { $0.entry.sessionId == sid }),
                       Int64(s.startSec) * 1000 > at - 1000, now - at > 10_000 {
                        try db.execute(sql: "DELETE FROM sleep_states WHERE session_id=?", arguments: [sid])
                        woke.append(sid)
                    }
                }
            }
        } catch {
            AgtLog.shared.error("état vivant : \(error)")
            return
        }
        if !woke.isEmpty { onWoke?(woke) }
        onSnapshot?(live)
        trackFocus(live)
        if now - perf.lastAt >= PerfSampler.interval {
            let forks = Set((try? db.read { try String.fetchAll($0, sql: "SELECT fork_id FROM ask_forks") }) ?? [])
            // Pas d'événement : la vue Performance relit ses mesures d'elle-même, sans recharger toute l'app.
            perf.sample(live, skip: forks, db: db, now: now)
        }
        if sig != lastSignature || !woke.isEmpty {
            lastSignature = sig
            onChange?(woke.isEmpty ? ["live_processes"] : ["live_processes", "sleep_states"])
        }
    }
}
