import AgtCore
import AgtLive
import Darwin
import Foundation
import GRDB

/// Actions du cycle de vie (spec §5.2) : open, sleep, wake, keep. Même code pour l'app, le CLI et les skills.
/// La logique d'arrêt est portée de `ccsleep` ; ses pièges (PID réutilisé, enregistrement écrit avant le
/// signal, commande en cours, terminal à remettre en état) sont repris tels quels.
public final class Lifecycle: @unchecked Sendable {
    public let db: DatabasePool
    public let live: LiveService
    public let iterm: ITerm
    /// Terminal de macOS, pour qui n'a pas iTerm.
    public let terminal: ITerm
    /// Terminal des nouveaux onglets (réglage `terminal.app`, iTerm par défaut s'il est installé).
    public var preferred: () -> TerminalKind = { TerminalKind.resolve(nil) }
    public let legacy: LegacyState
    public var onChange: ([String]) -> Void = { _ in }
    /// Notification utilisateur (titre, texte, session) : relayée à l'app, sinon affichée par AppleScript.
    public var onNotify: (String, String, String?) -> Void = { _, _, _ in }

    /// Délais de `ccsleep` : SIGTERM, SIGKILL, délai de grâce des enfants.
    public var stopTimeout: TimeInterval = 30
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
        public var resumeCommand: String { Queries.resumeCommand(sessionID: id, configDir: configDir, cwd: cwd) }
    }

    /// Session à manipuler : profil du processus vivant s'il y en a un, sinon copie principale la plus longue.
    public func target(_ id: String) throws -> Target {
        let liveProfile = live.live(sessionID: id)?.profileID
        return try db.read { db in
            guard let s = try Row.fetchOne(db, sql: "SELECT * FROM sessions WHERE id=? AND deleted_at IS NULL", arguments: [id]) else {
                throw AgtError.notFound("session \(id) inconnue")
            }
            let copies = try Row.fetchAll(db, sql: """
                SELECT c.transcript_path, c.size, c.state, p.id AS pid, p.config_dir, p.label FROM session_copies c
                JOIN profiles p ON p.id=c.profile_id
                WHERE c.session_id=? AND c.is_subagent=0 ORDER BY (c.state IS 'disparu'), c.size DESC
                """, arguments: [id])
            let chosen = copies.first { liveProfile != nil && ($0["pid"] as Int64) == liveProfile } ?? copies.first
            var profileID: Int64, configDir: String, label: String?
            if let chosen {
                profileID = chosen["pid"]; configDir = chosen["config_dir"]; label = chosen["label"]
            } else if let lp = liveProfile, let p = try Row.fetchOne(db, sql: "SELECT * FROM profiles WHERE id=?", arguments: [lp]) {
                profileID = lp; configDir = p["config_dir"]; label = p["label"]
            } else {
                throw AgtError.refused("session \(id) sans transcript connu")
            }
            let path: String? = chosen.flatMap { ($0["state"] as String?) == "disparu" ? nil : $0["transcript_path"] }
            let summary = try Queries.summary(db, id: id)
            let cwd: String? = s["cwd"] ?? summary?.project
            return Target(id: id, cwd: cwd, profileID: profileID, configDir: configDir,
                          profileLabel: label ?? (configDir as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                          transcript: path, title: summary?.title ?? id, lastMessageAt: s["last_message_at"],
                          pinned: (s["pinned"] as Int64? ?? 0) != 0)
        }
    }

    // MARK: AppleScript, ou passage au client

    /// Résultat d'une action iTerm : faite par le démon, ou script rendu au client (CLI) qui l'exécute
    /// lui-même quand le démon n'a pas l'autorisation « Automatisation ».
    public struct ScriptOutcome: Sendable {
        public var ran: Bool
        public var output: String?
        public var handoff: String?
        /// Terminal visé (identifiant d'app), pour que l'app le passe au premier plan.
        public var bundleID: String?
    }

    /// Script pour le terminal `on` (iTerm par défaut).
    ///
    /// Un script coupé faute de réponse dans le délai n'est jamais rendu au client : il a pu faire une partie de
    /// son travail, et le rejouer ailleurs le referait en double
    /// (23/11 : une restauration de 9 onglets coupée à 15 s après 5 onglets, puis rejouée en entier par l'app,
    /// a ouvert les mêmes sessions dans deux fenêtres).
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

    /// Longueur maximale d'une commande tapée dans un onglet : sous la limite de ligne du terminal (1024 octets).
    public static let typedCommandLimit = 1000

    /// Nouvel onglet (ou nouvelle fenêtre pour Terminal) dans le terminal préféré, qui exécute `command`.
    public func newTab(command: String, ask: Bool, localOK: Bool) throws -> ScriptOutcome {
        // Tapée avant que le shell ne lise son entrée, une ligne de plus de 1024 octets est coupée par le terminal
        // et ne part jamais : mieux vaut refuser que laisser un onglet coincé.
        guard command.utf8.count <= Self.typedCommandLimit else {
            throw AgtError.refused("commande trop longue pour être tapée dans un terminal (\(command.utf8.count) octets, \(Self.typedCommandLimit) au plus)")
        }
        let k = preferred()
        return try perform(k.newTab(command: command), on: k, ask: ask, localOK: localOK)
    }

    /// Terminal qui porte ce tty : celui où l'onglet a été vu, sinon le préféré puis l'autre, s'il est lancé.
    func kindHosting(tty: String) -> [TerminalKind] {
        if let k = live.tabs().first(where: { $0.tty == tty })?.kind { return [k] }
        let order = [preferred()] + TerminalKind.allCases.filter { $0 != preferred() }
        let running = order.filter { driver($0).isRunning }
        return running.isEmpty ? [preferred()] : running
    }

    // MARK: open / wake

    public struct OpenResult: Sendable {
        public var action: String         // "focus" ou "nouvel_onglet"
        public var command: String?
        public var outcome: ScriptOutcome
    }

    public func open(_ id: String, ask: Bool = false, localOK: Bool = false) throws -> OpenResult {
        _ = live.refreshNow()
        if let l = live.live(sessionID: id) {
            guard let tty = l.tty else { throw AgtError.refused("session vivante (pid \(l.entry.pid)) sans terminal") }
            let kinds = kindHosting(tty: tty)
            for k in kinds {
                let o = try perform(k.focus(tty: tty), on: k, ask: ask, localOK: localOK)
                if !o.ran || o.output != "absent" { return OpenResult(action: "focus", command: nil, outcome: o) }
            }
            throw AgtError.refused("session vivante (pid \(l.entry.pid), \(tty)) hors de \(kinds.map(\.name).joined(separator: " et "))")
        }
        let t = try target(id)
        let cmd = try db.read { db in
            try String.fetchOne(db, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [id])
        } ?? t.resumeCommand
        try checkResumable(t)
        guard opening.begin(id) else {
            throw AgtError.refused(L("ouverture de cette session déjà en cours : elle arrive dans un onglet"))
        }
        defer { opening.end(id) }
        do {
            let o = try newTab(command: cmd, ask: ask, localOK: localOK)
            return OpenResult(action: "nouvel_onglet", command: cmd, outcome: o)
        } catch let e as AgtError where e.isTimeout {
            // Le terminal a répondu trop tard, mais l'onglet s'ouvre souvent quand même (24/11 : réveil annoncé
            // impossible, session lancée une minute après). On attend qu'elle tourne avant de conclure.
            guard waitUntilLive(id, timeout: Self.lateOpenWait) else {
                throw AgtError.refused(L(format: "%@ ; la session n'a pas démarré depuis. Si un onglet s'ouvre plus tard, elle y reprendra.", e.message))
            }
            AgtLog.shared.info("ouverture de \(id) : onglet ouvert après le délai du terminal")
            return OpenResult(action: "nouvel_onglet", command: cmd,
                              outcome: ScriptOutcome(ran: true, output: "en_retard", handoff: nil, bundleID: preferred().bundleID))
        }
    }

    /// Attente de la session après un terminal trop lent.
    static let lateOpenWait: TimeInterval = 60

    /// Vrai dès que la session tourne (registre des processus, sans Apple Events), au plus `timeout` secondes.
    func waitUntilLive(_ id: String, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if live.refreshNow().contains(where: { $0.entry.sessionId == id }) { return true }
            Thread.sleep(forTimeInterval: 1)
        } while Date() < end
        return false
    }

    /// Sessions dont l'ouverture est en cours : un second clic ne lance pas une seconde reprise.
    final class Opening: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        func begin(_ id: String) -> Bool { lock.withLock { ids.insert(id).inserted } }
        func end(_ id: String) { lock.withLock { _ = ids.remove(id) } }
    }
    let opening = Opening()

    func checkResumable(_ t: Target) throws {
        var isDir: ObjCBool = false
        if let cwd = t.cwd, !(FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue) {
            throw AgtError.refused("le dossier \(cwd) n'existe plus (move-project ?)")
        }
        guard let tr = t.transcript, FileManager.default.fileExists(atPath: tr) else {
            throw AgtError.refused("transcript introuvable : la reprise ouvrirait une session vide")
        }
    }

    /// `wake` : `open` sur la commande mémorisée, puis suppression de l'état endormi.
    public func wake(_ id: String, ask: Bool = false, localOK: Bool = false) throws -> OpenResult {
        let asleep = try db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) } ?? false
        let r = try open(id, ask: ask, localOK: localOK)
        if asleep || r.action == "nouvel_onglet" { clearSleep([id]) }
        return r
    }

    /// Reprise sur place : l'appelant (`agco wake --here`, tapé dans l'onglet de la session endormie) lance
    /// lui-même `claude --resume` dans son terminal. Le démon vérifie et oublie l'état endormi.
    public func wakeHere(_ id: String) throws -> Target {
        _ = live.refreshNow()
        if let l = live.live(sessionID: id) { throw AgtError.refused("session déjà active (pid \(l.entry.pid)) : agco open pour y aller") }
        let t = try target(id)
        try checkResumable(t)
        clearSleep([id])
        return t
    }

    public func clearSleep(_ ids: [String]) {
        _ = try? db.write { db in
            for id in ids { try db.execute(sql: "DELETE FROM sleep_states WHERE session_id=?", arguments: [id]) }
        }
        for id in ids { legacy.removeSleeping(id) }
        onChange(["sleep_states"])
    }

    // MARK: keep

    public func keep(_ ids: [String], on: Bool) throws {
        try db.write { db in
            for id in ids {
                try db.execute(sql: "UPDATE sessions SET pinned=? WHERE id=?", arguments: [on ? 1 : 0, id])
                guard db.changesCount > 0 else { throw AgtError.notFound("session \(id) inconnue") }
            }
        }
        for id in ids { legacy.setKeep(id, title: (try? target(id))?.title, on: on) }
        onChange(["sessions"])
    }

    // MARK: sleep

    public struct SleepResult: Sendable {
        public var slept: [String] = []
        public var freedBytes: Int64 = 0
        public var skipped: [(String, String)] = []
        public var scheduled: [String] = []
        public var handoffs: [String] = []
    }

    public enum SleepReason: String, Sendable { case manuel, auto }

    /// Endort des sessions. `waitIdle` : attend la fin du tour en cours (cas `--self`), dans le démon,
    /// qui survit naturellement au processus qu'il arrête.
    public func sleep(_ ids: [String], note: String?, reason: SleepReason = .manuel, force: Bool = false,
                      waitIdle: Bool = false, localOK: Bool = false) -> SleepResult {
        _ = live.refreshNow()
        var r = SleepResult()
        for id in ids {
            guard let l = live.live(sessionID: id) else {
                let asleep = (try? db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil
                r.skipped.append((id, asleep == true ? L("déjà endormie") : L("pas vivante")))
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
            if !force && l.entry.status != "idle" {
                r.skipped.append((id, L(format: "occupée (status %@) : --force pour forcer", l.entry.status ?? "?")))
                continue
            }
            do {
                let (freed, handoff) = try stop(l, note: note, reason: reason, requireIdle: reason == .auto, localOK: localOK)
                r.slept.append(id); r.freedBytes += freed
                if let handoff { r.handoffs.append(handoff) }
            } catch let e as AgtError {
                r.skipped.append((id, e.message))
            } catch {
                r.skipped.append((id, "\(error)"))
            }
        }
        if !r.slept.isEmpty { onChange(["sleep_states", "live_processes"]) }
        return r
    }

    /// Attend que la session soit au repos après la demande, stable 2 s ; abandonne après 15 min,
    /// si le registre disparaît, si le PID est réutilisé ou si un nouveau tour démarre (port de `ccsleep --watch`).
    func waitForIdle(_ l: LiveSession, requestedAt: Int64) -> Bool {
        let deadline = Date().addingTimeInterval(900)
        var idleSince: Date?
        var seenIdle = false
        while Date() < deadline {
            guard let e = RegistryEntry.reload(configDir: l.configDir, pid: l.entry.pid), e.sessionId == l.entry.sessionId,
                  Processes.info(pid: l.entry.pid)?.startSec == l.startSec else {
                AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : session terminée avant le repos, rien à faire")
                return false
            }
            let fresh = (e.statusUpdatedAt ?? 0) >= requestedAt - 1000
            if e.status == "idle" && fresh {
                seenIdle = true
                if idleSince == nil { idleSince = Date() }
                if Date().timeIntervalSince(idleSince!) >= 2 { return true }
            } else {
                if seenIdle && e.status == "busy" {
                    AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : nouveau tour démarré, abandon")
                    return false
                }
                idleSince = nil
            }
            usleep(500_000)
        }
        AgtLog.shared.info("sleep --self \(l.entry.sessionId.prefix(8)) : toujours occupée après 15 min, abandon")
        return false
    }

    /// Arrête une session vivante. Renvoie la mémoire libérée et, le cas échéant, le script iTerm que le
    /// client doit exécuter (frappe de la commande de reprise).
    func stop(_ l: LiveSession, note: String?, reason: SleepReason, requireIdle: Bool, localOK: Bool) throws -> (Int64, String?) {
        let pid = l.entry.pid
        guard Processes.info(pid: pid)?.startSec == l.startSec else { throw AgtError.refused("processus déjà terminé") }
        if requireIdle {
            guard let e = RegistryEntry.reload(configDir: l.configDir, pid: pid), e.status == "idle" else {
                throw AgtError.refused("redevenue occupée")
            }
        }
        let t = try target(l.entry.sessionId)
        let me = getpid()
        let table = Processes.all()
        let tree = Processes.descendants(of: pid, in: table).filter { $0.pid != me }
        let freed = ([pid] + tree.map(\.pid)).reduce(Int64(0)) { $0 + (Processes.usage($1)?.footprint ?? 0) }
        let tab = l.tty.flatMap { tty in live.tabs().first { $0.tty == tty } }
        let now = nowMs()
        // Enregistrement AVANT le signal : le hook SessionEnd du logger le lit pour poser « sleeping ».
        let resume = Queries.resumeCommand(sessionID: t.id, configDir: l.configDir, cwd: l.entry.cwd ?? t.cwd)
        try db.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                VALUES(?,?,?,?,?,?,?,?,?,?)
                """, arguments: [t.id, now, resume, l.entry.cwd ?? t.cwd, l.profileID, note, reason.rawValue, freed, l.tty, l.entry.name])
        }
        legacy.writeSleeping(.init(
            session_id: t.id, profile: (l.configDir as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
            cwd: l.entry.cwd ?? t.cwd, title: t.title, name: l.entry.name, note: note, resume: resume, transcript: t.transcript,
            page_id: nil, last_message_at: t.lastMessageAt.map { Double($0) / 1000 }, slept_at: LegacyState.iso(now),
            freed_mb: Int(freed / 1_048_576), tty: l.tty,
            tab: tab.map { .init(window_slot: nil, tab: $0.tab, pane: nil, iterm_session: $0.id) }))

        if !Processes.terminate(pid, startSec: l.startSec, signal: SIGTERM, wait: stopTimeout) {
            Processes.terminate(pid, startSec: l.startSec, signal: SIGKILL, wait: killTimeout)
            if let tty = l.tty { Self.sane(tty) }
            AgtLog.shared.info("sleep \(t.id.prefix(8)) : SIGKILL après \(Int(stopTimeout)) s")
        }
        Thread.sleep(forTimeInterval: childGrace)
        // Enfants restants (serveurs MCP, LSP, shells) : seulement ceux qui ont toujours la même heure de démarrage.
        let left = tree.filter { Processes.info(pid: $0.pid)?.startSec == $0.startSec }
        for c in left { kill(c.pid, SIGTERM) }
        if !left.isEmpty {
            Thread.sleep(forTimeInterval: 2)
            for c in left where Processes.info(pid: c.pid)?.startSec == c.startSec { kill(c.pid, SIGKILL) }
        }
        AgtLog.shared.info("sleep \(t.id.prefix(8)) : endormie (\(reason.rawValue)), \(freed / 1_048_576) Mo, \(tree.count) enfants (\(left.count) arrêtés par le démon)")

        // Onglet : titre et message, puis la commande de reprise tapée sans Entrée si l'onglet est à l'invite.
        var handoff: String?
        if let tty = l.tty {
            // Commande courte : `agco wake <id> --here` reprend dans cet onglet ; `resume` reste en base (sleep_states).
            let here = Self.wakeHereCommand(t.id, fallback: resume)
            if (tab?.kind ?? .iterm) == .iterm && iterm.isRunning {
                Self.announce(tty: tty, title: t.title)
                let script = Scripts.typeAtPrompt(tty: tty, text: here)
                if let o = try? perform(script, ask: false, localOK: localOK), !o.ran { handoff = o.handoff }
            } else {
                // Terminal ne sait pas taper à l'invite sans l'accessibilité : la commande est affichée.
                Self.announce(tty: tty, title: t.title, command: here)
            }
        }
        return (freed, handoff)
    }

    /// `agco wake <8 premiers caractères> --here` quand `agco` est dans un dossier usuel du PATH de l'utilisateur
    /// (le PATH du démon n'est pas celui du shell), sinon le chemin du binaire de l'app, sinon la commande complète.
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

    /// Écrit directement dans le terminal : titre d'onglet (OSC 1) et une ligne d'explication.
    static func announce(tty: String, title: String, command: String? = nil) {
        let fd = Darwin.open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let clean = title.replacingOccurrences(of: "\u{7}", with: "").replacingOccurrences(of: "\u{1b}", with: "")
        let hint = command.map { "Pour la reprendre ici : \($0)" } ?? "Entrée pour la reprendre ici."
        let s = "\u{1b}]1;💤 \(clean)\u{7}\r\n💤 Session endormie : \(clean)\r\n   \(hint)\r\n"
        _ = s.withCString { write(fd, $0, strlen($0)) }
    }

    // MARK: import des états de l'ancien ccsleep

    /// Les sessions endormies par l'ancien `ccsleep` apparaissent comme endormies (tant qu'il reste propriétaire).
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
                // La commande du fichier n'est pas reprise : elle serait tapée telle quelle dans un onglet au réveil.
                let resume = Queries.resumeCommand(sessionID: r.session_id, configDir: configDir, cwd: r.cwd)
                try db.execute(sql: """
                    INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
                    VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session_id) DO NOTHING
                    """, arguments: [r.session_id, at.map { Int64($0.timeIntervalSince1970 * 1000) } ?? nowMs(), resume, r.cwd, pid,
                                     r.note, "manuel", r.freed_mb.map { Int64($0) * 1_048_576 }, r.tty, r.name])
                n += db.changesCount
            }
        }
        if n > 0 { onChange(["sleep_states"]) }
    }
}
