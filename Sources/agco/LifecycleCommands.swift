import AgtCore
import AgtLifecycle
import AgtLive
import ArgumentParser
import Foundation

// Actions du cycle de vie : elles passent toutes par la socket du démon (ticket 18).

/// Exécute localement un AppleScript que le démon n'a pas pu lancer faute d'autorisation « Automatisation ».
/// Le CLI tourne dans iTerm, qui a déjà le droit de se piloter. L'environnement est nettoyé des variables
/// de Claude Code : un iTerm lancé avec elles croirait toutes ses sessions sous-agents.
@discardableResult
func runLocalAppleScript(_ script: String) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-"]
    var env = ProcessInfo.processInfo.environment
    for k in env.keys where ["CLAUDECODE", "CLAUDE_CODE_", "CLAUDE_PID", "CLAUDE_EFFORT", "AI_AGENT"].contains(where: { k.hasPrefix($0) }) {
        env.removeValue(forKey: k)
    }
    p.environment = env
    let input = Pipe(), output = Pipe(), errors = Pipe()
    p.standardInput = input; p.standardOutput = output; p.standardError = errors
    do { try p.run() } catch { FileHandle.standardError.write("agco: osascript : \(error)\n".data(using: .utf8)!); return nil }
    input.fileHandleForWriting.write(script.data(using: .utf8)!)
    input.fileHandleForWriting.closeFile()
    let out = output.fileHandleForReading.readDataToEndOfFile()
    let err = errors.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        FileHandle.standardError.write("agco: AppleScript : \(String(decoding: err, as: UTF8.self))".data(using: .utf8)!)
        return nil
    }
    return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Lance les scripts rendus par le démon (`applescript`, `applescripts`, `handoffs`).
func runHandoffs(_ r: JSONValue) {
    var scripts: [String] = []
    if let s = r["applescript"]?.stringValue { scripts.append(s) }
    scripts += r["applescripts"]?.stringArray ?? []
    scripts += r["handoffs"]?.stringArray ?? []
    for s in scripts { runLocalAppleScript(s) }
}

func resolveForAction(_ ref: SessionRef) -> String {
    if ref.current {
        let db = openReadOnly()
        return ref.resolve(db)
    }
    guard let s = ref.session else { fail("indiquer une session ou --self", code: ExitCode.validationFailure.rawValue) }
    return s
}

struct OpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open",
        abstract: "Focus sur l'onglet d'une session vivante, sinon la reprend dans un nouvel onglet iTerm.")
    @OptionGroup var ref: SessionRef
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("sessions.open", ["id": .string(resolveForAction(ref)), "local_ok": true])
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        print(r["action"]?.stringValue == "focus" ? "onglet mis au premier plan" : "reprise dans un nouvel onglet : \(r["command"]?.stringValue ?? "")")
    }
}

struct SleepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sleep",
        abstract: "Endort des sessions : mémorise la reprise, arrête le processus et ses enfants.")
    @Argument(help: "Sessions (identifiants ou préfixes).") var sessions: [String] = []
    @Flag(name: .customLong("self"), help: "La session courante, une fois son tour terminé (le démon attend le repos).") var current = false
    @Option(name: .long, help: "Note gardée avec l'état endormi.") var note: String?
    @Flag(name: .long, help: "Endormir même une session occupée.") var force = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var ids = sessions
        if current {
            guard let id = currentSessionID(openReadOnly()) else { fail("session courante introuvable", code: Exit.notFound) }
            ids = [id]
        }
        guard !ids.isEmpty else { fail("indiquer des sessions ou --self", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) }), "force": .bool(force), "wait_idle": .bool(current),
                                      "local_ok": true]
        if let note { p["note"] = .string(note) }
        let r = daemonCall("sessions.sleep", .object(p))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        for s in r["slept"]?.stringArray ?? [] { print("💤 \(s.prefix(8)) endormie") }
        if let f = r["freed_bytes"]?.intValue, f > 0 { print("mémoire libérée : \(humanBytes(f))") }
        for s in r["scheduled"]?.stringArray ?? [] { print("💤 \(s.prefix(8)) sera endormie à la fin du tour en cours") }
        for k in r["skipped"]?.arrayValue ?? [] {
            print("— \(k["session"]?.stringValue?.prefix(8) ?? "?") : \(k["reason"]?.stringValue ?? "")")
        }
        if (r["slept"]?.stringArray ?? []).isEmpty && (r["scheduled"]?.stringArray ?? []).isEmpty { throw ExitCode(Exit.error) }
    }
}

