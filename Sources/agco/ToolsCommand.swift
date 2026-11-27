import AgtCore
import ArgumentParser
import Foundation

/// Après la v1 : `agco costs`, `agco mcp`, `agco hooks`.
struct CostsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "costs",
        abstract: "Coût par projet sur une période (coût des sessions réparti au prorata des tokens de la période).")
    @Option(name: .long, help: "Période en jours.") var days = 30
    @Option(name: .long, help: "Nombre de projets.") var limit = 15
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("costs.projects", ["days": .int(Int64(days))])
        if opts.json { printJSON(r); return }
        let rows = (r.arrayValue ?? []).prefix(limit)
        let total = (r.arrayValue ?? []).compactMap { $0["costUSD"]?.doubleValue }.reduce(0, +)
        print("Coût par projet, \(days) derniers jours : \(String(format: "%.2f", total)) $ au total")
        for p in rows {
            let name = (p["project"]?.stringValue.map { ($0 as NSString).lastPathComponent } ?? "sans projet").padding(toLength: 28, withPad: " ", startingAt: 0)
            let cost = p["costUSD"]?.doubleValue.map { String(format: "%9.2f $", $0) } ?? "        — "
            let tok = Double(p["tokens"]?.intValue ?? 0) / 1_000_000
            print("  \(name) \(cost)  \(String(format: "%8.1f", tok)) M tokens  \(p["sessions"]?.intValue ?? 0) sessions")
        }
    }
}

struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp",
        abstract: "Serveurs MCP déclarés dans les profils et les projets, avec leur usage sur 30 jours (lecture seule).",
        discussion: "Les valeurs d'env et de headers ne sont jamais affichées : seulement leurs noms.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("tools.mcp", .object([:]))
        if opts.json { printJSON(r); return }
        // Un serveur déclaré à l'identique dans plusieurs profils tient sur une ligne.
        var seen: [String: [String]] = [:]
        var order: [JSONValue] = []
        for s in r["servers"]?.arrayValue ?? [] {
            let k = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
            if seen[k] == nil { order.append(s) }
            let place = s["scope"]?.stringValue == "utilisateur" ? (s["profile"]?.stringValue ?? "?")
                : "\(s["scope"]?.stringValue == "fichier" ? "dépôt" : "projet") \((s["project"]?.stringValue as NSString?)?.lastPathComponent ?? "?")"
            if seen[k]?.contains(place) != true { seen[k, default: []].append(place) }
        }
        for s in order {
            let k = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
            let calls = s["calls30d"]?.intValue ?? 0
            let used = calls > 0 ? "\(calls) appel\(calls > 1 ? "s" : "") en 30 j, dernier \(formatAgo(s["lastUsedAt"]?.intValue ?? 0))" : "inutilisé depuis 30 j"
            print("\(s["name"]?.stringValue ?? "?") · \(s["transport"]?.stringValue ?? "?") · \(seen[k]!.joined(separator: ", ")) · \(used)")
            print("  \(String((s["target"]?.stringValue ?? "").prefix(110)))")
            var secrets: [String] = []
            let env = s["envKeys"]?.stringArray ?? [], headers = s["headerKeys"]?.stringArray ?? []
            if !env.isEmpty { secrets.append("env : \(env.joined(separator: ", "))") }
            if !headers.isEmpty { secrets.append("en-têtes : \(headers.joined(separator: ", "))") }
            if s["headersHelper"]?.boolValue == true { secrets.append("en-têtes par headersHelper") }
            if !secrets.isEmpty { print("  \(secrets.joined(separator: " · "))") }
        }
        let und = r["undeclared"]?.arrayValue ?? []
        if !und.isEmpty {
            print("\nAppelés sans déclaration dans les profils (plugins, connecteurs) :")
            for u in und { print("  \(u["name"]?.stringValue ?? "?") · \(u["calls_30d"]?.intValue ?? 0) appels en 30 j") }
        }
    }
}

struct HooksCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hooks",
        abstract: "Hooks des profils : liste, ajout, retrait (settings.json, copie settings.json.agt-bak avant la première écriture).",
        subcommands: [HooksListCommand.self, HooksAddCommand.self, HooksRemoveCommand.self], defaultSubcommand: HooksListCommand.self)
}

