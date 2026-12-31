import AgtCore
import AgtLive
import Darwin
import Foundation
import GRDB

/// Lifecycle actions (spec §5.2): open, sleep, wake, keep. Same code for the app, the CLI and the skills.
/// The stop logic is ported from `ccsleep`; its pitfalls (reused PID, record written before the
/// signal, running command, terminal to restore) are carried over as is.
public final class Lifecycle: @unchecked Sendable {
    public let db: DatabasePool
    public let live: LiveService
    /// Brings an iTerm2 session (its `unique id`) to the front through iTerm2's API; false when it could not.
    public var activateITermSession: ((String) -> Bool)?
    public let iterm: ITerm
    /// macOS Terminal, for those without iTerm.
    public let terminal: ITerm
    /// Terminal for new tabs (`terminal.app` setting, iTerm by default if installed).
    public var preferred: () -> TerminalKind = { TerminalKind.resolve(nil) }
    public let legacy: LegacyState
    public var onChange: ([String]) -> Void = { _ in }
    /// User notification (title, text, session): relayed to the app, otherwise shown through AppleScript.
    public var onNotify: (String, String, String?) -> Void = { _, _, _ in }
    /// Brings the copy of a session in a profile up to date (`Transfer.bring`), before `conform` resumes it there.
    public var bringCopy: ((String, String) throws -> Void)?

    /// Delays: SIGTERM, SIGKILL, grace period for children. An idle Claude Code exits within a second of SIGTERM;
    /// when it does not, it did not either after 30 s (9 manual sleeps out of 27 until 2026-12-11, all ended by
    /// SIGKILL), so waiting longer only kept the user waiting.
    public var stopTimeout: TimeInterval = 8
    public var killTimeout: TimeInterval = 5
    public var childGrace: TimeInterval = 3
    let watchQueue = DispatchQueue(label: "agcod.sleep-watch", attributes: .concurrent)

    public init(db: DatabasePool, live: LiveService, iterm: ITerm, terminal: ITerm = ITerm(kind: .terminal),
                legacy: LegacyState = LegacyState()) {
        self.db = db; self.live = live; self.iterm = iterm; self.terminal = terminal; self.legacy = legacy
    }

    public func driver(_ kind: TerminalKind) -> ITerm { kind == .iterm ? iterm : terminal }

    // MARK: Cible

    public struct Target: Sendable {
        public var id: String
        public var cwd: String?
        public var profileID: Int64
        public var configDir: String
        public var profileLabel: String
        public var transcript: String?
        public var title: String
        public var lastMessageAt: Int64?
        public var pinned: Bool
        /// Model asked for by a restart that is still waiting in the tab (`storedModel`).
        public var model: String?
        /// Set by `conform` only: a session that resumes as it was takes the default of its profile.
        public var effort: String?
        public var resumeCommand: String {
            Lifecycle.resume(Queries.resumeCommand(sessionID: id, configDir: configDir, cwd: cwd), model: model, effort: effort)
        }
    }

    /// Resume command that starts on `model`, when one was asked for.
    public static func resume(_ command: String, model: String?, effort: String? = nil) -> String {
        command + CurrentSetup.suffix(model: model, effort: effort)
    }

    /// The target as the current setup wants it (`CurrentSetup`): account, model, effort. `accountChosen`: the user named
    /// the account, only the rest follows. `asIs`: nothing follows. The account's copy is brought up to date first; when it
    /// cannot be, the session resumes where it was rather than not at all.
    public func conform(_ t: Target, accountChosen: Bool = false, asIs: Bool = false) -> Target {
        guard !asIs, let plan = (try? db.read({ try ResumeSetup.plan($0, sessionID: t.id, from: t.profileID) })) ?? nil else { return t }
        var out = t
        if let a = plan.account, !accountChosen {
            do {
                guard let bringCopy else { throw AgtError.refused("no copy handler") }
                try bringCopy(t.id, a.configDir)
                let moved = try target(t.id, configDir: a.configDir)
                try checkResumable(moved)
                out = moved
            } catch {
                AgtLog.shared.info("resume \(t.id.prefix(8)): stays on \(t.profileLabel), its copy on \(a.label) failed: \(error)")
                onNotify(L(format: "Session resumed on %@", t.profileLabel), L(format: "%@: it could not be copied to %@ (%@).", t.title, a.label, "\(error)"), t.id)
            }
        }
        // A model asked for by a restart still waiting in the tab wins over the general choice.
        out.model = t.model ?? plan.model
        out.effort = plan.effort
        return out
    }