struct WakeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wake", abstract: "Réveille une session endormie dans un nouvel onglet iTerm.")
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: "Oublier l'état endormi sans reprendre la session.") var forget = false
    @Flag(name: .long, help: "Reprendre dans ce terminal plutôt que dans un nouvel onglet (commande tapée par l'app à l'endormissement).") var here = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if here { try resumeHere() }
        if forget {
            let r = daemonCall("sessions.forget", ["id": .string(resolveForAction(ref))])
            if opts.json { printJSON(r); return }
            print(r["forgotten"]?.boolValue == true ? "état endormi oublié ; reprise possible par agco open" : "cette session n'était pas endormie")
            return
        }
        let r = daemonCall("sessions.wake", ["id": .string(resolveForAction(ref)), "local_ok": true])
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        print(r["action"]?.stringValue == "focus" ? "déjà réveillée : onglet mis au premier plan" : "réveillée : \(r["command"]?.stringValue ?? "")")
    }

    /// Le démon oublie l'état endormi, puis ce processus devient `claude --resume` : même onglet, même shell.
    func resumeHere() throws -> Never {
        let r = daemonCall("sessions.wake_here", ["id": .string(resolveForAction(ref))])
        guard let id = r["session"]?.stringValue, let dir = r["config_dir"]?.stringValue else { fail("réponse du démon incomplète", code: Exit.error) }
        if let cwd = r["cwd"]?.stringValue, !FileManager.default.changeCurrentDirectoryPath(cwd) {
            fail("dossier \(cwd) inaccessible", code: Exit.error)
        }
        setenv("CLAUDE_CONFIG_DIR", dir, 1)
        guard let bin = ClaudeCLI.binary() else { fail("binaire claude introuvable", code: Exit.error) }
        let args = [bin, "--resume", id]
        var argv = args.map { strdup($0) } + [nil]
        execv(bin, &argv)
        fail("lancement de claude impossible (errno \(errno))", code: Exit.error)
    }
}

struct KeepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "keep", abstract: "Épingle des sessions : jamais endormies automatiquement.")
    @Argument var sessions: [String] = []
    @Flag(name: .customLong("self")) var current = false
    @OptionGroup var opts: JSONOption
    func run() throws { try setKeep(sessions, current: current, on: true, json: opts.json) }
}

struct UnkeepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unkeep", abstract: "Retire l'épingle.")
    @Argument var sessions: [String] = []
    @Flag(name: .customLong("self")) var current = false
    @OptionGroup var opts: JSONOption
    func run() throws { try setKeep(sessions, current: current, on: false, json: opts.json) }
}

func setKeep(_ sessions: [String], current: Bool, on: Bool, json: Bool) throws {
    var ids = sessions
    if current, let id = currentSessionID(openReadOnly()) { ids = [id] }
    guard !ids.isEmpty else { fail("indiquer des sessions ou --self", code: ExitCode.validationFailure.rawValue) }
    let r = daemonCall("sessions.keep", ["ids": .array(ids.map { .string($0) }), "on": .bool(on)])
    if json { printJSON(r); return }
    print(on ? "📌 épinglée(s)" : "épingle retirée")
}

