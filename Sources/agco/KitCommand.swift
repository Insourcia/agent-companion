import AgtCore
import ArgumentParser
import Foundation

struct KitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kit",
        abstract: "Kit d'une équipe de l'espace : réglages communs, CLAUDE.md commun, plugins et skills.",
        discussion: """
        Un admin publie un dossier (kit.json, CLAUDE.md, settings.json, plugins/<nom>/) ; un membre propose le sien, et
        un admin l'accepte. Chacun installe à la carte ce qu'il veut, dans les profils qu'il choisit, et peut tout
        retirer. Le kit est chiffré dans l'espace ; les skills n'y sont qu'une référence à leur dépôt (npx skills).
        """,
        subcommands: [KitStatusCommand.self, KitPublishCommand.self, KitProposeCommand.self, KitAcceptCommand.self,
                      KitRefuseCommand.self, KitExportCommand.self, KitInstallCommand.self, KitRemoveCommand.self],
        defaultSubcommand: KitStatusCommand.self)
}

struct KitTeamOption: ParsableArguments {
    @Option(name: .long, help: "Équipe : nom ou identifiant (facultatif s'il n'y en a qu'une).") var equipe: String?

    /// Serveur et identifiant de l'équipe, d'après les espaces connectés de ce Mac.
    func resolve() -> [String: JSONValue] {
        let spaces = daemonCall("espace.status")["espaces"]?.arrayValue ?? []
        var found: [(server: String, id: String, name: String)] = []
        for s in spaces {
            let server = s["server"]?.stringValue ?? ""
            for t in s["teams"]?.arrayValue ?? [] {
                found.append((server, t["id"]?.stringValue ?? "", t["name"]?.stringValue ?? ""))
            }
        }
        let matches = equipe.map { e in found.filter { $0.id == e || $0.name.lowercased() == e.lowercased() } } ?? found
        guard matches.count == 1, let m = matches.first else {
            let list = found.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
            fail(found.isEmpty ? "aucune équipe : se connecter à un espace (Réglages › Espace)"
                 : equipe == nil ? "plusieurs équipes, préciser --equipe : \(list)" : "équipe « \(equipe!) » introuvable : \(list)", code: Exit.notFound)
        }
        return ["serveur": .string(m.server), "equipe": .string(m.id)]
    }
}

func kitCall(_ method: String, _ team: KitTeamOption, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    daemonCallLong(method, .object(team.resolve().merging(extra) { _, b in b }))
}

func printKitReport(_ r: JSONValue?) {
    for l in r?["fait"]?.stringArray ?? [] { print("  ✓ \(l)") }
    for l in r?["erreurs"]?.stringArray ?? [] { print("  ✗ \(l)") }
    let conflicts = r?["conflits"]?.stringArray ?? []
    if !conflicts.isEmpty { print("  réglages du profil gardés (différents du kit) : \(conflicts.joined(separator: ", "))") }
    if r?["redemarrer"]?.boolValue == true { print("  relancer les sessions Claude Code pour charger les plugins.") }
}

struct KitStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "etat", abstract: "Kit publié, installé sur ce Mac, propositions.")
    @OptionGroup var team: KitTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = kitCall("kit.etat", team)
        if opts.json { printJSON(st); return }
        if let e = st["erreur"]?.stringValue { print("⚠ \(e)") }
        if let k = st["publie"] {
            print("Kit publié : version \(k["version"]?.intValue ?? 0) par \(k["par"]?.stringValue ?? "?"), \(formatAgo(k["le"]?.intValue ?? 0))")
            if let n = k["note"]?.stringValue { print("  \(n)") }
            if k["reglages"] != nil { print("  réglages communs") }
            if k["claude_md"] != nil { print("  CLAUDE.md commun") }
            for p in k["plugins"]?.arrayValue ?? [] {
                let mcp = p["mcp"]?.stringArray ?? []
                print("  plugin \(p["nom"]?.stringValue ?? "?")\(mcp.isEmpty ? "" : " · MCP \(mcp.joined(separator: ", "))")\(p["hooks"]?.boolValue == true ? " · hooks" : "")")
            }
            for s in k["skills"]?.arrayValue ?? [] {
                print("  skills \(s["skills"]?.stringArray.joined(separator: ", ") ?? "") depuis \(s["depot"]?.stringValue ?? "?")\(s["ref"]?.stringValue.map { "#\($0)" } ?? "")")
            }
            for h in k["secrets"]?.arrayValue ?? [] {
                print("  secret \(h["cle"]?.stringValue ?? "?")\(h["plugin"]?.stringValue.map { " (\($0))" } ?? "")\(h["bitwarden"]?.stringValue.map { " → Bitwarden : \($0)" } ?? "")")
            }
        } else {
            print("Aucun kit publié pour cette équipe.")
        }
        let i = st["installe"]
        if let v = i?["version"]?.intValue, v > 0 {
            print("Installé sur ce Mac : version \(v)\(st["maj"]?.boolValue == true ? " (une autre version est publiée : agco kit installer)" : "")")
        } else {
            print("Rien d'installé sur ce Mac.")
        }
        for p in st["propositions"]?.arrayValue ?? [] {
            print("Proposition \(p["id"]?.stringValue ?? "?") de \(p["par"]?.stringValue ?? "?"), \(formatAgo(p["le"]?.intValue ?? 0))"
                  + " (sur la version \(p["base"]?.intValue ?? 0))\(p["note"]?.stringValue.map { " : \($0)" } ?? "")")
        }
    }
}

