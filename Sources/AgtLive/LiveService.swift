import AgtCore
import Foundation
import GRDB

/// Live state (spec §5.1): every 5 s and on every event on `sessions/`, the
/// `live_processes` table is recomputed from the registry, the processes and iTerm.
public final class LiveService: @unchecked Sendable {
    public let db: DatabasePool
    let queue = DispatchQueue(label: "agcod.live", qos: .utility)
    var timer: DispatchSourceTimer?
    var lastSignature = ""
    var current: [LiveSession] = []
    /// Open opencode sessions, never mixed with Claude Code's (`OpenCodeLive`).
    var openCode: [OpenCodeLive.Open] = []
    /// opencode's data folder, nil to leave opencode out.
    public var openCodeDir: String?
    var openCodeError: String?
    var currentTabs: [ITerm.Tab] = []
    /// List of the terminals' tabs, read through AppleScript on its own queue: the process scan (every
    /// 5 s, and `refreshNow` from requests) never waits for a slow terminal or a permission check.
    let tabsQueue = DispatchQueue(label: "agcod.live.tabs", qos: .utility)
    var tabsByKind: [TerminalKind: [ITerm.Tab]] = [:]
    var tabsInFlight = false
    var tabsReadAt: Int64 = 0
    var tabsTTYKey = ""
    /// Tab reread with no change in the sessions' terminals: the list only serves to name the tab
    /// of a session (view, bring to front), and each read queries the terminal through Apple Events.
    static let tabsMaxAgeMs: Int64 = 30_000
    /// Delay before the confirming read when a session just lost its tab (see `TabWatch`).
    static let tabsRecheckMs: Int64 = 5_000
    /// Sessions whose tab was closed while their process runs on; guarded by `lock`.
    var tabWatch = TabWatch()
    /// When the terminal reported each session's tab closed (process key → ms): a tab read started before that
    /// instant still lists the tab, and must not make the session live again.
    var closedByTerminalAt: [String: Int64] = [:]
    /// Every session found by the last scan, tab-closed ones included: what `tabWatch` reasons about.
    var scanned: [(key: String, tty: String?)] = []
    public var iterm: ITerm?
    /// macOS Terminal, read in addition to iTerm: a session can run in either.
    public var terminal: ITerm?
    public var onChange: (([String]) -> Void)?
    /// Profiles discovered through the process environment (CLAUDE_CONFIG_DIR).
    public var onConfigDirsSeen: ((Set<String>) -> Void)?
    /// Sleeping sessions running again (resumed by hand or by `wake`).
    public var onWoke: (([String]) -> Void)?
    /// Sessions their user has just closed (`CloseWatch`).
    public var onClosed: (([LiveSession]) -> Void)?
    var closeWatch = CloseWatch()
    /// Closed ones not told yet: a scan that could not write its result tells them at the next one.
    var closedToTell: [LiveSession] = []
    /// Sessions whose tab was closed while their process runs on; guarded by `lock`.
    var tabless: [LiveSession] = []
    /// Called after each refresh with the live sessions it found (outbound events, `EventHub`).
    public var onSnapshot: (([LiveSession]) -> Void)?
    var tick = 0
    let lock = NSLock()
    /// Performance view measurements, one per minute.
    let perf = PerfSampler()
    /// What closed sessions left running, fed by each scan with its process table.
    public let leftovers = LeftoverTracker()
    /// Last instant the process used a noticeable amount of CPU, per (pid, start).
    var cpuSeen: [String: (cpuMs: Int64, at: Int64, activeAt: Int64)] = [:]
    /// Activity threshold: more than 3 s of CPU since the previous sample taken at least 60 s earlier.
    static let cpuActiveDeltaMs: Int64 = 3000

    /// Folder of the `claude -p` runs started by the app (LLM engine, merge test): their processes are not
    /// user sessions (§7.4), nor are their subfolders.
    public var excludedCwd: String?

    public init(db: DatabasePool) { self.db = db }

    func isExcluded(_ cwd: String?) -> Bool {
        guard let ex = excludedCwd, let c = cwd.map(normalizeCwd) else { return false }
        return c == ex || c.hasPrefix(ex + "/")
    }

    /// Removes the empty session rows created by these processes before the exclusion existed.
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