struct RestoreCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restore",
        abstract: "Recrée les onglets iTerm d'avant le redémarrage et y reprend les sessions.")
    @Flag(name: .long, help: "Taper les commandes sans les lancer.") var typeOnly = false
    @Flag(name: .long, help: "Montrer le plan et les scripts sans rien ouvrir.") var dryRun = false
    @Flag(name: .long, help: "Rouvrir aussi les sessions inactives depuis longtemps (sinon laissées endormies).") var all = false
    @Flag(name: .long, help: "Instantané du démarrage courant (essai).") var current = false
    @Option(name: .long, help: "Instantané précis (identifiant).") var snapshot: Int64?
    @Option(name: .long, help: "Secondes entre deux lancements.") var stagger: Int = 3
    @OptionGroup var opts: JSONOption

    func run() throws {
        var p: [String: JSONValue] = ["type_only": .bool(typeOnly), "dry_run": .bool(dryRun), "all": .bool(all),
                                      "current": .bool(current), "stagger": .int(Int64(stagger)), "local_ok": true]
        if let snapshot { p["snapshot"] = .int(snapshot) }
        let r = daemonCall("sessions.restore", .object(p))
        if !dryRun { runHandoffs(r) }
        if opts.json { printJSON(r); return }
        let opened = r["opened"]?.stringArray ?? [], asleep = r["left_asleep"]?.stringArray ?? []
        print("instantané \(r["snapshot_id"]?.intValue ?? 0) · \(r["windows"]?.arrayValue?.count ?? 0) fenêtres · \(opened.count) sessions \(dryRun ? "à rouvrir" : "rouvertes") · \(asleep.count) laissées endormies · \(r["already_live"]?.stringArray.count ?? 0) déjà vivantes")
    }
}

struct MoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "move", abstract: "Copie une session endormie ou arrêtée vers un autre profil.")
    @OptionGroup var ref: SessionRef
    @Option(name: .long, help: "Profil cible (libellé ou dossier).") var to: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("sessions.move", ["id": .string(resolveForAction(ref)), "to": .string(to)])
        if opts.json { printJSON(r); return }
        print("\(r["action"]?.stringValue ?? "") vers \(r["to"]?.stringValue ?? "") : \(r["transcript"]?.stringValue ?? "")")
        print("reprise : \(r["resume_command"]?.stringValue ?? "")")
    }
}

struct DeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Met une session à la corbeille et la retire de l'index.")
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: "Confirmation obligatoire.") var yes = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        guard yes else { fail("delete met les transcripts à la corbeille : relancer avec --yes", code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("sessions.delete", ["id": .string(resolveForAction(ref)), "confirm": true])
        if opts.json { printJSON(r); return }
        print("\(r["trashed"]?.stringArray.count ?? 0) éléments à la corbeille · \(r["messages_purged"]?.intValue ?? 0) messages retirés de l'index")
    }
}

struct MoveProjectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "move-project",
        abstract: "Déplace un projet et ses sessions Claude Code (dossiers projects/ de chaque profil).")
    @Argument var from: String
    @Argument var to: String
    @Flag(name: .long) var dryRun = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("projects.move", ["from": .string(from), "to": .string(to), "dry_run": .bool(dryRun)])
        if opts.json { printJSON(r); return }
        for d in r["renamed_dirs"]?.arrayValue ?? [] { print("\(dryRun ? "renommerait" : "renommé") \(d.stringArray.joined(separator: " → "))") }
        for f in r["settings_updated"]?.stringArray ?? [] { print("\(dryRun ? "mettrait à jour" : "mis à jour") \(f)") }
        for c in r["conflicts"]?.stringArray ?? [] { print("conflit : \(c) existe déjà") }
        print("\(r["sessions"]?.intValue ?? 0) sessions concernées")
    }
}

