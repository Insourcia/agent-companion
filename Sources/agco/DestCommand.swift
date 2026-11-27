import AgtCore
import ArgumentParser
import Foundation

/// `agco export` et `agco dest` (spec §10, ticket 18) : envois vers Obsidian et Notion.
struct ExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "export",
        abstract: "Envoie une session vers Obsidian (note) ou Notion (rétrospective).",
        discussion: """
        agco export obsidian|notion <session> (ou --self) : rédige, montre le contenu, demande confirmation, envoie.
        agco export status <session> : ce qui a déjà été envoyé, et si le contenu a changé depuis.
        Un renvoi met à jour la tâche, la note ou la ligne existante. Il n'est proposé que si le contenu a changé (--force sinon).
        """)
    @Argument(help: "obsidian, notion, ou status.") var destination: String
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: "Montrer le contenu sans l'envoyer.") var dryRun = false
    @Flag(name: .long, help: "Envoyer sans demander confirmation.") var yes = false
    @Flag(name: .long, help: "Renvoyer même si le contenu n'a pas changé.") var force = false
    @Option(name: .long, help: "Titre à la place de celui rédigé.") var title: String?
    @Option(name: .long, help: "Fichier Markdown à envoyer à la place du contenu rédigé.") var bodyFile: String?
    @Option(name: .long, help: "Obsidian : sous-dossier du coffre pour cette note (sinon celui des réglages).") var folder: String?
    @Flag(name: .customLong("new"), help: "Obsidian : nouvelle note même si la session en a déjà une.") var fresh = false
    @Option(name: .long, help: "Étiquettes, séparées par des virgules (à la place de celles rédigées).") var tags: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        let session = ref.resolve(openReadOnly())
        if destination == "status" {
            let r = daemonCall("export.status", ["id": .string(session)])
            if opts.json { printJSON(r); return }
            for d in r.arrayValue ?? [] { print(Self.statusLine(d)) }
            return
        }
        guard ["obsidian", "notion"].contains(destination) else {
            fail("destination : obsidian ou notion (ou status)", code: ExitCode.validationFailure.rawValue)
        }
        if folder != nil || fresh, destination != "obsidian" { fail("--folder et --new ne valent que pour obsidian", code: ExitCode.validationFailure.rawValue) }
        let st = daemonCall("export.status", ["id": .string(session)]).arrayValue?.first { $0["destination"]?.stringValue == destination }
        if let st {
            if st["enabled"]?.boolValue != true { fail("\(st["label"]?.stringValue ?? destination) est désactivé : agco dest set \(destination) --on", code: Exit.error) }
            if let sent = st["sent_at"]?.intValue, st["changed"]?.boolValue != true, !force, !dryRun, !fresh, bodyFile == nil {
                print("déjà envoyé \(formatAgo(sent)) : \(st["url"]?.stringValue ?? "—")")
                print("contenu inchangé depuis ; --force pour renvoyer quand même")
                return
            }
        }
        if !yes, !dryRun, isatty(0) == 0 { fail("confirmation requise : --yes hors d'un terminal", code: ExitCode.validationFailure.rawValue) }
        var draft: JSONValue
        if let bodyFile {
            guard let body = try? String(contentsOfFile: (bodyFile as NSString).expandingTildeInPath, encoding: .utf8) else {
                fail("fichier illisible : \(bodyFile)", code: Exit.error)
            }
            draft = ["title": .string(title ?? ""), "body": .string(body), "tags": .array([])]
            if title == nil { draft = mergeTitle(draft) }
        } else {
            if !opts.json, destination != "notion" { FileHandle.standardError.write("rédaction…\n".data(using: .utf8)!) }
            draft = daemonCallLong("export.draft", ["id": .string(session), "destination": .string(destination)])
            if let title { draft = .object((draft.objectValue ?? [:]).merging(["title": .string(title)]) { $1 }) }
        }
        if let tags {
            let list = tags.split(separator: ",").map { JSONValue.string($0.trimmingCharacters(in: .whitespaces)) }
            draft = .object((draft.objectValue ?? [:]).merging(["tags": .array(list)]) { $1 })
        }
        if dryRun {
            if opts.json { printJSON(draft); return }
            Self.preview(draft)
            return
        }
        if !yes {
            Self.preview(draft)
            FileHandle.standardError.write("\nEnvoyer vers \(destination) ? (o/N) ".data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" || a == "y" else { print("rien n'a été envoyé"); return }
        }
        let r = daemonCallLong("export.run", ["id": .string(session), "destination": .string(destination),
                                              "title": draft["title"] ?? .string(""), "body": draft["body"] ?? .string(""),
                                              "tags": draft["tags"] ?? .array([]), "folder": folder.map(JSONValue.string) ?? .null, "new": .bool(fresh)])
        if opts.json { printJSON(r); return }
        print("\(r["resent"]?.boolValue == true ? "renvoyé" : "envoyé") : \(r["url"]?.stringValue ?? r["external_id"]?.stringValue ?? "—")")
    }

    /// Sans --title, un fichier fourni garde le titre rédigé… sans appeler le moteur : on prend son premier titre Markdown.
    func mergeTitle(_ d: JSONValue) -> JSONValue {
        let body = d["body"]?.stringValue ?? ""
        let first = body.components(separatedBy: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        guard let first else { fail("--title requis (le fichier n'a pas de titre « # … »)", code: ExitCode.validationFailure.rawValue) }
        return .object((d.objectValue ?? [:]).merging(["title": .string(first)]) { $1 })
    }

    static func preview(_ d: JSONValue) {
        print("titre : \(d["title"]?.stringValue ?? "")")
        let tags = d["tags"]?.stringArray ?? []
        if !tags.isEmpty { print("étiquettes : \(tags.joined(separator: ", "))") }
        print("")
        print(d["body"]?.stringValue ?? "")
    }

    static func statusLine(_ d: JSONValue) -> String {
        let label = (d["label"]?.stringValue ?? "?").padding(toLength: 9, withPad: " ", startingAt: 0)
        var parts: [String] = []
        if d["enabled"]?.boolValue != true { parts.append("désactivé") }
        let miss = d["missing"]?.stringArray ?? []
        if !miss.isEmpty { parts.append("à régler : \(miss.joined(separator: ", "))") }
        if let sent = d["sent_at"]?.intValue {
            parts.append("envoyé \(formatAgo(sent)) · \(d["url"]?.stringValue ?? "—")")
            if d["changed"]?.boolValue == true { parts.append("contenu modifié depuis : renvoyer possible") }
        } else if d["ready"]?.boolValue == true {
            parts.append("jamais envoyé")
        }
        if let r = d["reason"]?.stringValue { parts.append(r) }
        return "\(label) \(parts.joined(separator: " · "))"
    }
}

