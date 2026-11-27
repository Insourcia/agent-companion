import AgtCore
import AgtLive
import AppKit
import ArgumentParser
import Foundation
import GRDB

// Lectures : la base en lecture seule, sans passer par le démon (ticket 18).

func openReadOnly() -> DatabaseQueue {
    let paths = AgtPaths()
    guard FileManager.default.fileExists(atPath: paths.database.path) else {
        fail("base absente (\(paths.database.path)) : le démon n'a encore rien indexé", code: Exit.error)
    }
    do { return try AgtDatabase.openReader(paths: paths) } catch {
        fail("lecture de la base impossible : \(error)", code: Exit.error)
    }
}

func emitJSON<T: Encodable>(_ key: String, _ value: T) {
    var o: [String: JSONValue] = ["schema_version": .int(Int64(AgtSchema.version))]
    o[key] = (try? JSONValue.from(value)) ?? .null
    printJSON(.object(o))
}

/// Désignation d'une session : identifiant complet, préfixe unique ou `--self`.
struct SessionRef: ParsableArguments {
    @Argument(help: "Identifiant complet ou préfixe unique de la session.") var session: String?
    @Flag(name: .customLong("self"), help: "Session courante (CLAUDE_SESSION_ID, à défaut le processus parent).") var current = false

    func resolve(_ db: DatabaseQueue) -> String {
        if current {
            guard let id = currentSessionID(db) else { fail("session courante introuvable", code: Exit.notFound) }
            return id
        }
        guard let s = session else { fail("indiquer une session ou --self", code: ExitCode.validationFailure.rawValue) }
        do { return try db.read { try Queries.resolveSession($0, s) } } catch let e as Queries.Resolve {
            if case .ambiguous = e { fail(e.description, code: Exit.error) }
            fail(e.description, code: Exit.notFound)
        } catch { fail("\(error)", code: Exit.error) }
    }
}

/// `CLAUDE_SESSION_ID`, sinon le premier ancêtre présent dans le registre `sessions/<pid>.json` d'un profil.
func currentSessionID(_ db: DatabaseQueue) -> String? {
    let env = ProcessInfo.processInfo.environment
    if let id = env["CLAUDE_SESSION_ID"] ?? env["CLAUDE_CODE_SESSION_ID"], !id.isEmpty { return id }
    let dirs = ((try? db.read { try ProfileRow.fetchAll($0) }) ?? []).map(\.configDir)
    var pid = getppid()
    for _ in 0..<12 {
        guard pid > 1 else { break }
        for d in dirs {
            let f = "\(d)/sessions/\(pid).json"
            if let data = FileManager.default.contents(atPath: f),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let sid = o["sessionId"] as? String {
                return sid
            }
        }
        pid = parentPID(of: pid)
    }
    return nil
}

func parentPID(of pid: pid_t) -> pid_t {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
    return info.kp_eproc.e_ppid
}

/// Durée relative (« il y a 3 h ») et dates lisibles.
func ago(_ ms: Int64?) -> String {
    guard let ms else { return "—" }
    let s = Double(nowMs() - ms) / 1000
    if s < 60 { return "à l'instant" }
    if s < 3600 { return "il y a \(Int(s / 60)) min" }
    if s < 86400 { return "il y a \(Int(s / 3600)) h" }
    if s < 86400 * 30 { return "il y a \(Int(s / 86400)) j" }
    return dateString(ms)
}

func dateString(_ ms: Int64?) -> String {
    guard let ms else { return "—" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "fr_FR")
    f.dateFormat = "dd/MM/yyyy HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

func stateSymbol(_ s: SessionState) -> String {
    switch s {
    case .vivante: return "●"
    case .inactive: return "◐"
    case .endormie: return "☾"
    case .arretee: return "○"
    case .archivee: return "▫"
    }
}

/// `--since` : durée (« 3d », « 12h », « 30m ») ou date AAAA-MM-JJ.
func parseSince(_ s: String?) -> Int64? {
    guard let s, !s.isEmpty else { return nil }
    if let unit = s.last, let n = Double(s.dropLast()) {
        let mult: Double? = ["m": 60, "h": 3600, "d": 86400, "j": 86400, "w": 604800][String(unit)]
        if let mult { return nowMs() - Int64(n * mult * 1000) }
    }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    if let d = f.date(from: s) { return Int64(d.timeIntervalSince1970 * 1000) }
    fail("--since attend une durée (3d, 12h, 30m) ou une date AAAA-MM-JJ", code: ExitCode.validationFailure.rawValue)
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n - 1)) + "…" : s + String(repeating: " ", count: n - s.count)
}