    /// iTerm2's layout changed (`ITermSessionEvents`): `present` holds the id (AppleScript `unique id`) of every
    /// session still in a tab. A session whose tab left the layout is closed at once, even while iTerm2 keeps its
    /// process for Undo Close. A session that appeared (new tab, Undo Close) gets the tabs read on the next scan,
    /// rather than within 30 s, so a revived session is live again and a new tab gets its name.
    public func terminalLayoutChanged(present: Set<String>) {
        queue.async { [self] in
            lock.lock()
            let known = tabsByKind[.iterm] ?? []
            let gone = known.filter { !present.contains($0.id) }
            let appeared = !present.subtracting(known.map(\.id)).isEmpty
            let goneTTYs = Set(gone.compactMap(\.tty))
            let keys = scanned.filter { $0.tty.map(goneTTYs.contains) ?? false }.map(\.key)
            if !keys.isEmpty {
                tabWatch.markClosed(keys, kind: .iterm)
                let now = nowMs()
                for k in keys { closedByTerminalAt[k] = now }
            }
            if !gone.isEmpty {
                tabsByKind[.iterm] = known.filter { present.contains($0.id) }
                currentTabs.removeAll { $0.kind == .iterm && !present.contains($0.id) }
            }
            if appeared { tabsReadAt = 0 }
            lock.unlock()
            if !keys.isEmpty || appeared { refresh() }
        }
    }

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