struct HibernateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hibernate", abstract: "Hibernation automatique : aperçu ou passe immédiate.")
    @Flag(name: .customLong("run"), help: "Faire une passe maintenant (sinon aperçu).") var runNow = false
    @Flag(name: .long, help: "Bilan des passes notées en mode observe (et de l'ancien ccsleep --auto).") var report = false
    @Option(name: .long, help: "Seuil d'inactivité en heures (essai, règle en heures).") var idleHours: Double?
    @Option(name: .long, help: "Règle pour l'essai : econome, equilibre, large, budget-NN (part de la RAM, de 10 à 50) ou heures.") var policy: String?
    @Option(name: .long, help: "Nombre de sessions récentes épargnées (essai).") var keepRecent: Int?
    @Option(name: .long, help: "Réactivité à la pression mémoire pour l'essai : douce, normale ou forte.") var reactivite: String?
    @Flag(name: .long, help: "Essai sans adaptation à la pression mémoire.") var sansPression = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var p: [String: JSONValue] = [:]
        if let idleHours { p["idle_hours"] = .double(idleHours) }
        if let keepRecent { p["keep_recent"] = .int(Int64(keepRecent)) }
        if let policy { p["policy"] = .string(policy) }
        if let reactivite { p["sensitivity"] = .string(reactivite) }
        if sansPression { p["adaptive"] = .bool(false) }
        if report { return printReport() }
        let r = daemonCall(runNow ? "hibernation.run" : "hibernation.preview", .object(p))
        if opts.json { printJSON(r); return }
        let mode = r["mode"]?.stringValue == "observe" ? " (observe : note sans endormir)" : ""
        print("hibernation \(r["enabled"]?.boolValue == true ? "active\(mode)" : "désactivée") · seuil \(r["threshold_h"]?.doubleValue ?? 0) h · \(r["keep_recent"]?.intValue ?? 0) récentes épargnées · une passe toutes les \(Int((r["interval_min"]?.doubleValue ?? 10).rounded())) min")
        if let pi = r["pressure_index"]?.doubleValue {
            let free = r["free_pct"]?.intValue.map { "\($0) % de mémoire libre" } ?? "mémoire libre inconnue"
            let alert = switch r["macos_level"]?.intValue ?? 1 { case 4: ", alerte critique de macOS"; case 2: ", alerte de macOS"; default: "" }
            let how = r["adaptive"]?.boolValue == false ? "adaptation coupée" : "réactivité \(r["sensitivity"]?.stringValue ?? "normale")"
            print("pression mémoire \(Int((pi * 100).rounded())) % (\(free)\(alert)) · \(how)")
        }
        if let budget = r["budget_bytes"]?.intValue {
            print("règle \(r["policy"]?.stringValue ?? "?") · sessions vivantes \(humanBytes(r["total_bytes"]?.intValue)) pour un budget de \(humanBytes(budget)) (RAM \(humanBytes(r["ram_bytes"]?.intValue)))")
        }
        for c in r["candidates"]?.arrayValue ?? [] {
            let reason = c["reason"]?.stringValue
            print("\(reason == nil ? "💤" : "  ") \(c["session_id"]?.stringValue?.prefix(8) ?? "") \(pad(String(format: "%.1f h", c["idle_h"]?.doubleValue ?? 0), 9)) \(pad(humanBytes(c["rss_bytes"]?.intValue), 9)) \(pad(c["title"]?.stringValue ?? "", 50)) \(reason ?? "à endormir")")
        }
        if let s = r["slept"]?.stringArray, !s.isEmpty { print("endormies : \(s.count)") }
    }
}

extension HibernateCommand {
    func printReport() {
        let r = daemonCall("hibernation.report")
        if opts.json { printJSON(r); return }
        let runs = r["runs"]?.intValue ?? 0
        guard runs > 0 else { print("aucune passe notée"); return }
        let df = DateFormatter(); df.dateFormat = "dd/MM HH:mm"
        func d(_ v: JSONValue?) -> String { df.string(from: Date(timeIntervalSince1970: Double(v?.intValue ?? 0) / 1000)) }
        print("\(runs) passes du \(d(r["first_at"])) au \(d(r["last_at"])) · modes : \((r["modes"]?.stringArray ?? []).joined(separator: ", ")) · pression mémoire \((r["pressure_runs"]?.intValue ?? 0) * 100 / Int64(runs)) % des passes")
        print("Mémoire libérable par passe : \(String(format: "%.1f", Double(r["median_candidates_mb"]?.intValue ?? 0) / 1024)) Go en médiane, \(String(format: "%.1f", Double(r["max_candidates_mb"]?.intValue ?? 0) / 1024)) Go au plus")
        if let n = r["slept"]?.intValue, n > 0 { print("Endormies pour de vrai : \(n)") }
        let rows = r["rows"]?.arrayValue ?? []
        let back = rows.filter { $0["back_at"]?.intValue != nil }
        let day = back.filter { ($0["back_at"]?.intValue ?? 0) - ($0["flagged_at"]?.intValue ?? 0) < 86_400_000 }
        print("\n\(rows.count) sessions auraient été endormies ; tu es revenu à \(back.count), dont \(day.count) dans la journée.\n")
        for x in rows {
            let delay = x["back_at"]?.intValue.map { formatSpan(($0 - (x["flagged_at"]?.intValue ?? 0)) / 1000) } ?? "-"
            print("  \(d(x["flagged_at"]))  \(pad(String(format: "%.0f h", x["idle_h"]?.doubleValue ?? 0), 6)) \(pad("\(x["mb"]?.intValue ?? 0) Mo", 8)) retour \(pad(delay, 7)) \(x["session_id"]?.stringValue?.prefix(8) ?? "")  \((x["title"]?.stringValue ?? "").prefix(60))")
        }
    }
}