    /// Model at the end of a stored resume command. Every wake-up regenerates its command: this is what it takes
    /// from the stored one.
    static func storedModel(in command: String?) -> String? {
        guard let command, let r = command.range(of: " --model ", options: .backwards) else { return nil }
        let model = command[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        return Transfer.isModelArgument(model) ? model : nil
    }

    /// Session to act on: profile of the live process if there is one, otherwise `Queries.resumeProfile` (where it
    /// was put to sleep, else its most complete copy). `configDir` forces a profile: its copy, indexed or found on
    /// disk (a copy just made by `Transfer.move` is not indexed yet).
    public func target(_ id: String, configDir forced: String? = nil) throws -> Target {
        let liveProfile = live.live(sessionID: id)?.profileID
        return try db.read { db in
            guard let s = try Row.fetchOne(db, sql: "SELECT * FROM sessions WHERE id=? AND deleted_at IS NULL", arguments: [id]) else {
                throw AgtError.notFound(L(format: "unknown session %@", id))
            }
            let copies = try Row.fetchAll(db, sql: """
                SELECT c.transcript_path, c.size, c.state, p.id AS pid, p.config_dir, p.label FROM session_copies c
                JOIN profiles p ON p.id=c.profile_id
                WHERE c.session_id=? AND c.is_subagent=0
                ORDER BY (c.state IS 'gone'), c.uuid_count DESC, coalesce(c.last_ingested_at, 0) DESC, c.id
                """, arguments: [id])
            let summary = try Queries.summary(db, id: id)
            let cwd: String? = s["cwd"] ?? summary?.project
            let model = Self.storedModel(in: try String.fetchOne(db, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [id]))
            func make(_ pid: Int64, _ dir: String, _ label: String?, _ path: String?) -> Target {
                Target(id: id, cwd: cwd, profileID: pid, configDir: dir, profileLabel: ResumeProfile.label(label, configDir: dir),
                       transcript: path, title: summary?.title ?? id, lastMessageAt: s["last_message_at"],
                       pinned: (s["pinned"] as Int64? ?? 0) != 0, model: model)
            }
            if let forced {
                guard let p = try Row.fetchOne(db, sql: "SELECT id, config_dir, label FROM profiles WHERE config_dir=?", arguments: [forced]) else {
                    throw AgtError.notFound(L(format: "unknown profile %@", forced))
                }
                let indexed = copies.first { ($0["pid"] as Int64) == (p["id"] as Int64) && ($0["state"] as String?) != "gone" }
                let path: String? = indexed?["transcript_path"] ?? Self.transcriptOnDisk(id, configDir: forced)
                return make(p["id"], forced, p["label"], path)
            }
            let preferred = try liveProfile ?? Queries.resumeProfile(db, sessionID: id)?.profileID
            let chosen = copies.first { preferred != nil && ($0["pid"] as Int64) == preferred && ($0["state"] as String?) != "gone" } ?? copies.first
            if let chosen {
                let path: String? = (chosen["state"] as String?) == "gone" ? nil : chosen["transcript_path"]
                return make(chosen["pid"], chosen["config_dir"], chosen["label"], path)
            }
            if let lp = liveProfile, let p = try Row.fetchOne(db, sql: "SELECT * FROM profiles WHERE id=?", arguments: [lp]) {
                return make(lp, p["config_dir"], p["label"], nil)
            }
            throw AgtError.refused(L(format: "session %@ has no known transcript", id))
        }
    }

    /// Transcript a running session writes to: the one of its own profile, even when it is too recent to be indexed or
    /// has a copy in another profile.
    public func transcript(of l: LiveSession) -> String? {
        Self.transcriptOnDisk(l.entry.sessionId, configDir: l.configDir) ?? (try? target(l.entry.sessionId))?.transcript
    }

    /// `<configDir>/projects/<folder>/<id>.jsonl`, the folder being encoded by Claude Code: searched, not re-encoded.
    static func transcriptOnDisk(_ id: String, configDir: String) -> String? {
        let projects = (configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(atPath: projects)) ?? [] {
            let p = (projects as NSString).appendingPathComponent("\(dir)/\(id).jsonl")
            if fm.fileExists(atPath: p) { return p }
        }
        return nil
    }

    // MARK: AppleScript, or handing off to the client

    /// Result of an iTerm action: done by the daemon, or script returned to the client (CLI), which runs it
    /// itself when the daemon lacks the "Automation" permission.
    public struct ScriptOutcome: Sendable {
        public var ran: Bool
        public var output: String?
        public var handoff: String?
        /// Target terminal (app identifier), so that the app can bring it to the front.
        public var bundleID: String?
    }

    /// Script for terminal `on` (iTerm by default).
    ///
    /// A script cut off for lack of a reply within the timeout is never returned to the client: it may have done part
    /// of its work, and replaying it elsewhere would do it twice
    /// (23/11: a restore of 9 tabs cut off at 15 s after 5 tabs, then replayed in full by the app,
    /// opened the same sessions in two windows).
    public func perform(_ script: String, on kind: TerminalKind = .iterm, ask: Bool, localOK: Bool,
                        timeout: TimeInterval = 15) throws -> ScriptOutcome {
        let drv = driver(kind)
        let p = drv.permission(ask: false)
        if p == .granted || (ask && p != .denied) {
            do { return ScriptOutcome(ran: true, output: try drv.runAllowed(script, ask: ask, timeout: timeout), handoff: nil, bundleID: kind.bundleID) }
            catch let f as ITerm.Failure {
                if case .timedOut = f { throw AgtError.timedOut(f.description) }
                if !localOK { throw AgtError.refused(f.description) }
            }
        }
        if localOK { return ScriptOutcome(ran: false, output: nil, handoff: script, bundleID: kind.bundleID) }
        throw AgtError.refused(ITerm.Failure.notAllowed(p, app: kind.name).description)
    }

    /// Maximum length of a command typed in a tab: under the terminal's line limit (1024 bytes).
    public static let typedCommandLimit = 1000

    /// New tab (or new window for Terminal) in the preferred terminal, running `command`.
    public func newTab(command: String, ask: Bool, localOK: Bool) throws -> ScriptOutcome {
        // Typed before the shell reads its input, a line longer than 1024 bytes is cut off by the terminal
        // and never goes through: better to refuse than to leave a stuck tab.
        guard command.utf8.count <= Self.typedCommandLimit else {
            throw AgtError.refused(L(format: "command too long to be typed into a terminal (%@ bytes, %@ at most)", "\(command.utf8.count)", "\(Self.typedCommandLimit)"))
        }
        let k = preferred()
        return try perform(k.newTab(command: command), on: k, ask: ask, localOK: localOK)
    }

    /// Terminal holding this tty: the one where the tab was seen, otherwise the preferred one then the other, if running.
    func kindHosting(tty: String) -> [TerminalKind] {
        if let k = live.tabs().first(where: { $0.tty == tty })?.kind { return [k] }
        let order = [preferred()] + TerminalKind.allCases.filter { $0 != preferred() }
        let running = order.filter { driver($0).isRunning }
        return running.isEmpty ? [preferred()] : running
    }

    // MARK: open / wake

    public struct OpenResult: Sendable {
        /// "focus", "nouvel_onglet", "reopened" (no tab showed the live session: stopped, then resumed in a new tab)
        /// or "reopen_scheduled" (same, once its turn ends).
        public var action: String
        public var command: String?
        public var outcome: ScriptOutcome
        /// Account the current setup resumed it on, when it was on another one.
        public var movedTo: String?
    }

    /// `asIs`: resumed with its own account, model and effort, whatever the current setup.
    /// `configDir`: profile to resume in, instead of the stored command of the asleep state or the default rule.
    /// Ignored for a running session (it is focused where it runs). `reopenLost`: a running session that no tab
    /// shows is stopped and resumed in a new tab (`reopenElsewhere`); only for a user's request ("Go to tab",
    /// `agco open`), never for the daemon's own wake-ups, which must not stop a session nobody asked about.
    public func open(_ id: String, configDir: String? = nil, ask: Bool = false, localOK: Bool = false,
                     reopenLost: Bool = false, asIs: Bool = false) throws -> OpenResult {
        // Fast path: the session's iTerm2 tab is in the last tab read and iTerm2's API is connected. One message,
        // no `osascript`, no scan of every tab and no rescan of the processes first. Anything else (tab opened since
        // the last read, session unknown to iTerm2, API off) takes the AppleScript path below.
        if let activate = activateITermSession, let tty = live.live(sessionID: id)?.shownTTY ?? live.openCode(sessionID: id)?.process.tty,
           let tab = live.tabs().first(where: { $0.tty == tty && $0.kind == .iterm }), activate(tab.id) {
            return OpenResult(action: "focus", command: nil,
                              outcome: ScriptOutcome(ran: true, output: "ok", handoff: nil, bundleID: TerminalKind.iterm.bundleID))
        }
        _ = live.refreshNow()
        if let l = live.live(sessionID: id) {
            // The terminal is asked first, not the cached tab list: that list can lag behind a tab opened since
            // its last read (seen on 2026-12-14).
            if let tty = l.shownTTY {
                for k in kindHosting(tty: tty) {
                    let o = try perform(k.focus(tty: tty), on: k, ask: ask, localOK: localOK)
                    if !o.ran || o.output != "absent" { return OpenResult(action: "focus", command: nil, outcome: o) }
                }
            }
            guard reopenLost else {
                throw AgtError.refused(L(format: "live session (pid %@) that no terminal tab shows", "\(l.entry.pid)"))
            }
            return try reopenElsewhere(l, ask: ask, localOK: localOK)
        }
        if let p = live.openCode(sessionID: id)?.process {
            for k in kindHosting(tty: p.tty) {
                let o = try perform(k.focus(tty: p.tty), on: k, ask: ask, localOK: localOK)
                if !o.ran || o.output != "absent" { return OpenResult(action: "focus", command: nil, outcome: o) }
            }
            // A second opencode on the same session would write over the first one.
            throw AgtError.refused(L(format: "live session (pid %@) that no terminal tab shows", "\(p.pid)"))
        }
        // Its process still runs, showing its background session: resuming it would start a second one on its transcript.
        if let shown = live.backgroundSession(displayedBy: id) {
            return try open(shown, ask: ask, localOK: localOK, reopenLost: reopenLost)
        }
        return try resumeInNewTab(id, configDir: configDir, ask: ask, localOK: localOK, asIs: asIs)
    }

    /// Statuses where a session can be stopped without cutting a turn short: at its prompt, waiting for an answer
    /// its user cannot give (its tab is lost), or no turn run since the process started (a session just resumed).
    static func canStopNow(_ e: RegistryEntry) -> Bool {
        e.status == "idle" || e.status == "waiting" || (e.status == nil && e.statusUpdatedAt == nil)
    }

    /// Live session that no terminal tab shows: an iTerm session closed or buried while its process kept running,
    /// a tmux pane, `claude remote-control`. It is stopped cleanly then resumed in a new tab; a busy one at the end
    /// of its turn, from the daemon. Its claude.ai page is never opened instead: it took the user out of the
    /// terminal, where the session was meant to be (2026-12-16).
    func reopenElsewhere(_ l: LiveSession, ask: Bool, localOK: Bool) throws -> OpenResult {
        let id = l.entry.sessionId
        // Checked before anything is stopped: a session that cannot be resumed keeps running.
        try checkResumable(try target(id))
        if Self.canStopNow(l.entry) { return try haltThenResume(l, ask: ask, localOK: localOK) }
        if reopening.begin(id) {
            let requested = nowMs()
            AgtLog.shared.info("open \(id.prefix(8)): no tab shows the session and it is busy, reopened at the end of its turn")
            watchQueue.async { [self] in
                defer { reopening.end(id) }
                finishScheduledReopen(l, requestedAt: requested)
            }
        }
        return OpenResult(action: "reopen_scheduled", command: nil,
                          outcome: ScriptOutcome(ran: false, output: "scheduled", handoff: nil, bundleID: nil))
    }

    /// Stops the session (its resume command recorded as for a sleep), then resumes it in a new tab.
    func haltThenResume(_ l: LiveSession, ask: Bool, localOK: Bool) throws -> OpenResult {
        let id = l.entry.sessionId
        let first = relocating.begin(id)
        defer { if first { relocating.end(id) } }
        if let g = stopping.join(id) {
            g.wait()
        } else {
            defer { stopping.end(id) }
            _ = try halt(l, note: nil, reason: .manual, requireIdle: false)
        }
        let r: OpenResult
        do {
            r = try resumeInNewTab(id, configDir: nil, ask: ask, localOK: localOK)
        } catch let e as AgtError {
            // The asleep state recorded by `halt` stays: the session can be woken from the list.
            throw AgtError.refused(L(format: "No tab showed this session: it was stopped, but resuming it in a new tab failed (%@). It is asleep: wake it from the list.", e.message))
        }
        clearSleep([id])
        AgtLog.shared.info("open \(id.prefix(8)): no tab showed the session, stopped and resumed in a new tab")
        return OpenResult(action: "reopened", command: r.command, outcome: r.outcome)
    }

    /// Sessions whose reopening waits for the end of their turn: a second click does not schedule a second one.
    let reopening = Opening()

    /// Waits for the turn to end (15 min at most), then stops and resumes the session. Run by the daemon with no
    /// client to hand a script to: the result is told by a notification.
    func finishScheduledReopen(_ l: LiveSession, requestedAt: Int64) {
        let id = l.entry.sessionId
        let title = (try? target(id))?.title ?? String(id.prefix(8))
        do {
            switch waitForPause(l, requestedAt: requestedAt) {
            case .paused:
                _ = try haltThenResume(l, ask: false, localOK: false)
            case .ended:
                // Its process ended on its own while waiting (closed, or put to sleep): resumed all the same, as asked.
                _ = try wake(id)
            case .timedOut:
                AgtLog.shared.info("open \(id.prefix(8)): still busy after 15 min, not reopened")
                onNotify(L("Session not reopened"), L(format: "%@: still working after 15 minutes, so it was left running. Click “Go to tab” again later.", title), id)
                return
            }
            onNotify(L("Session reopened"), L(format: "%@: no tab showed it, so it was stopped at the end of its turn and resumed in a new tab.", title), id)
        } catch let e as AgtError {
            AgtLog.shared.info("open \(id.prefix(8)): scheduled reopening failed: \(e.message)")
            onNotify(L("Session not reopened"), "\(title): \(e.message)", id)
        } catch {
            onNotify(L("Session not reopened"), "\(title): \(error)", id)
        }
    }

    enum PauseWait { case paused, ended, timedOut }

    /// Waits until the session can be stopped (`canStopNow`, written after the request, stable for 2 s) or its
    /// process ends. A registry that cannot be read while the process runs is waited for, not taken as an end: a
    /// second process must never be started on the same session.
    func waitForPause(_ l: LiveSession, requestedAt: Int64, timeout: TimeInterval = 900) -> PauseWait {
        let deadline = Date().addingTimeInterval(timeout)
        var pausedSince: Date?
        while Date() < deadline {
            guard Processes.info(pid: l.entry.pid)?.startSec == l.startSec else { return .ended }
            if let e = RegistryEntry.reload(configDir: l.configDir, pid: l.entry.pid), e.sessionId == l.entry.sessionId,
               Self.canStopNow(e), (e.statusUpdatedAt ?? 0) >= requestedAt - 1000 {
                if pausedSince == nil { pausedSince = Date() }
                if Date().timeIntervalSince(pausedSince!) >= 2 { return .paused }
            } else {
                pausedSince = nil
            }
            usleep(500_000)
        }
        return .timedOut
    }

    /// Resumes a session that is not running in a new tab. The command is regenerated from the target profile so every
    /// launch uses the Keychain-aware launcher (`configDir`: profile forced).
    func resumeInNewTab(_ id: String, configDir: String?, ask: Bool, localOK: Bool, asIs: Bool = false) throws -> OpenResult {
        let own = try target(id, configDir: configDir)
        let asleepIn = try db.read { db in try String.fetchOne(db, sql: "SELECT cwd FROM sleep_states WHERE session_id=?", arguments: [id]) }
        try checkResumable(own)
        guard opening.begin(id) else {
            throw AgtError.refused(L("this session is already being opened: it is on its way to a tab"))
        }
        defer { opening.end(id) }
        endTabless(id)
        let t = conform(own, accountChosen: configDir != nil, asIs: asIs)
        let movedTo = t.profileID == own.profileID ? nil : t.profileLabel
        // Always regenerate the command: older sleeping commands do not know about Keychain-backed borrowed tokens.
        let cmd = Self.resume(Queries.resumeCommand(sessionID: id, configDir: t.configDir, cwd: asleepIn ?? t.cwd), model: t.model, effort: t.effort)
        do {
            let o = try newTab(command: cmd, ask: ask, localOK: localOK)
            return OpenResult(action: "nouvel_onglet", command: cmd, outcome: o, movedTo: movedTo)
        } catch let e as AgtError where e.isTimeout {
            // The terminal replied too late, but the tab often opens anyway (24/11: wake reported as
            // impossible, session started a minute later). Wait for it to run before concluding.
            guard waitUntilLive(id, timeout: Self.lateOpenWait) else {
                throw AgtError.refused(L(format: "%@; the session has not started since. If a tab opens later, it will resume there.", e.message))
            }
            AgtLog.shared.info("ouverture de \(id) : onglet ouvert après le délai du terminal")
            return OpenResult(action: "nouvel_onglet", command: cmd,
                              outcome: ScriptOutcome(ran: true, output: "en_retard", handoff: nil, bundleID: preferred().bundleID), movedTo: movedTo)
        }
    }

    /// Stops what still runs of a session whose tab was closed: iTerm keeps the process for Undo Close, and with a second
    /// one on the same session both would run its scheduled wake-up. False while it works: it is left to finish.
    @discardableResult
    public func endTabless(_ id: String) -> Bool {
        guard let l = live.tabless(sessionID: id), Processes.info(pid: l.entry.pid)?.startSec == l.startSec else { return true }
        guard let e = RegistryEntry.reload(configDir: l.configDir, pid: l.entry.pid), e.sessionId == id, Self.canStopNow(e) else { return false }
        let me = getpid()
        let r = terminate(l, tree: Processes.descendants(of: l.entry.pid, in: Processes.all()).filter { $0.pid != me })
        AgtLog.shared.info(String(format: "open %@: its tab was closed, process stopped in %.1f s", String(id.prefix(8)), r.exited))
        return true
    }

    /// Wait for the session after a terminal that was too slow.
    static let lateOpenWait: TimeInterval = 60

    /// True as soon as the session is running (process registry, no Apple Events), within `timeout` seconds.
    func waitUntilLive(_ id: String, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if live.refreshNow().contains(where: { $0.entry.sessionId == id }) { return true }
            Thread.sleep(forTimeInterval: 1)
        } while Date() < end
        return false
    }