func hookProfileDir(_ label: String) -> String {
    let r = daemonCall("quota.status", .object([:]))
    for p in r.arrayValue ?? [] where p["label"]?.stringValue == label || p["config_dir"]?.stringValue == label {
        return p["config_dir"]?.stringValue ?? label
    }
    fail("profil \(label) inconnu", code: Exit.notFound)
}

struct HooksListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "Hooks de chaque profil, par événement.")
    @Option(name: .long, help: "Seulement ce profil.") var profile: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("tools.hooks", .object([:]))
        if opts.json { printJSON(r); return }
        var last = ""
        for h in r["hooks"]?.arrayValue ?? [] {
            let prof = h["profile"]?.stringValue ?? "?"
            if let profile, profile != prof { continue }
            if prof != last { print("== \(prof)"); last = prof }
            let m = h["matcher"]?.stringValue.map { " [\($0)]" } ?? ""
            print("  \(h["event"]?.stringValue ?? "?")\(m) #\(h["group"]?.intValue ?? 0).\(h["index"]?.intValue ?? 0) : \(String((h["command"]?.stringValue ?? h["type"]?.stringValue ?? "").prefix(120)))")
        }
    }
}

struct HooksAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: "Ajoute une commande à un événement.")
    @Option(name: .long, help: "Profil (claude-2, ou chemin).") var profile: String
    @Option(name: .long, help: "Événement (SessionStart, PreToolUse…).") var event: String
    @Option(name: .long, help: "Filtre (outil pour PreToolUse, startup|resume pour SessionStart…).") var matcher: String?
    @Option(name: .long, help: "Commande.") var command: String
    @Option(name: .long, help: "Délai en secondes.") var timeout: Int?
    @Flag(name: .long, help: "Sans confirmation.") var yes = false
    func run() throws {
        let dir = hookProfileDir(profile)
        if !yes {
            guard isatty(0) != 0 else { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write("Ajouter à \(dir)/settings.json : \(event)\(matcher.map { " [\($0)]" } ?? "") → \(command) ? (o/N) ".data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" else { print("rien n'a été modifié"); return }
        }
        var p: [String: JSONValue] = ["config_dir": .string(dir), "event": .string(event), "command": .string(command)]
        if let matcher { p["matcher"] = .string(matcher) }
        if let timeout { p["timeout"] = .int(Int64(timeout)) }
        _ = daemonCall("tools.hooks.add", .object(p))
        print("hook ajouté : \(event) dans \(dir)/settings.json")
    }
}

struct HooksRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Retire le hook #groupe.rang affiché par agco hooks.")
    @Option(name: .long, help: "Profil.") var profile: String
    @Option(name: .long, help: "Événement.") var event: String
    @Argument(help: "Position groupe.rang, par exemple 2.0.") var position: String
    @Flag(name: .long, help: "Sans confirmation.") var yes = false
    func run() throws {
        let dir = hookProfileDir(profile)
        let parts = position.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 2 else { fail("position attendue : groupe.rang (ex. 2.0)", code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("tools.hooks", .object([:]))
        guard let h = r["hooks"]?.arrayValue?.first(where: { $0["configDir"]?.stringValue == dir && $0["event"]?.stringValue == event
                && $0["group"]?.intValue == Int64(parts[0]) && $0["index"]?.intValue == Int64(parts[1]) }) else {
            fail("hook \(event) #\(position) introuvable", code: Exit.notFound)
        }
        let cmd = h["command"]?.stringValue
        if !yes {
            guard isatty(0) != 0 else { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write("Retirer de \(dir)/settings.json : \(event) → \(cmd ?? "?") ? (o/N) ".data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" else { print("rien n'a été modifié"); return }
        }
        _ = daemonCall("tools.hooks.remove", ["config_dir": .string(dir), "event": .string(event), "group": .int(Int64(parts[0])),
                                              "index": .int(Int64(parts[1])), "command": cmd.map(JSONValue.string) ?? .null,
                                              "fingerprint": r["fingerprints"]?[dir] ?? .null])
        print("hook retiré : \(event) #\(position)")
    }
}