func formatSpan(_ s: Int64) -> String {
    s < 3600 ? "\(s / 60) min" : s < 86_400 ? "\(s / 3600) h" : "\(s / 86_400) j"
}

struct ITermCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "iterm", abstract: "Autorisation et capture de la disposition iTerm.",
        subcommands: [ITermStatusCommand.self, ITermCaptureCommand.self])
}

struct ITermStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Autorisation « Automatisation » du démon sur iTerm.")
    @Flag(name: .long, help: "Afficher la demande d'autorisation si elle n'a jamais été faite.") var ask = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("iterm.status", ["ask": .bool(ask)])
        if opts.json { printJSON(r); return }
        print("iTerm \(r["running"]?.boolValue == true ? "lancé" : "fermé") · autorisation du démon : \(r["permission"]?.stringValue ?? "?")")
    }
}

/// `agco terminal [auto|iterm|terminal]` : terminal des nouveaux onglets (reprise, réveil, ajout de compte).
struct TerminalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "terminal",
        abstract: "Terminal piloté : iTerm2 ou Terminal (automatique : iTerm2 s'il est installé).")
    @Argument(help: "auto, iterm ou terminal ; sans valeur, affiche le réglage.") var choice: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        if let c = choice {
            guard ["auto", "iterm", "terminal"].contains(c) else { throw ValidationError("valeur attendue : auto, iterm ou terminal") }
            _ = daemonCall("settings.set", ["key": "terminal.app", "value": .string(c)])
        }
        let it = daemonCall("iterm.status", ["app": "iterm"])
        let te = daemonCall("iterm.status", ["app": "terminal"])
        if opts.json { printJSON(.object(["iterm": it, "terminal": te])); return }
        let pref = it["preferred"]?.stringValue == "terminal" ? "Terminal" : "iTerm2"
        print("réglage : \(it["setting"]?.stringValue ?? "auto") · nouveaux onglets dans \(pref)")
        for (name, r) in [("iTerm2", it), ("Terminal", te)] {
            let state = r["installed"]?.boolValue == false ? "absent" : r["running"]?.boolValue == true ? "lancé" : "fermé"
            let perm = ["granted": "accordée", "denied": "refusée", "a_demander": "à demander", "iterm_ferme": "—"][r["permission"]?.stringValue ?? ""] ?? "?"
            print("\(name) : \(state) · autorisation du démon : \(perm)")
        }
    }
}

struct ITermCaptureCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "capture",
        abstract: "Capture la disposition maintenant (par le démon, sinon depuis ce terminal).")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("iterm.status")
        let r: JSONValue
        if st["permission"]?.stringValue == "granted" {
            r = daemonCall("iterm.capture")
        } else {
            guard st["running"]?.boolValue == true else { fail("iTerm2 n'est pas lancé", code: Exit.error) }
            guard let out = runLocalAppleScript(Snapshots.layoutScript) else { fail("lecture d'iTerm impossible", code: Exit.error) }
            r = daemonCall("iterm.store_layout", ["applescript_output": .string(out)])
        }
        if opts.json { printJSON(r); return }
        if let id = r["stored"]?.intValue { print("instantané \(id) enregistré") } else { print("disposition inchangée : rien d'enregistré") }
    }
}