func humanBytes(_ b: Int64?) -> String {
    guard let b, b > 0 else { return "—" }
    let mb = Double(b) / 1_048_576
    return mb >= 1024 ? String(format: "%.1f Go", mb / 1024) : String(format: "%.0f Mo", mb)
}

struct SessionsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sessions", abstract: "Liste des sessions de tous les profils.")
    @Flag(name: .long, help: "Sessions vivantes seulement.") var live = false
    @Flag(name: .long, help: "Sessions endormies seulement.") var asleep = false
    @Flag(name: .long, help: "Sessions arrêtées ou archivées.") var archived = false
    @Flag(name: .long, help: "Sessions épinglées seulement.") var pinned = false
    @Option(name: .long, help: "Profil (libellé ou dossier).") var profile: String?
    @Option(name: .long, help: "Projet (chemin ou partie du chemin).") var project: String?
    @Option(name: .long, help: "Activité depuis (3d, 12h, AAAA-MM-JJ).") var since: String?
    @Option(name: .long, help: "Nombre maximal de sessions.") var limit: Int?
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var f = SessionFilter()
        f.scope = live ? .live : asleep ? .asleep : archived ? .archived : .all
        f.profile = profile; f.project = project; f.since = parseSince(since); f.limit = limit; f.pinnedOnly = pinned
        var list = try db.read { try Queries.sessions($0, filter: f) }
        fillITermTabs(&list)
        if opts.json { emitJSON("sessions", list); return }
        if list.isEmpty { print("Aucune session."); return }
        for s in list {
            let subs = s.subagentCount > 0 ? " (\(s.subagentCount))" : ""
            let tab = s.itermTab.map { "F\(s.itermWindow ?? 0)·O\($0)" } ?? (s.pid != nil ? "—" : "")
            let mark = s.isWaiting ? "✋" : stateSymbol(s.state)
            print("\(mark) \(s.id.prefix(8))  \(pad(s.title + subs, 52)) \(live || s.pid != nil ? pad(tab, 10) : "") \(pad(s.projectName, 22)) \(pad(ago(s.lastMessageAt), 14)) \(String(format: "%5d", s.messageCount)) msg  \(s.profiles.joined(separator: ","))\(s.pinned ? "  📌" : "")")
        }
    }
}

struct ShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Fiche d'une session.")
    @OptionGroup var ref: SessionRef
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        let id = ref.resolve(db)
        guard let d = try db.read({ try Queries.detail($0, id: id) }) else { fail("session \(id) introuvable", code: Exit.notFound) }
        if opts.json { emitJSON("session", d); return }
        let s = d.summary
        print("\(s.title)")
        print("\(stateSymbol(s.state)) \(s.state.label) · \(s.id)")
        if let w = s.waitingFor { print("✋ \(Waiting.label(w, since: s.statusSince))") }
        print("projet   \(s.project ?? "—")\(s.gitBranch.map { " (\($0))" } ?? "")")
        print("période  \(dateString(s.startedAt)) → \(dateString(s.lastMessageAt)) · \(s.messageCount) messages · \(d.toolCallCount) appels d'outils")
        print("modèle   \(s.model ?? "—") · tokens \(s.tokensIn) entrée / \(s.tokensOut) sortie" + (s.costUSD.map { String(format: " · %.2f $ au tarif API", $0) } ?? ""))
        if let pid = s.pid { print("processus pid \(pid) · \(s.tty ?? "sans tty") · \(humanBytes(s.rssBytes))") }
        for t in d.texts where t.value != nil {
            print("\n\(t.field.uppercased()) (\(t.origin == .utilisateur ? "modifié par toi" : "généré"))\n\(t.value!)")
        }
        if !d.openPoints.isEmpty {
            print("\nPOINTS OUVERTS")
            for (i, p) in d.openPoints.enumerated() { print("  \(i + 1). [\(p.done ? "x" : " ")] \(p.text)\(p.origin == "utilisateur" ? " (écrit par toi)" : "")") }
        }
        print("\nCOPIES")
        for c in d.copies where !c.isSubagent { print("  \(pad(c.profile, 12)) \(pad(c.state, 11)) \(humanBytes(c.size))  \(c.path)") }
        if !d.subagents.isEmpty {
            print("\nSOUS-AGENTS")
            for a in d.subagents { print("  \(pad(a.type ?? "?", 18)) \(pad(a.model ?? "—", 20)) \(a.messageCount) msg  \(a.id)") }
        }
        if !d.files.isEmpty {
            print("\nFICHIERS TOUCHÉS (\(d.files.count))")
            for f in d.files.prefix(15) { print("  \(pad(f.op, 13)) ×\(f.count)  \(f.path)") }
        }
        if let r = d.resumeCommand { print("\nREPRISE\n  \(r)") }
    }
}