    /// Sessions being opened: a second click does not start a second resume.
    final class Opening: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        func begin(_ id: String) -> Bool { lock.withLock { ids.insert(id).inserted } }
        func end(_ id: String) { lock.withLock { _ = ids.remove(id) } }
        func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
    }
    let opening = Opening()

    /// Being stopped, or on its way to a tab, for a request in progress. A session stopped to be resumed elsewhere counts as
    /// asleep meanwhile: reopening it for its wake-up too would run it twice (seen on 2026-12-31).
    public func isMoving(_ id: String) -> Bool { stopping.contains(id) || relocating.contains(id) || opening.contains(id) }

    /// Sessions stopped then resumed in one go (`haltThenResume`), from the stop to their new tab.
    let relocating = Opening()

    func checkResumable(_ t: Target) throws {
        var isDir: ObjCBool = false
        if let cwd = t.cwd, !(FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue) {
            throw AgtError.refused(L(format: "the folder %@ no longer exists (move-project?)", cwd))
        }
        guard let tr = t.transcript, FileManager.default.fileExists(atPath: tr) else {
            throw AgtError.refused(L("transcript not found: resuming would open an empty session"))
        }
    }

    /// `wake`: `open` on the stored command, then removal of the sleeping state.
    public func wake(_ id: String, configDir: String? = nil, ask: Bool = false, localOK: Bool = false, asIs: Bool = false) throws -> OpenResult {
        let asleep = try db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) } ?? false
        let r = try open(id, configDir: configDir, ask: ask, localOK: localOK, asIs: asIs)
        if asleep || r.action == "nouvel_onglet" { clearSleep([id]) }
        return r
    }

    /// Can a tab be opened without asking for anything (terminal running, automation allowed)?
    var canOpenTabs: Bool { driver(preferred()).permission(ask: false) == .granted }

    /// Reopens a sleeping session for its scheduled wake-up. In the tab it was put to sleep in when the command typed
    /// there is untouched: no second tab, and nothing comes to the front. Otherwise in a new tab.
    /// Returns true when it went back to its own tab.
    public func wakeForSchedule(_ id: String) throws -> Bool {
        try checkResumable(try target(id))
        let tty = try db.read { db in try String.fetchOne(db, sql: "SELECT tty FROM sleep_states WHERE session_id=?", arguments: [id]) }
        let here = Self.wakeHereCommand(id, fallback: "")
        if let tty, !here.isEmpty, iterm.isRunning {
            var why: String
            do {
                why = try iterm.runAllowed(Scripts.submitTyped(tty: tty, text: here), ask: false)
                if why == "ok" {
                    // `agco wake --here` asks the daemon, which forgets the sleeping state (`wakeHere`), then becomes Claude Code.
                    for _ in 0..<40 {
                        if !isAsleep(id) { return true }
                        Thread.sleep(forTimeInterval: 0.5)
                    }
                    why = "its tab did not resume it"
                }
            } catch { why = "\(error)" }
            AgtLog.shared.info("scheduled wake-up \(id.prefix(8)): not in its own tab (\(why)), opening another one")
        }
        _ = try wake(id)
        return false
    }

    /// In-place resume: the caller (`agco wake --here`, typed in the sleeping session's tab) runs
    /// `claude --resume` in its own terminal. The daemon checks and forgets the sleeping state.
    public func wakeHere(_ id: String, asIs: Bool = false) throws -> Target {
        _ = live.refreshNow()
        if let l = live.live(sessionID: id) { throw AgtError.refused(L(format: "session already live (pid %@): agco open to go to it", "\(l.entry.pid)")) }
        let own = try target(id)
        try checkResumable(own)
        let t = conform(own, asIs: asIs)
        clearSleep([id])
        return t
    }

    /// Records as asleep a session its user has just closed while Claude Code had a one-shot wake-up left to run for it, so
    /// that it is reopened in time. Nil when there is nothing to keep, or when it was put to sleep or reopened meanwhile.
    /// Nothing is stopped (Undo Close still works) nor typed in its tab, which may already serve for something else.
    public func keepWakeup(ofClosed l: LiveSession, now: Int64 = nowMs()) throws -> (title: String, at: Int64)? {
        let id = l.entry.sessionId
        guard let path = transcript(of: l), let at = ScheduledWakeups.next(transcript: path, now: now) else { return nil }
        let t = try target(id, configDir: l.configDir)
        let cwd = l.entry.cwd ?? t.cwd
        let resume = Queries.resumeCommand(sessionID: id, configDir: l.configDir, cwd: cwd)
        let kept = try db.write { db -> Bool in
            try db.execute(sql: """
                INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                VALUES(?,?,?,?,?,NULL,?,NULL,NULL,?) ON CONFLICT(session_id) DO NOTHING
                """, arguments: [id, now, resume, cwd, l.profileID, SleepReason.manual.rawValue, l.entry.name])
            guard db.changesCount > 0 else { return false }
            try ScheduledWake.set(db, .init(session: id, at: at, createdAt: now, closed: true))
            return true
        }
        guard kept else { return nil }
        onChange(["sleep_states"])
        return (t.title, at)
    }

    /// When sessions were last sent back to a tab: Claude Code takes a few seconds to start, and until then they look closed.
    private var reopenedAt: [String: Int64] = [:]
    private let reopenedLock = NSLock()

    /// Sent back to a tab less than two minutes ago?
    public func justReopened(_ id: String, now: Int64 = nowMs()) -> Bool {
        reopenedLock.withLock { now - (reopenedAt[id] ?? 0) < 120_000 }
    }

    /// Forgets the sleeping state; a session that was asleep counts as woken up in the history.
    public func clearSleep(_ ids: [String]) {
        let now = nowMs()
        reopenedLock.withLock {
            reopenedAt = reopenedAt.filter { now - $0.value < 120_000 }
            for id in ids { reopenedAt[id] = now }
        }
        let ttys = (try? db.read { db in
            try ids.compactMap { try String.fetchOne(db, sql: "SELECT tty FROM sleep_states WHERE session_id=?", arguments: [$0]) }
        }) ?? []
        _ = try? db.write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM sleep_states WHERE session_id=?", arguments: [id])
                // Closed by the user and kept for a wake-up: that was no sleep to count.
                if db.changesCount > 0, try !ScheduledWake.isClosed(db, session: id) { try SleepHistory.record(db, sessionID: id, event: .wake) }
            }
        }
        for id in ids { legacy.removeSleeping(id) }
        for tty in Set(ttys) { Self.clearProgramStatus(tty: tty) }
        onChange(["sleep_states"])
    }

    // MARK: keep

    public func keep(_ ids: [String], on: Bool) throws {
        try db.write { db in
            for id in ids {
                try db.execute(sql: "UPDATE sessions SET pinned=? WHERE id=?", arguments: [on ? 1 : 0, id])
                guard db.changesCount > 0 else { throw AgtError.notFound(L(format: "unknown session %@", id)) }
            }
        }
        for id in ids { legacy.setKeep(id, title: (try? target(id))?.title, on: on) }
        onChange(["sessions"])
    }

    // MARK: archive

    /// Puts sessions aside, or back in the lists. Those still open are not touched here: `sessions.archive` puts them
    /// to sleep first.
    public func archive(_ ids: [String], on: Bool) throws {
        try db.write { try SessionArchive.set($0, ids, on: on) }
        onChange(["sessions"])
    }

    // MARK: sleep

    public struct SleepResult: Sendable {
        public var slept: [String] = []
        public var freedBytes: Int64 = 0
        public var skipped: [(String, String)] = []
        public var scheduled: [String] = []
        public var handoffs: [String] = []
        /// Sessions that will be reopened on their own for a scheduled wake-up, and its time.
        public var wakeAt: [String: Int64] = [:]

        public init() {}
    }

    public enum SleepReason: String, Sendable { case manual, auto }

    /// Sessions being stopped. A second request for the same session (a second click while the first one
    /// waits) waits for the first instead of stopping it again: seen on 2026-12-09, three stops in a row of the
    /// same session, and three entries in the sleep history.
    final class Stopping: @unchecked Sendable {
        private let lock = NSLock()
        private var groups: [String: DispatchGroup] = [:]
        /// nil: this caller stops the session and must call `end`. Otherwise, the stop already in progress.
        func join(_ id: String) -> DispatchGroup? {
            lock.withLock {
                if let g = groups[id] { return g }
                let g = DispatchGroup()
                g.enter()
                groups[id] = g
                return nil
            }
        }
        func end(_ id: String) { lock.withLock { groups.removeValue(forKey: id) }?.leave() }
        func contains(_ id: String) -> Bool { lock.withLock { groups[id] != nil } }
    }
    let stopping = Stopping()

    func isAsleep(_ id: String) -> Bool {
        ((try? db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil) == true
    }

    /// Puts sessions to sleep. `waitIdle`: waits for the current turn to end (`--self` case), in the daemon,
    /// which naturally outlives the process it stops. Several sessions stop at the same time; their tabs are
    /// then written to one after the other.
    public func sleep(_ ids: [String], note: String?, reason: SleepReason = .manual, force: Bool = false,
                      waitIdle: Bool = false, localOK: Bool = false) -> SleepResult {
        _ = live.refreshNow()
        var r = SleepResult()
        var toStop: [LiveSession] = []
        for id in ids {
            if live.openCode(sessionID: id) != nil {
                r.skipped.append((id, L("opencode session: close it in its tab")))
                continue
            }
            guard let l = live.live(sessionID: id) else {
                let asleep = (try? db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil
                r.skipped.append((id, asleep == true ? L("already asleep") : L("not live")))
                continue
            }
            if waitIdle {
                let requested = nowMs()
                watchQueue.async { [self] in
                    if self.waitForIdle(l, requestedAt: requested) {
                        _ = try? self.stop(l, note: note, reason: reason, requireIdle: false, localOK: false)
                    }
                }
                r.scheduled.append(id)
                continue
            }
            // No status and no status time: Claude Code has not run a turn since this process started (a session
            // just resumed sits at its prompt). Seen on 2026-12-14: such a session was refused as "busy (status ?)".
            let neverRan = l.entry.status == nil && l.entry.statusUpdatedAt == nil
            if !force && l.entry.status != "idle" && !neverRan {
                r.skipped.append((id, L(format: "busy (status %@): --force to force", l.entry.status ?? "?")))
                continue
            }
            toStop.append(l)
        }
        enum Outcome { case halted(Halted), joined, failed(String) }
        var outcomes = [Outcome](repeating: .failed(L("not put to sleep")), count: toStop.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: toStop.count) { i in
            let l = toStop[i]
            let o: Outcome
            if let g = stopping.join(l.entry.sessionId) {
                g.wait()
                o = isAsleep(l.entry.sessionId) ? .joined : .failed(L("not put to sleep"))
            } else {
                defer { stopping.end(l.entry.sessionId) }
                do { o = .halted(try halt(l, note: note, reason: reason, requireIdle: reason == .auto)) }
                catch let e as AgtError { o = .failed(e.message) }
                catch { o = .failed("\(error)") }
            }
            lock.withLock { outcomes[i] = o }
        }
        for (l, o) in zip(toStop, outcomes) {
            let id = l.entry.sessionId
            switch o {
            case .halted(let h):
                r.slept.append(id); r.freedBytes += h.freed
                if let at = h.wakeAt { r.wakeAt[id] = at }
                if let handoff = finishTab(h, localOK: localOK) { r.handoffs.append(handoff) }
            case .joined:
                // Put to sleep by the request already in progress, which counted the memory.
                r.slept.append(id)
            case .failed(let why):
                r.skipped.append((id, why))
            }
        }
        if !r.slept.isEmpty { onChange(["sleep_states", "live_processes"]) }
        return r
    }

    /// Waits for the session to be idle after the request, stable for 2 s; gives up after 15 min,
    /// if the registry disappears, if the PID is reused or if a new turn starts (port of `ccsleep --watch`).
    func waitForIdle(_ l: LiveSession, requestedAt: Int64) -> Bool {
        waitForTurnEnd(l, requestedAt: requestedAt, settleOnBackground: false) == .idle
    }

    /// Status Claude Code gives a session whose turn is over while a command it started still runs in the background
    /// (measured on 2.1.358). It becomes `idle` only once that command ends, which can take hours.
    static let backgroundStatus = "shell"

    enum TurnEnd { case idle, background, gaveUp }

    /// Waits for the current turn to end, 15 min at most. `settleOnBackground`: a turn over with a command left in the
    /// background counts as an answer (`.background`); otherwise the wait goes on until that command ends.
    func waitForTurnEnd(_ l: LiveSession, requestedAt: Int64, settleOnBackground: Bool) -> TurnEnd {
        let deadline = Date().addingTimeInterval(900)
        var idleSince: Date?, backgroundSince: Date?
        var seenIdle = false
        while Date() < deadline {
            guard let e = RegistryEntry.reload(configDir: l.configDir, pid: l.entry.pid), e.sessionId == l.entry.sessionId,
                  Processes.info(pid: l.entry.pid)?.startSec == l.startSec else {
                AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : session terminée avant le repos, rien à faire")
                return .gaveUp
            }
            let fresh = (e.statusUpdatedAt ?? 0) >= requestedAt - 1000
            if settleOnBackground && e.status == Self.backgroundStatus {
                if backgroundSince == nil { backgroundSince = Date() }
                if Date().timeIntervalSince(backgroundSince!) >= 2 { return .background }
            } else {
                backgroundSince = nil
            }
            if e.status == "idle" && fresh {
                seenIdle = true
                if idleSince == nil { idleSince = Date() }
                if Date().timeIntervalSince(idleSince!) >= 2 { return .idle }
            } else {
                if seenIdle && e.status == "busy" {
                    AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : nouveau tour démarré, abandon")
                    return .gaveUp
                }
                idleSince = nil
            }
            usleep(500_000)
        }
        AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : toujours occupée après 15 min, abandon")
        return .gaveUp
    }

    /// Stops a live session, unless a request already in progress is stopping it. Returns the memory freed and,
    /// if needed, the iTerm script the client must run (typing the resume command).
    func stop(_ l: LiveSession, note: String?, reason: SleepReason, requireIdle: Bool, localOK: Bool) throws -> (Int64, String?) {
        if let g = stopping.join(l.entry.sessionId) {
            g.wait()
            guard isAsleep(l.entry.sessionId) else { throw AgtError.refused(L("not put to sleep")) }
            return (0, nil)
        }
        let h: Halted
        do {
            defer { stopping.end(l.entry.sessionId) }
            h = try halt(l, note: note, reason: reason, requireIdle: requireIdle)
        }
        return (h.freed, finishTab(h, localOK: localOK))
    }

    /// A session stopped by `halt`, whose tab is still to be told.
    struct Halted {
        var target: Target
        var live: LiveSession
        var freed: Int64
        var tab: ITerm.Tab?
        var resume: String
        /// Next scheduled wake-up, for which the daemon reopens the session.
        var wakeAt: Int64?
    }

    /// Our own watch (`agco hook rewake`): it only waits for its Claude Code, and would notice it is gone after
    /// up to 5 s. Stopped at once rather than waited for.
    static func isOwnWatch(_ pid: pid_t) -> Bool {
        let a = Processes.arguments(pid)
        return a.count >= 3 && (a[0] as NSString).lastPathComponent == "agco" && a[1] == "hook" && a[2] == "rewake"
    }

    /// Waits until none of `procs` is running any more (same start time), `timeout` seconds at most.
    static func waitGone(_ procs: [Processes.Info], timeout: TimeInterval) {
        let end = Date().addingTimeInterval(timeout)
        while procs.contains(where: { Processes.info(pid: $0.pid)?.startSec == $0.startSec }), Date() < end {
            usleep(100_000)
        }
    }

    /// Records the sleeping state, then stops the process and its children. `allowBackground`: with `requireIdle`, a
    /// session whose turn is over is stopped even if it left a command running in the background.
    func halt(_ l: LiveSession, note: String?, reason: SleepReason, requireIdle: Bool, allowBackground: Bool = false) throws -> Halted {
        let started = Date()
        let pid = l.entry.pid
        guard Processes.info(pid: pid)?.startSec == l.startSec else { throw AgtError.refused(L("process already ended")) }
        if requireIdle {
            guard let e = RegistryEntry.reload(configDir: l.configDir, pid: pid),
                  e.status == "idle" || (allowBackground && e.status == Self.backgroundStatus) else {
                throw AgtError.refused(L("busy again"))
            }
        }
        let t = try target(l.entry.sessionId)
        let me = getpid()
        let table = Processes.all()
        let tree = Processes.descendants(of: pid, in: table).filter { $0.pid != me }
        let freed = ([pid] + tree.map(\.pid)).reduce(Int64(0)) { $0 + (Processes.usage($1)?.footprint ?? 0) }
        let tab = l.tty.flatMap { tty in live.tabs().first { $0.tty == tty } }
        let now = nowMs()
        // Record BEFORE the signal: the logger's SessionEnd hook reads it to set "sleeping".
        let resume = Queries.resumeCommand(sessionID: t.id, configDir: l.configDir, cwd: l.entry.cwd ?? t.cwd)
        let wakeAt = transcript(of: l).flatMap { ScheduledWakeups.next(transcript: $0, now: now) }
        try db.write { db in
            if let wakeAt { try ScheduledWake.set(db, .init(session: t.id, at: wakeAt, createdAt: now)) }
            else { try ScheduledWake.remove(db, session: t.id) }
            try db.execute(sql: """
                INSERT OR REPLACE INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                VALUES(?,?,?,?,?,?,?,?,?,?)
                """, arguments: [t.id, now, resume, l.entry.cwd ?? t.cwd, l.profileID, note, reason.rawValue, freed, l.tty, l.entry.name])
            try SleepHistory.record(db, sessionID: t.id, event: .sleep, reason: reason.rawValue, freedBytes: freed, at: now)
        }
        legacy.writeSleeping(.init(
            session_id: t.id, profile: (l.configDir as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
            cwd: l.entry.cwd ?? t.cwd, title: t.title, name: l.entry.name, note: note, resume: resume, transcript: t.transcript,
            page_id: nil, last_message_at: t.lastMessageAt.map { Double($0) / 1000 }, slept_at: LegacyState.iso(now),
            freed_mb: Int(freed / 1_048_576), tty: l.tty,
            tab: tab.map { .init(window_slot: nil, tab: $0.tab, pane: nil, iterm_session: $0.id) }))

        let (left, exited) = terminate(l, tree: tree)
        AgtLog.shared.info(String(format: "sleep %@ : endormie (%@), %lld Mo, %d enfants (%d arrêtés par le démon), arrêt en %.1f s, %.1f s en tout",
                                  String(t.id.prefix(8)), reason.rawValue, freed / 1_048_576, tree.count, left, exited,
                                  Date().timeIntervalSince(started)))
        return Halted(target: t, live: l, freed: freed, tab: tab, resume: resume, wakeAt: wakeAt)
    }

    /// Stops a session's process, then the children it left. Returns how many of those the daemon stopped itself, and how
    /// long Claude Code took to exit.
    func terminate(_ l: LiveSession, tree: [Processes.Info]) -> (left: Int, exited: TimeInterval) {
        let pid = l.entry.pid, id = l.entry.sessionId
        let signalled = Date()
        if !Processes.terminate(pid, startSec: l.startSec, signal: SIGTERM, wait: stopTimeout) {
            // What is still running under it, to find out why it does not exit (program names only).
            let still = Processes.descendants(of: pid, in: Processes.all()).map { c in
                Processes.arguments(c.pid).prefix(3).enumerated().map { $0.offset == 0 ? ($0.element as NSString).lastPathComponent : $0.element }
                    .joined(separator: " ")
            }
            Processes.terminate(pid, startSec: l.startSec, signal: SIGKILL, wait: killTimeout)
            if let tty = l.tty { Self.sane(tty) }
            AgtLog.shared.info("sleep \(id.prefix(8)) : SIGKILL après \(Int(stopTimeout)) s (encore en cours : \(still.isEmpty ? "rien" : still.prefix(8).joined(separator: ", ")))")
        }
        let exited = Date().timeIntervalSince(signalled)
        // Children (MCP servers, LSP, shells) usually end with Claude Code: wait for them only as long as they run.
        let alive = { (c: Processes.Info) in Processes.info(pid: c.pid)?.startSec == c.startSec }
        let watches = tree.filter { alive($0) && Self.isOwnWatch($0.pid) }
        for c in watches { kill(c.pid, SIGTERM) }
        Self.waitGone(tree, timeout: childGrace)
        // Remaining children: only those that still have the same start time.
        let left = tree.filter(alive)
        for c in left { kill(c.pid, SIGTERM) }
        if !left.isEmpty {
            Self.waitGone(left, timeout: 2)
            for c in left where alive(c) { kill(c.pid, SIGKILL) }
        }
        return (left.count, exited)
    }

    /// Tab of a session just stopped: title and message, then the resume command typed without Enter if the tab is
    /// at the prompt. Returns the script the client must run when the daemon may not drive iTerm.
    func finishTab(_ h: Halted, localOK: Bool) -> String? {
        let t = h.target, l = h.live, tab = h.tab, resume = h.resume
        var handoff: String?
        if let tty = l.tty {
            // Short command: `agco wake <id> --here` resumes in this tab; `resume` stays in the database (sleep_states).
            let here = Self.wakeHereCommand(t.id, fallback: resume)
            if (tab?.kind ?? .iterm) == .iterm && iterm.isRunning {
                Self.announce(tty: tty, title: t.title, wakeAt: h.wakeAt)
                let script = Scripts.typeAtPrompt(tty: tty, text: here)
                if let o = try? perform(script, ask: false, localOK: localOK), !o.ran { handoff = o.handoff }
            } else {
                // Terminal cannot type at the prompt without accessibility: the command is displayed.
                Self.announce(tty: tty, title: t.title, command: here, wakeAt: h.wakeAt)
            }
        }
        return handoff
    }

    /// `agco wake <first 8 characters> --here` when `agco` is in a usual folder of the user's PATH
    /// (the daemon's PATH is not the shell's), otherwise the path of the app's binary, otherwise the full command.
    static func wakeHereCommand(_ id: String, fallback: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].contains(where: { FileManager.default.isExecutableFile(atPath: "\($0)/agco") }) {
            return "agco wake \(id.prefix(8)) --here"
        }
        let agco = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("agco").path
        guard FileManager.default.isExecutableFile(atPath: agco) else { return fallback }
        return "\(shellQuoted(agco)) wake \(id.prefix(8)) --here"
    }

    static func sane(_ tty: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/stty")
        p.arguments = ["-f", tty, "sane"]
        try? p.run(); p.waitUntilExit()
    }

    /// Writes directly to the terminal: tab title (OSC 1) and an explanation line.
    static func announce(tty: String, title: String, command: String? = nil, wakeAt: Int64? = nil) {
        let fd = Darwin.open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let clean = title.replacingOccurrences(of: "\u{7}", with: "").replacingOccurrences(of: "\u{1b}", with: "")
        let hint = command.map { L(format: "To resume it here: %@", $0) } ?? L("Press Enter to resume it here.")
        let wake = wakeAt.map { "   ⏰ " + L(format: "Agent Companion reopens it for its wake-up scheduled at %@.", ScheduledWake.time($0)) + "\r\n" } ?? ""
        let s = "\u{1b}]1;💤 \(clean)\u{7}\r\n💤 \(L(format: "Session asleep: %@", clean))\r\n\(wake)   \(hint)\r\n"
            + programStatus(idle: L("Put to sleep by Agent Companion") + " · " + (command ?? "agco wake"))
        _ = s.withCString { write(fd, $0, strlen($0)) }
    }

    /// Program Status Protocol record (OSC 7501) under our own app name, so iTerm2's Session Status tool lists the
    /// sleeping tab. Claude Code writes its own record under `claude-code`; we never touch live sessions.
    /// `idle: nil` clears our record. Terminals that do not know the sequence ignore it.
    static func programStatus(idle message: String?) -> String {
        guard let message else { return "\u{1b}]7501;state=clear:app=agent-companion\u{7}" }
        // The protocol caps the decoded message at 2048 bytes: 500 characters stay under it even at 4 bytes each.
        let msg = String(String(message.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }).prefix(500))
        return "\u{1b}]7501;state=idle:app=agent-companion:msg=\(Data(msg.utf8).base64EncodedString())\u{7}"
    }

    /// Removes our Session Status record from a tab, written straight to its terminal.
    static func clearProgramStatus(tty: String) {
        let fd = Darwin.open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let s = programStatus(idle: nil)
        _ = s.withCString { write(fd, $0, strlen($0)) }
    }

    // MARK: import of the old ccsleep states

    /// Sessions put to sleep by the old `ccsleep` show up as sleeping (as long as it remains the owner).
    public func importLegacySleeping() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: legacy.sleepingDir.path) else { return }
        let liveIDs = Set(live.snapshot().map(\.entry.sessionId))
        let dec = JSONDecoder()
        var n = 0
        _ = try? db.write { db in
            for f in names where f.hasSuffix(".json") {
                guard let d = FileManager.default.contents(atPath: legacy.sleepingDir.appendingPathComponent(f).path),
                      let r = try? dec.decode(LegacyState.SleepRecord.self, from: d), UUID(uuidString: r.session_id) != nil, !liveIDs.contains(r.session_id),
                      try Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=?", arguments: [r.session_id]) == true else { continue }
                let at = ISO8601DateFormatter().date(from: r.slept_at.replacingOccurrences(of: "+00:00", with: "Z"))
                let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("." + r.profile).path
                let pid = try Int64.fetchOne(db, sql: "SELECT id FROM profiles WHERE config_dir=?", arguments: [configDir])
                // The command from the file is not carried over: it would be typed as is into a tab on wake.
                let resume = Queries.resumeCommand(sessionID: r.session_id, configDir: configDir, cwd: r.cwd)
                try db.execute(sql: """
                    INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                    VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session_id) DO NOTHING
                    """, arguments: [r.session_id, at.map { Int64($0.timeIntervalSince1970 * 1000) } ?? nowMs(), resume, r.cwd, pid,
                                     r.note, "manual", r.freed_mb.map { Int64($0) * 1_048_576 }, r.tty, r.name])
                n += db.changesCount
            }
        }
        if n > 0 { onChange(["sleep_states"]) }
    }
}