struct DestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dest",
        abstract: "Réglages des destinations (désactivées par défaut ; jetons dans le trousseau).",
        subcommands: [DestShowCommand.self, DestSetCommand.self, DestKeyCommand.self, DestTestCommand.self, DestImportNotionCommand.self],
        defaultSubcommand: DestShowCommand.self)
}

struct DestShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "État des destinations.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("dest.get", .object([:]))
        if opts.json { printJSON(r); return }
        for d in r.arrayValue ?? [] {
            let miss = d["missing"]?.stringArray ?? []
            print("\(d["label"]?.stringValue ?? "?") (\(d["content"]?.stringValue ?? "")) : \(d["enabled"]?.boolValue == true ? "activé" : "désactivé")"
                  + (miss.isEmpty ? ", réglé" : ", à régler : \(miss.joined(separator: ", "))"))
            for (k, v) in (d["fields"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                print("  \(k) : \(v.stringValue ?? "—")")
            }
            if let t = d["token"]?.boolValue { print("  jeton : \(t ? "dans le trousseau" : "absent")") }
        }
    }
}

struct DestSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "Active, désactive ou règle une destination.")
    @Argument(help: "obsidian ou notion.") var destination: String
    @Flag(name: .long, help: "Activer.") var on = false
    @Flag(name: .long, help: "Désactiver.") var off = false
    @Option(name: .long, help: "Obsidian : dossier du coffre.") var vault: String?
    @Option(name: .long, help: "Obsidian : sous-dossier des notes (vide = racine).") var folder: String?
    @Option(name: .customLong("database-id"), help: "Notion : base des sessions.") var databaseID: String?
    @Option(name: .customLong("title-property"), help: "Notion : colonne titre qui porte l'identifiant de session.") var titleProperty: String?
    @Option(name: .long, help: "Notion : colonne de la rétrospective.") var property: String?
    @Option(name: .customLong("journal-sync"), help: "Notion : recopier Title, Summary, Journal et Open items après chaque journal (on|off).") var journalSync: String?
    @Option(name: .customLong("layout-sync"), help: "Notion : recopier Window, Tab #, Pane et Claude status depuis la capture iTerm (on|off).") var layoutSync: String?
    func run() throws {
        guard !(on && off) else { fail("--on ou --off, pas les deux", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["destination": .string(destination)]
        if on || off { p["enabled"] = .bool(on) }
        for (k, v) in [("vault", vault), ("folder", folder), ("database_id", databaseID),
                       ("title_property", titleProperty), ("property", property)] {
            if let v { p[k] = .string(v) }
        }
        if let journalSync {
            guard ["on", "off"].contains(journalSync) else { fail("--journal-sync on|off", code: ExitCode.validationFailure.rawValue) }
            p["journal_sync"] = .bool(journalSync == "on")
        }
        if let layoutSync {
            guard ["on", "off"].contains(layoutSync) else { fail("--layout-sync on|off", code: ExitCode.validationFailure.rawValue) }
            p["layout_sync"] = .bool(layoutSync == "on")
        }
        _ = daemonCall("dest.set", .object(p))
        try DestShowCommand.parse([]).run()
    }
}

struct DestKeyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "key", abstract: "Range le jeton Notion dans le trousseau (lu sur l'entrée standard).")
    @Argument(help: "notion.") var destination: String
    @Flag(help: "Retire le jeton.") var delete = false
    func run() throws {
        var key = ""
        if !delete {
            if isatty(0) != 0 { FileHandle.standardError.write("jeton (entrée standard, puis Entrée) : ".data(using: .utf8)!) }
            key = (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { fail("jeton vide", code: ExitCode.validationFailure.rawValue) }
        }
        let r = daemonCall("dest.key", ["destination": .string(destination), "key": .string(key)])
        print("\(destination) : \(r["token"]?.boolValue == true ? "jeton rangé" : "sans jeton")")
    }
}

struct DestTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "test", abstract: "Vérifie la connexion sans rien écrire chez le service.")
    @Argument(help: "obsidian ou notion.") var destination: String
    func run() throws {
        let r = daemonCall("dest.test", ["destination": .string(destination)])
        print("\(destination) : \(r["detail"]?.stringValue ?? "ok")")
    }
}

struct DestImportNotionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "import-notion",
        abstract: "Reprend le jeton et la base de cc-notion-logger (logger.env), sans les afficher.", shouldDisplay: false)
    @Option(name: .long, help: "Fichier logger.env.") var path = "~/.claude/hooks/notion-session-logger/logger.env"
    func run() throws {
        let r = daemonCall("dest.import_notion", ["path": .string(path)])
        print(r["detail"]?.stringValue ?? "ok")
    }
}