struct ResumeCommandCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume-command", abstract: "Commande de reprise d'une session.")
    @OptionGroup var ref: SessionRef
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        let id = ref.resolve(db)
        guard let d = try db.read({ try Queries.detail($0, id: id) }) else { fail("session \(id) introuvable", code: Exit.notFound) }
        guard let cmd = d.resumeCommand else { fail("session archivée : plus aucun transcript, pas de reprise possible", code: Exit.error) }
        if opts.json { emitJSON("resume_command", cmd) } else { print(cmd) }
    }
}

struct SearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "search", abstract: "Recherche plein texte : prompts, réponses, appels d'outils.")
    @Argument(help: "Requête (termes, \"phrase exacte\", OR, NOT, préfixe*).") var query: [String]
    @Option(name: .long, help: "Projet (chemin ou partie du chemin).") var project: String?
    @Option(name: .long, help: "Profil (libellé ou dossier).") var profile: String?
    @Option(name: .long, help: "Depuis (3d, 12h, AAAA-MM-JJ).") var since: String?
    @Option(name: .long, help: "Type : prompt, reponse, outil (répétable).") var kind: [String] = []
    @Option(name: .long, help: "Nombre maximal de résultats (5 par défaut avec --nl).") var limit: Int?
    @Flag(name: [.customLong("nl"), .customLong("modele")],
          help: "Question en langage naturel : le modèle choisit les mots, l'index cherche, le modèle trie les sessions trouvées.")
    var nl = false
    @Option(name: .long, help: "Avec --nl : session à écarter (répétable). La session courante l'est d'office.") var exclude: [String] = []
    @OptionGroup var opts: JSONOption

    func run() throws {
        if nl { return runNL() }
        let db = openReadOnly()
        var o = Queries.SearchOptions()
        o.project = project; o.profile = profile; o.since = parseSince(since); o.limit = limit ?? 50
        o.kinds = kind.isEmpty ? nil : kind
        let r: SearchResult
        do { r = try db.read { try Queries.search($0, query: query.joined(separator: " "), options: o) } } catch {
            fail("requête invalide : \(error)", code: Exit.error)
        }
        if opts.json { emitJSON("search", r); return }
        let shown = r.groups.reduce(0) { $0 + $1.hits.count }
        print("\(r.total) résultats dans \(r.groups.count) sessions\(shown < r.total ? " (\(shown) affichés)" : "") · \(String(format: "%.0f", r.elapsedMs)) ms")
        for g in r.groups {
            print("\n\(stateSymbol(g.session.state)) \(g.session.id.prefix(8))  \(g.session.title)  — \(g.session.projectName), \(g.session.profiles.joined(separator: ","))")
            for h in g.hits.prefix(5) { print("    \(pad(h.kind, 8)) \(dateString(h.ts))  \(h.snippet)") }
            if g.hits.count > 5 { print("    … \(g.hits.count - 5) autres") }
        }
        if r.groups.isEmpty { print("Ni la réflexion, ni les sorties d'outils, ni les sous-agents ne sont indexés.") }
    }

    /// Recherche par le modèle, par le démon (il tient le moteur LLM et ses clés).
    func runNL() {
        let db = openReadOnly()
        var p: [String: JSONValue] = ["question": .string(query.joined(separator: " ")), "trigger": "cli"]
        if let project { p["project"] = .string(project) }
        if let profile { p["profile"] = .string(profile) }
        if let s = parseSince(since) { p["since"] = .int(s) }
        if let limit { p["limit"] = .int(Int64(limit)) }
        // La session d'où part la recherche contient la question : elle se trouverait elle-même.
        let excluded = exclude + [currentSessionID(db)].compactMap { $0 }
        if !excluded.isEmpty { p["exclude"] = .array(excluded.map { .string($0) }) }
        let r = daemonCallLong("search.nl", .object(p))
        if opts.json { emitJSON("search_nl", r); return }
        let queries = r["queries"]?.stringArray ?? []
        print("Requêtes : " + queries.map { "« \($0) »" }.joined(separator: " · "))
        if r["since"]?.intValue != nil || r["until"]?.intValue != nil {
            print("Période : \(dateString(r["since"]?.intValue)) → \(dateString(r["until"]?.intValue))")
        }
        let results = r["results"]?.arrayValue ?? []
        let ranked = r["ranked"]?.boolValue == true
        let secs = String(format: "%.1f", (r["elapsedMs"]?.doubleValue ?? 0) / 1000)
        let candidates = r["candidateCount"]?.intValue ?? 0
        let echoes = r["echoesDropped"]?.intValue ?? 0
        print("\(results.count) session\(results.count > 1 ? "s" : "") \(ranked ? "retenue\(results.count > 1 ? "s" : "") par le modèle" : "classée\(results.count > 1 ? "s" : "") par l'index")"
              + " sur \(candidates) candidate\(candidates > 1 ? "s" : "")"
              + (echoes > 0 ? " · \(echoes) écho\(echoes > 1 ? "s" : "") de recherche écarté\(echoes > 1 ? "s" : "")" : "") + " · \(secs) s")
        for h in results { printNLHit(h, detailed: true) }
        let others = r["others"]?.arrayValue ?? []
        if !others.isEmpty {
            print("\nAutres sessions où les mots apparaissent :")
            for h in others.prefix(5) { printNLHit(h, detailed: false) }
        }
        for n in r["notes"]?.stringArray ?? [] { print("\n⚠︎ \(n)") }
    }

    func printNLHit(_ h: JSONValue, detailed: Bool) {
        let s = h["session"]
        let state = (s?["state"]?.stringValue).flatMap(SessionState.init(rawValue:)).map(stateSymbol) ?? "?"
        let id = String((s?["id"]?.stringValue ?? "?").prefix(8))
        let where_ = [s?["project"]?.stringValue.map { ($0 as NSString).lastPathComponent }, (s?["profiles"]?.stringArray ?? []).joined(separator: ",")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        let last = dateString(s?["lastMessageAt"]?.intValue)
        guard detailed else {
            print("  \(state) \(id)  \(s?["title"]?.stringValue ?? "")  — \(where_), \(last)")
            return
        }
        print("\n\(state) \(id)  \(s?["title"]?.stringValue ?? "")  — \(where_), \(last)")
        if let reason = h["reason"]?.stringValue { print("    pourquoi : \(reason)") }
        if let e = h["excerpt"] {
            print("    \(pad(e["kind"]?.stringValue == "prompt" ? "prompt" : "réponse", 8)) \(dateString(e["ts"]?.intValue))  \(e["snippet"]?.stringValue ?? "")")
        }
        if let cmd = h["resumeCommand"]?.stringValue { print("    reprise : \(cmd)") }
    }
}

