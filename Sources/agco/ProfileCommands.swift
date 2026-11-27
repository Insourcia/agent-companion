import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// Plusieurs comptes Claude (spec multi-comptes) : un profil par compte, configuration partagée, choix du profil.
struct ProfilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "profiles",
        abstract: "Profils Claude Code : un par compte, configuration partagée, choix du profil des nouvelles sessions.",
        subcommands: [ProfilesListCommand.self, ProfilesAddCommand.self, ProfilesShareCommand.self, ProfilesPickCommand.self, ProfilesPinCommand.self],
        defaultSubcommand: ProfilesListCommand.self)
}

/// Profil désigné par son libellé, son dossier ou son numéro.
func resolveProfile(_ s: String) -> (id: Int64, label: String, dir: String) {
    let rows = (try? openReadOnly().read { try ProfileRow.fetchAll($0) }) ?? []
    let norm = AgentPathNorm.expand(s)
    if let r = rows.first(where: { $0.displayLabel == s || $0.label == s || $0.configDir == norm || String($0.id) == s
        || ($0.configDir as NSString).lastPathComponent == s || ($0.configDir as NSString).lastPathComponent == ".\(s)" }) {
        return (r.id, r.displayLabel, r.configDir)
    }
    fail("profil \(s) inconnu (agco profiles pour la liste)", code: Exit.error)
}

enum AgentPathNorm {
    static func expand(_ s: String) -> String { ((s as NSString).expandingTildeInPath as NSString).standardizingPath }
}

struct ProfilesListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "Profils, compte de chacun, profil épinglé.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let (rows, pinned, switches) = try db.read { db -> ([ProfileRow], String?, [Int64: [(uuid: String, email: String?)]]) in
            let rows = try ProfileRow.fetchAll(db)
            var others: [Int64: [(uuid: String, email: String?)]] = [:]
            for r in rows { others[r.id] = (try? AccountSwitch.others(db, profileID: r.id)) ?? [] }
            return (rows, try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='profiles.pinned'"), others)
        }
        if opts.json { emitJSON("profiles", rows); return }
        for r in rows where r.agent == "claude-code" {
            let twins = rows.filter { $0.id != r.id && $0.accountUUID != nil && $0.accountUUID == r.accountUUID }.map(\.displayLabel)
            var line = "\(r.enabled ? "●" : "○") \(r.displayLabel.padding(toLength: 14, withPad: " ", startingAt: 0)) \(r.configDir)"
            if let e = r.accountEmail { line += "  \(e)" } else if r.accountUUID == nil { line += "  (pas encore connecté)" }
            if !twins.isEmpty { line += "  · même compte que \(twins.joined(separator: ", "))" }
            if pinned == String(r.id) { line += "  📌" }
            print(line)
            // Comptes vus avant un `/login` sur un autre : mieux vaut un dossier par compte.
            let seen = (switches[r.id] ?? []).filter { o in !rows.contains { $0.id != r.id && $0.accountUUID == o.uuid } }
            if !seen.isEmpty {
                print("    ce dossier a aussi vu \(seen.map { $0.email ?? "le compte \($0.uuid.prefix(8))" }.joined(separator: ", ")) :"
                      + " agco profiles add <nom> --share-from \(r.displayLabel) pour lui donner son dossier")
            }
        }
    }
}

struct ProfilesAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add",
        abstract: "Ajoute un compte Claude : crée ~/.claude-<nom>, partage la configuration, ouvre un onglet pour la connexion.")
    @Argument(help: "Nom du profil (dossier ~/.claude-<nom>).") var name: String
    @Option(name: .customLong("share-from"), help: "Profil dont partager la configuration (skills, CLAUDE.md, agents, commandes, mémoire, serveurs MCP).") var shareFrom: String?
    @Flag(name: .customLong("no-open"), help: "Ne pas ouvrir d'onglet : afficher seulement la commande de connexion.") var noOpen = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        var params: [String: JSONValue] = ["name": .string(name), "open": .bool(!noOpen), "local_ok": true]
        if let shareFrom { params["share_from"] = .int(resolveProfile(shareFrom).id) }
        let r = daemonCall("profiles.add", .object(params))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        print("profil \(r["label"]?.stringValue ?? name) créé : \(r["config_dir"]?.stringValue ?? "")")
        if let s = r["shared"], s != .null { printShare(s) }
        print(noOpen ? "connexion : \(r["login_command"]?.stringValue ?? "")"
                     : "onglet ouvert : connecte-toi avec l'autre compte quand Claude Code le propose.")
    }
}