    /// Last CPU activity seen for this process (ms), or nil if never observed.
    public func cpuActiveAt(pid: Int32, startSec: Int) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        let a = cpuSeen["\(pid):\(startSec)"]?.activeAt
        return a == 0 ? nil : a
    }

    /// Open opencode session `id`: only its tab can be reached.
    public func openCode(sessionID id: String) -> OpenCodeLive.Open? {
        lock.lock(); defer { lock.unlock() }
        return openCode.first { $0.session.id == id }
    }

    static func processKey(_ p: OpenCodeLive.Process) -> String { "\(p.pid):\(p.startSec)" }

    /// opencode windows open in a terminal and the session each one shows.
    func readOpenCode(_ table: [Processes.Info]) -> [OpenCodeLive.Open] {
        guard let dir = openCodeDir else { return [] }
        let found = OpenCodeLive.processes(table)
        guard !found.isEmpty else { return [] }
        let names = Dictionary(tabs().compactMap { t in t.tty.map { ($0, t.name) } }, uniquingKeysWith: { a, _ in a })
        do {
            let sessions = try OpenCodeLive.sessions(databasePath: OpenCode.databasePath(dataDir: dir))
            openCodeError = nil
            return OpenCodeLive.match(found, sessions: sessions) { names[$0] ?? nil }.filter { !isExcluded($0.session.directory) }
        } catch {
            // Busy for a moment: what the last scan found still holds for the processes that run.
            if openCodeError != "\(error)" { AgtLog.shared.error("opencode, open sessions: \(error)"); openCodeError = "\(error)" }
            return lock.withLock { openCode }.filter { found.contains($0.process) }
        }
    }

    static func processKey(_ s: LiveSession) -> String { "\(s.entry.pid):\(s.startSec)" }

    /// Rereads the tabs when the sessions' terminals have changed, or after 30 s; never two reads at once.
    func scheduleTabsIfNeeded(ttyKey: String, now: Int64) {
        lock.lock()
        let due = !tabsInFlight && (ttyKey != tabsTTYKey || now - tabsReadAt >= Self.tabsMaxAgeMs)
        if due { tabsInFlight = true; tabsTTYKey = ttyKey }
        lock.unlock()
        guard due else { return }
        tabsQueue.async { [self] in
            let readStartedAt = nowMs()
            var read: [TerminalKind: [ITerm.Tab]] = [:]
            var complete: [TerminalKind: Set<String>] = [:]
            for driver in [iterm, terminal].compactMap({ $0 }) {
                // nil: terminal unreadable for now, its previous list stays.
                guard let r = driver.readTabs() else { continue }
                var part = r.tabs
                if r.complete { complete[driver.kind] = Set(part.compactMap(\.tty)) }
                // Stable window number (rank of the AppleScript id, per terminal), like the CLI.
                let windowIDs = Array(Set(part.map(\.window))).sorted()
                for i in part.indices { part[i].window = (windowIDs.firstIndex(of: part[i].window) ?? 0) + 1 }
                read[driver.kind] = part
            }
            lock.lock()
            let before = currentTabs
            for (k, v) in read { tabsByKind[k] = v }
            currentTabs = TerminalKind.allCases.flatMap { tabsByKind[$0] ?? [] }
            let changed = currentTabs != before
            let closedBefore = tabWatch.closed
            var pending = tabWatch.update(sessions: scanned, reads: complete)
            let alive = Set(scanned.map(\.key))
            closedByTerminalAt = closedByTerminalAt.filter { alive.contains($0.key) }
            // Closed after this read started: the read still saw the tab. Only a read started later can revive it.
            let stale = closedByTerminalAt.filter { $0.value >= readStartedAt }.map(\.key)
            if !stale.isEmpty { tabWatch.markClosed(stale, kind: .iterm); pending = false }
            let closedChanged = tabWatch.closed != closedBefore
            tabsInFlight = false
            tabsReadAt = nowMs()
            // A session just lost its tab: read again soon to confirm, instead of after the usual 30 s.
            if pending { tabsReadAt -= Self.tabsMaxAgeMs - Self.tabsRecheckMs }
            lock.unlock()
            // Tabs named in `live_processes` follow on the next scan, right away if they changed.
            if changed || closedChanged { refreshSoon() }
        }
    }

    /// Session whose tab was closed and whose process still runs (Undo Close).
    public func tabless(sessionID: String) -> LiveSession? {
        lock.withLock { tabless.first { $0.entry.sessionId == sessionID } }
    }

    public func live(sessionID: String) -> LiveSession? {
        snapshot().first { $0.entry.sessionId == sessionID }
    }

    /// Background session displayed by the terminal of `sessionID`, when that session was sent to the background.
    public func backgroundSession(displayedBy sessionID: String) -> String? {
        snapshot().first { $0.viewer?.sessionID == sessionID }?.entry.sessionId
    }

    /// Applies to live sessions what the hooks know about them: a wait reported by a hook (Notification,
    /// PreToolUse of a question) goes into the status as long as the registry has not changed after it.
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

    /// Frontmost read in progress (one at a time, on the tabs queue).
    var focusInFlight = false

    /// What iTerm2 has in front of the user (guarded by `lock`).
    private var shown = ITermSessionEvents.Shown.unknown
    /// Time spent on a tab before its finished turn counts as read: tabs crossed on the way to another one stay unread.
    public static let readAfter: TimeInterval = 1

    /// iTerm2 shows something else (`ITermSessionEvents.onShown`). Still there after `readAfter`: the turn is read.
    public func terminalShows(_ s: ITermSessionEvents.Shown) {
        lock.withLock { shown = s }
        guard case .session = s else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.readAfter) { [weak self] in
            guard let self, self.lock.withLock({ self.shown }) == s, let id = self.shownSession() else { return }
            self.markRead(id)
        }
    }

    /// Claude Code session on screen in iTerm2, nil when another application is in front or iTerm2's events are off.
    public func shownSession() -> String? {
        guard case .session(let id) = lock.withLock({ shown }) else { return nil }
        return session(inTerminal: id)
    }

    /// Claude Code session running in iTerm2 session `id` (AppleScript `unique id`).
    public func session(inTerminal id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let tty = currentTabs.first(where: { $0.id == id })?.tty else { return nil }
        return current.first { $0.shownTTY == tty }?.entry.sessionId ?? openCode.first { $0.process.tty == tty }?.session.id
    }

    /// Records the visit, only if a finished turn was waiting for it.
    func markRead(_ id: String) {
        let changed = try? db.write { db -> Bool in
            try db.execute(sql: """
                UPDATE session_hooks SET focused_at=? WHERE session_id=?
                AND stop_at > max(COALESCE(focused_at, 0), COALESCE(prompt_at, 0))
                """, arguments: [nowMs(), id])
            return db.changesCount > 0
        }
        if changed == true { onChange?(["session_hooks"]) }
    }

    /// A finished turn is "unread" only until its tab comes to the front. iTerm2's events say it at once
    /// (`terminalShows`); this pass covers Terminal, iTerm2 without its API, and a session found in its tab after the
    /// tab came to the front. Nothing is read while no session is unread.
    func trackFocus(_ live: [LiveSession]) {
        guard tick % 2 == 0 else { return }
        let unread = live.filter { $0.hook?.unread == true && $0.shownTTY != nil }
        guard !unread.isEmpty else { return }
        lock.lock()
        let busy = focusInFlight
        if !busy { focusInFlight = true }
        lock.unlock()
        guard !busy else { return }
        tabsQueue.async { [self] in
            defer { lock.withLock { focusInFlight = false } }
            guard let tty = frontTTY(), let s = unread.first(where: { $0.shownTTY == tty }) else { return }
            markRead(s.entry.sessionId)
        }
    }

    /// tty of the frontmost tab, in iTerm or in Terminal. iTerm2 is only asked (a script) while its events are off.
    public func frontTTY() -> String? {
        let shown = lock.withLock { self.shown }
        if case .session(let id) = shown { return tabs().first { $0.id == id }?.tty }
        for driver in [shown == .unknown ? iterm : nil, terminal].compactMap({ $0 }) {
            if let t = driver.frontTTY() { return t }
        }
        return nil
    }

    func refresh() {
        tick += 1
        guard let every = try? db.read({ try ProfileRow.fetchAll($0) }) else { return }
        let profiles = every.filter { $0.agent == "claude-code" }
        let openCodeProfile = every.first { $0.agent == OpenCode.agent && $0.enabled }?.id
        let table = Processes.all()
        let all = Registry.live(profiles: profiles, table: table)
        leftovers.observe(table: table, sessions: all)
        var live = all.filter { !isExcluded($0.entry.cwd) }
        let hookStates = (try? db.read { db in
            try HookState.fetchAll(db, keys: live.map(\.entry.sessionId))
        }) ?? []
        Self.overlayHooks(&live, Dictionary(hookStates.map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a }))
        let now = nowMs()
        var windows = openCodeProfile == nil ? [] : readOpenCode(table)
        scheduleTabsIfNeeded(ttyKey: (live.compactMap(\.tty) + windows.map(\.process.tty)).sorted().joined(separator: ","), now: now)
        // A session whose tab was closed is not live for anyone: iTerm keeps its process for the undo-close timeout.
        // Still counted in the Performance view, since it still holds its memory.
        lock.lock()
        scanned = live.map { (Self.processKey($0), $0.tty) } + windows.map { (Self.processKey($0.process), $0.process.tty) }
        let tabClosed = tabWatch.closed
        lock.unlock()
        closedToTell += closeWatch.update(running: live, tabClosed: tabClosed)
        let orphans = live.filter { tabClosed.contains(Self.processKey($0)) }
        if !orphans.isEmpty { live.removeAll { tabClosed.contains(Self.processKey($0)) } }
        windows.removeAll { tabClosed.contains(Self.processKey($0.process)) }
        // After the closed tabs: once its terminal is closed, a background session goes on with no viewer.
        let folded = ParkedSessions.fold(live)
        live = folded.live
        let tabs = self.tabs()
        let byTTY = Dictionary(tabs.compactMap { t in t.tty.map { ($0, t) } }, uniquingKeysWith: { a, _ in a })
        lock.lock()
        current = live
        tabless = orphans
        openCode = windows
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
        // Profile discovery through CLAUDE_CONFIG_DIR, about every minute.
        if tick % 12 == 1 { onConfigDirsSeen?(Registry.configDirsInUse()) }
        let sig = live.map { "\($0.entry.pid):\($0.entry.sessionId):\($0.entry.status ?? ""):\($0.entry.waitingFor ?? ""):\($0.memory / 50_000_000):\($0.shownTTY.flatMap { byTTY[$0]?.id } ?? "")" }
            .sorted().joined(separator: "|")
            + windows.map { "|\($0.process.pid):\($0.session.id):\($0.status?.value ?? ""):\(byTTY[$0.process.tty]?.id ?? "")" }.joined()
        var woke: [String] = [], released = 0
        do {
            try db.write { db in
                let running = try SessionEnds.running(db)
                try db.execute(sql: "DELETE FROM live_processes")
                // Copies made by "Demander à cette session…" (`claude -p` for the length of a question): neither live nor listed.
                let forks = Set(try String.fetchAll(db, sql: "SELECT fork_id FROM ask_forks"))
                for s in live where !forks.contains(s.entry.sessionId) {
                    let tab = s.shownTTY.flatMap { byTTY[$0] }
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO live_processes(pid, proc_start, session_id, profile_id, status, name, tty, cwd, version,
                          iterm_session_id, iterm_window, iterm_tab, rss_bytes, children_rss_bytes, cpu_time_ms, seen_at, waiting_for, status_since)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """, arguments: [s.entry.pid, s.startSec, s.entry.sessionId, s.profileID, s.entry.status, s.entry.name,
                                         s.shownTTY, s.entry.cwd.map(normalizeCwd), s.entry.version, tab?.id, tab?.window, tab?.tab,
                                         s.memory, s.childrenMemory, s.cpuMs, now,
                                         s.entry.status == "waiting" ? (s.entry.waitingFor ?? "input needed") : nil,
                                         s.entry.statusUpdatedAt])
                    // A live session with no transcript ingested yet shows up anyway.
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
                for w in windows {
                    let p = w.process, tab = byTTY[p.tty], usage = Processes.usage(p.pid)
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO live_processes(pid, proc_start, session_id, profile_id, status, tty, cwd,
                          iterm_session_id, iterm_window, iterm_tab, rss_bytes, children_rss_bytes, cpu_time_ms, seen_at, status_since)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,0,?,?,?)
                        """, arguments: [p.pid, p.startSec, w.session.id, openCodeProfile, w.status?.value, p.tty, w.session.directory,
                                         tab?.id, tab?.window, tab?.tab, usage?.footprint ?? 0, usage?.cpuMs ?? 0, now, w.status?.since])
                }
                try SessionEnds.record(db, before: running, now: now)
                released = try SessionArchive.release(db)
                // A sleeping session running again is no longer asleep. The 10 s delay covers
                // the stop in progress (the state is written before the signal).
                let asleep = try Row.fetchAll(db, sql: "SELECT session_id, slept_at FROM sleep_states")
                // Closed by the user and kept for a wake-up: nothing of ours is stopping it, and Undo Close brings the
                // same process back.
                let kept = Set(try ScheduledWake.plans(db).filter { $0.closed == true }.map(\.session))
                let liveIDs = Set(live.map(\.entry.sessionId))
                for r in asleep {
                    let sid: String = r["session_id"]
                    let at: Int64 = r["slept_at"] ?? 0
                    if liveIDs.contains(sid), let s = live.first(where: { $0.entry.sessionId == sid }),
                       kept.contains(sid) || (Int64(s.startSec) * 1000 > at - 1000 && now - at > 10_000) {
                        try db.execute(sql: "DELETE FROM sleep_states WHERE session_id=?", arguments: [sid])
                        if !kept.contains(sid) { try SleepHistory.record(db, sessionID: sid, event: .wake, at: now) }
                        woke.append(sid)
                    }
                }
            }
        } catch {
            AgtLog.shared.error("état vivant : \(error)")
            return
        }
        // About every minute, the first time on the first scan, which says what is running.
        if tick % 12 == 1, let n = try? SessionEnds.fill(db, now: now), n > 0 { onChange?(["sessions"]) }
        if released > 0 { onChange?(["sessions"]) }
        if !woke.isEmpty { onWoke?(woke) }
        onSnapshot?(live)
        if !closedToTell.isEmpty {
            onClosed?(closedToTell)
            closedToTell = []
        }
        trackFocus(live)
        if now - perf.lastAt >= PerfSampler.interval {
            let forks = Set((try? db.read { try String.fetchAll($0, sql: "SELECT fork_id FROM ask_forks") }) ?? [])
            // No event: the Performance view rereads its measurements on its own, without reloading the whole app.
            perf.sample(live + orphans + folded.hidden, skip: forks, db: db, now: now)
        }
        if sig != lastSignature || !woke.isEmpty {
            lastSignature = sig
            onChange?(woke.isEmpty ? ["live_processes"] : ["live_processes", "sleep_states"])
        }
    }
}