struct DaemonReindexCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reindex", abstract: "Vide puis reconstruit une session ou toute la base, et l'index.")
    @Option(name: .long, help: "Une seule session (identifiant ou préfixe).") var session: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let s = session { params["session"] = .string(s) }
        let r = daemonCall("daemon.reindex", .object(params))
        if opts.json { printJSON(.object(["schema_version": .int(Int64(AgtSchema.version)), "reindex": r])); return }
        print("réindexé : \(r["files"]?.intValue ?? 0) fichiers, \(r["inserted"]?.intValue ?? 0) messages, \(r["errors"]?.intValue ?? 0) erreurs, \(r["elapsed_ms"]?.intValue ?? 0) ms")
    }
}

/// Onglets iTerm des sessions vivantes. Le démon les joint lui-même quand il a l'autorisation
/// « Automatisation » ; sinon le CLI, qui tourne dans iTerm, lit la liste et joint par tty.
func fillITermTabs(_ list: inout [SessionSummary]) {
    guard list.contains(where: { $0.pid != nil && $0.itermSessionID == nil && $0.tty != nil }) else { return }
    for kind in TerminalKind.allCases {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).isEmpty,
              let out = runLocalAppleScript(kind.listSessions()) else { continue }
        let tabs = Scripts.parseSessions(out)
        // Rang de fenêtre stable : ordre des identifiants de fenêtre.
        let windows = Array(Set(tabs.map(\.window))).sorted()
        for i in list.indices where list[i].pid != nil && list[i].itermSessionID == nil {
            guard let tty = list[i].tty, let t = tabs.first(where: { $0.tty == tty }) else { continue }
            list[i].itermSessionID = t.id
            list[i].itermWindow = (windows.firstIndex(of: t.window) ?? 0) + 1
            list[i].itermTab = t.tab
        }
    }
}