struct KitPublishCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "publier", abstract: "Publier un dossier comme kit de l'équipe (admin).")
    @Argument(help: "Dossier du kit.") var dossier: String
    @Option(name: .long, help: "Ce qui change, pour les membres.") var note: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["dossier": .string(URL(fileURLWithPath: dossier).path)]
        if let note { extra["note"] = .string(note) }
        print("Kit publié : version \(kitCall("kit.publier", team, extra)["version"]?.intValue ?? 0).")
    }
}

struct KitProposeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "proposer", abstract: "Proposer un dossier comme prochain kit (un admin l'accepte).")
    @Argument(help: "Dossier du kit proposé (partir d'agco kit exporter).") var dossier: String
    @Option(name: .long, help: "Ce que la proposition change.") var note: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["dossier": .string(URL(fileURLWithPath: dossier).path)]
        if let note { extra["note"] = .string(note) }
        print("Proposition \(kitCall("kit.proposer", team, extra)["id"]?.stringValue ?? "?") déposée.")
    }
}

struct KitAcceptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accepter", abstract: "Publier une proposition (admin).")
    @Argument(help: "Identifiant de la proposition.") var id: String
    @OptionGroup var team: KitTeamOption
    func run() throws {
        print("Proposition publiée : version \(kitCall("kit.proposition.accepter", team, ["id": .string(id)])["version"]?.intValue ?? 0).")
    }
}

struct KitRefuseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "refuser", abstract: "Refuser une proposition (admin), ou retirer la sienne.")
    @Argument(help: "Identifiant de la proposition.") var id: String
    @OptionGroup var team: KitTeamOption
    func run() throws {
        _ = kitCall("kit.proposition.retirer", team, ["id": .string(id)])
        print("Proposition \(id) retirée.")
    }
}

struct KitExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "exporter", abstract: "Écrire le kit publié (ou une proposition) dans un dossier vide.")
    @Argument(help: "Dossier de destination (vide ou absent).") var dossier: String
    @Option(name: .long, help: "Identifiant d'une proposition.") var proposition: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["dossier": .string(URL(fileURLWithPath: dossier).path)]
        if let proposition { extra["proposition"] = .string(proposition) }
        print("Kit écrit dans \(kitCall("kit.exporter", team, extra)["dossier"]?.stringValue ?? dossier).")
    }
}

struct KitInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "installer",
        abstract: "Installer ou mettre à jour ce qu'on choisit du kit (sans option : ce qui est déjà installé).")
    @Flag(name: .long, help: "Tout le kit.") var tout = false
    @Flag(name: .long, help: "Réglages communs.") var reglages = false
    @Flag(name: .customLong("claude-md"), help: "CLAUDE.md commun.") var claudeMd = false
    @Option(name: .long, help: "Plugin à installer (répétable).") var plugin: [String] = []
    @Option(name: .long, help: "Skill à installer (répétable).") var skill: [String] = []
    @Option(name: .long, help: "Dossier de profil Claude Code (répétable ; tous les profils actifs par défaut).") var profil: [String] = []
    @OptionGroup var team: KitTeamOption
    func run() throws {
        let st = kitCall("kit.etat", team)
        guard let k = st["publie"] else { fail("aucun kit publié pour cette équipe", code: Exit.notFound) }
        var choice: [String: JSONValue]
        if tout {
            choice = ["reglages": .bool(k["reglages"] != nil), "claude_md": .bool(k["claude_md"] != nil),
                      "plugins": .array((k["plugins"]?.arrayValue ?? []).compactMap { $0["nom"] }),
                      "skills": .array((k["skills"]?.arrayValue ?? []).flatMap { $0["skills"]?.arrayValue ?? [] })]
        } else if reglages || claudeMd || !plugin.isEmpty || !skill.isEmpty {
            choice = ["reglages": .bool(reglages), "claude_md": .bool(claudeMd), "plugins": .array(plugin.map { .string($0) }),
                      "skills": .array(skill.map { .string($0) })]
        } else {
            guard let c = st["installe"]?["choix"]?.objectValue, (st["installe"]?["version"]?.intValue ?? 0) > 0 else {
                fail("rien d'installé : choisir --tout, --reglages, --claude-md, --plugin ou --skill", code: Exit.error)
            }
            choice = c
        }
        // Profils : ceux donnés, sinon ceux de l'installation en place, sinon tous les profils actifs (liste vide).
        if !profil.isEmpty { choice["profils"] = .array(profil.map { .string(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path) }) }
        else if choice["profils"] == nil { choice["profils"] = .array([]) }
        let r = kitCall("kit.installer", team, ["choix": .object(choice), "empreinte": k["empreinte"] ?? .null])
        print("Kit version \(r["installe"]?["version"]?.intValue ?? 0) appliqué :")
        printKitReport(r["bilan"])
    }
}

struct KitRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "retirer", abstract: "Retirer de ce Mac tout ce que le kit a posé.")
    @OptionGroup var team: KitTeamOption
    func run() throws {
        let r = kitCall("kit.retirer", team)
        print("Kit retiré :")
        printKitReport(r["bilan"])
    }
}