func printShare(_ s: JSONValue) {
    let list: (String) -> String = { k in (s[k]?.stringArray ?? []).joined(separator: ", ") }
    if !list("linked").isEmpty { print("  liés : \(list("linked"))") }
    if !list("already").isEmpty { print("  déjà partagés : \(list("already"))") }
    if !list("skipped").isEmpty { print("  laissés tels quels (différents des deux côtés) : \(list("skipped"))") }
    if s["settings_copied"]?.boolValue == true { print("  settings.json copié") }
    if !list("mcp_added").isEmpty { print("  serveurs MCP ajoutés : \(list("mcp_added"))") }
    if !list("memory_linked").isEmpty { print("  mémoire partagée : \((s["memory_linked"]?.stringArray ?? []).count) projet(s)") }
}

struct ProfilesShareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "share",
        abstract: "Partage la configuration d'un profil avec un autre, sans rien écraser.")
    @Argument(help: "Profil source.") var from: String
    @Argument(help: "Profil cible.") var to: String
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("profiles.share", ["from": .int(resolveProfile(from).id), "to": .int(resolveProfile(to).id)])
        if opts.json { printJSON(r); return }
        print("\(r["from"]?.stringValue ?? from) → \(r["to"]?.stringValue ?? to)")
        if let rep = r["report"] { printShare(rep) }
        if let m = r["mcp_skipped"]?.stringValue { print("  \(m)") }
    }
}

struct ProfilesPickCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pick",
        abstract: "Profil d'une nouvelle session : l'épinglé, sinon celui qui garde le plus de marge.")
    @Flag(name: .long, help: "N'écrire que le dossier (fonction claude du shell) ; rien si l'app ne sait pas.") var quiet = false
    @Option(name: .long, help: "Session reprise : le profil qui garde son transcript.") var resume: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let params: JSONValue = .object(resume.map { ["resume": .string($0)] } ?? [:])
        if quiet {
            // Appelé à chaque lancement de claude : jamais d'erreur affichée, jamais d'attente sur un démon absent.
            guard let r = try? AgtClient().call("profiles.pick", params), let dir = r["config_dir"]?.stringValue else { return }
            print(dir)
            return
        }
        let r = daemonCall("profiles.pick", params)
        if opts.json { printJSON(r); return }
        guard let dir = r["config_dir"]?.stringValue else { print("aucun profil avec un relevé récent : claude partira sur ~/.claude"); return }
        print("\(r["label"]?.stringValue ?? "?") (\(dir))\(r["resume"]?.boolValue == true ? " · garde cette session" : r["pinned"]?.boolValue == true ? " · épinglé" : " · le plus de marge")")
    }
}

struct ProfilesPinCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pin",
        abstract: "Épingle le profil des nouvelles sessions, ou revient au choix automatique (--auto).")
    @Argument(help: "Profil à épingler.") var profile: String?
    @Flag(name: .long, help: "Choix automatique : le profil qui garde le plus de marge.") var auto = false
    func run() throws {
        guard auto != (profile != nil) else { fail("indiquer un profil ou --auto", code: ExitCode.validationFailure.rawValue) }
        let p = profile.map(resolveProfile)
        _ = daemonCall("profiles.pin", p.map { ["id": .int($0.id)] } ?? .object([:]))
        print(p.map { "📌 nouvelles sessions sur \($0.label)" } ?? "choix automatique : le profil qui garde le plus de marge")
    }
}

/// Fonction `claude` du shell : choisit le profil avant de lancer Claude Code (spec multi-comptes, étape 4).
struct ShellCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "shell",
        abstract: "Fonction claude du shell : demande à l'app quel profil utiliser avant de lancer Claude Code.",
        subcommands: [ShellStatusCommand.self, ShellInstallCommand.self, ShellUninstallCommand.self], defaultSubcommand: ShellStatusCommand.self)
}

func agcoPath() -> String {
    URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
}

struct ShellStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Fonction installée ou non.")
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        print(ShellHook.installed(rc: rc) ? "installée dans \(rc)" : "non installée (agco shell install)")
    }
}

struct ShellInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: "Ajoute la fonction claude au fichier de démarrage du shell.")
    @Flag(name: .long, help: "Remplacer une commande claude déjà définie dans le fichier.") var force = false
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        let changed: Bool
        do { changed = try ShellHook.install(rc: rc, agco: agcoPath(), force: force) }
        catch let c as ShellHook.Conflict { fail("\(c) Pour remplacer quand même : agco shell install --force", code: 1) }
        print(changed ? "fonction claude ajoutée à \(rc) : ouvre un nouveau terminal (ou source \(rc))" : "déjà à jour dans \(rc)")
    }
}

struct ShellUninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Retire la fonction claude.")
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        print(try ShellHook.uninstall(rc: rc) ? "fonction claude retirée de \(rc)" : "rien à retirer dans \(rc)")
    }
}
