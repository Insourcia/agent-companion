import AgtCore
import ArgumentParser
import Foundation

/// `agco export` and `agco dest` (spec §10, ticket 18): sending to Obsidian and Notion.
struct ExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "export",
        abstract: L("Send a session to Obsidian (note) or Notion (retrospective)."),
        discussion: L("""
        agco export obsidian|notion <session> (or --self): drafts, shows the content, asks for confirmation, sends.
        agco export status <session>: what has already been sent, and whether the content has changed since.
        Sending again updates the existing task, note or row. It is only offered if the content has changed (--force otherwise).
        """))
    @Argument(help: ArgumentHelp(L("obsidian, notion, or status."))) var destination: String
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: ArgumentHelp(L("Show the content without sending it."))) var dryRun = false
    @Flag(name: .long, help: ArgumentHelp(L("Send without asking for confirmation."))) var yes = false
    @Flag(name: .long, help: ArgumentHelp(L("Send again even if the content has not changed."))) var force = false
    @Option(name: .long, help: ArgumentHelp(L("Title to use instead of the drafted one."))) var title: String?
    @Option(name: .long, help: ArgumentHelp(L("Markdown file to send instead of the drafted content."))) var bodyFile: String?
    @Option(name: .long, help: ArgumentHelp(L("Obsidian: vault subfolder for this note (otherwise the one in the settings)."))) var folder: String?
    @Flag(name: .customLong("new"), help: ArgumentHelp(L("Obsidian: new note even if the session already has one."))) var fresh = false
    @Option(name: .long, help: ArgumentHelp(L("Tags, separated by commas (instead of the drafted ones)."))) var tags: String?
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
            fail(L("destination: obsidian or notion (or status)"), code: ExitCode.validationFailure.rawValue)
        }
        if folder != nil || fresh, destination != "obsidian" { fail(L("--folder and --new only apply to obsidian"), code: ExitCode.validationFailure.rawValue) }
        let st = daemonCall("export.status", ["id": .string(session)]).arrayValue?.first { $0["destination"]?.stringValue == destination }
        if let st {
            if st["enabled"]?.boolValue != true { fail(L(format: "%@ is disabled: agco dest set %@ --on", st["label"]?.stringValue ?? destination, destination), code: Exit.error) }
            if let sent = st["sent_at"]?.intValue, st["changed"]?.boolValue != true, !force, !dryRun, !fresh, bodyFile == nil {
                print(L(format: "already sent on %@: %@", formatAgo(sent), st["url"]?.stringValue ?? "—"))
                print(L("content unchanged since; --force to send it again anyway"))
                return
            }
        }
        if !yes, !dryRun, isatty(0) == 0 { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
        var draft: JSONValue
        if let bodyFile {
            guard let body = try? String(contentsOfFile: (bodyFile as NSString).expandingTildeInPath, encoding: .utf8) else {
                fail(L(format: "unreadable file: %@", bodyFile), code: Exit.error)
            }
            draft = ["title": .string(title ?? ""), "body": .string(body), "tags": .array([])]
            if title == nil { draft = mergeTitle(draft) }
        } else {
            if !opts.json, destination != "notion" { FileHandle.standardError.write((L("drafting…") + "\n").data(using: .utf8)!) }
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
            FileHandle.standardError.write(("\n" + L(format: "Export to %@? (y/N) ", destination)).data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" || a == "y" || a == "yes" else { print(L("nothing was sent")); return }
        }
        let r = daemonCallLong("export.run", ["id": .string(session), "destination": .string(destination),
                                              "title": draft["title"] ?? .string(""), "body": draft["body"] ?? .string(""),
                                              "tags": draft["tags"] ?? .array([]), "folder": folder.map(JSONValue.string) ?? .null, "new": .bool(fresh)])
        if opts.json { printJSON(r); return }
        let where_ = r["url"]?.stringValue ?? r["external_id"]?.stringValue ?? "—"
        print(r["resent"]?.boolValue == true ? L(format: "sent again: %@", where_) : L(format: "sent: %@", where_))
    }

    /// Without --title, a provided file keeps the drafted title… without calling the engine: we take its first Markdown heading.
    func mergeTitle(_ d: JSONValue) -> JSONValue {
        let body = d["body"]?.stringValue ?? ""
        let first = body.components(separatedBy: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        guard let first else { fail(L("--title required (the file has no “# …” heading)"), code: ExitCode.validationFailure.rawValue) }
        return .object((d.objectValue ?? [:]).merging(["title": .string(first)]) { $1 })
    }

    static func preview(_ d: JSONValue) {
        print(L(format: "title: %@", d["title"]?.stringValue ?? ""))
        let tags = d["tags"]?.stringArray ?? []
        if !tags.isEmpty { print(L(format: "tags: %@", tags.joined(separator: ", "))) }
        print("")
        print(d["body"]?.stringValue ?? "")
    }

    static func statusLine(_ d: JSONValue) -> String {
        let label = (d["label"]?.stringValue ?? "?").padding(toLength: 9, withPad: " ", startingAt: 0)
        var parts: [String] = []
        if d["enabled"]?.boolValue != true { parts.append(L("disabled")) }
        let miss = d["missing"]?.stringArray ?? []
        if !miss.isEmpty { parts.append(L(format: "to set up: %@", miss.joined(separator: ", "))) }
        if let sent = d["sent_at"]?.intValue {
            parts.append(L(format: "sent on %@ · %@", formatAgo(sent), d["url"]?.stringValue ?? "—"))
            if d["changed"]?.boolValue == true { parts.append(L("content changed since: it can be sent again")) }
        } else if d["ready"]?.boolValue == true {
            parts.append(L("never sent"))
        }
        if let r = d["reason"]?.stringValue { parts.append(r) }
        return "\(label) \(parts.joined(separator: " · "))"
    }
}

struct DestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dest",
        abstract: L("Destination settings (off by default; tokens in the keychain)."),
        subcommands: [DestShowCommand.self, DestSetCommand.self, DestKeyCommand.self, DestTestCommand.self, DestImportNotionCommand.self],
        defaultSubcommand: DestShowCommand.self)
}

struct DestShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: L("Status of the destinations."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("dest.get", .object([:]))
        if opts.json { printJSON(r); return }
        for d in r.arrayValue ?? [] {
            let miss = d["missing"]?.stringArray ?? []
            print(L(format: "%@ (%@): %@", d["label"]?.stringValue ?? "?", L(d["content"]?.stringValue ?? ""), d["enabled"]?.boolValue == true ? L("enabled") : L("disabled"))
                  + (miss.isEmpty ? ", " + L("set up") : ", " + L(format: "to set up: %@", miss.joined(separator: ", "))))
            for (k, v) in (d["fields"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                print("  " + L(format: "%@: %@", k, v.stringValue ?? "—"))
            }
            if let t = d["token"]?.boolValue { print("  " + L(format: "token: %@", t ? L("in the keychain") : L("missing token"))) }
        }
    }
}

struct DestSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: L("Enable, disable or configure a destination."))
    @Argument(help: ArgumentHelp(L("obsidian or notion."))) var destination: String
    @Flag(name: .long, help: ArgumentHelp(L("Enable."))) var on = false
    @Flag(name: .long, help: ArgumentHelp(L("Disable."))) var off = false
    @Option(name: .long, help: ArgumentHelp(L("Obsidian: vault folder."))) var vault: String?
    @Option(name: .long, help: ArgumentHelp(L("Obsidian: notes subfolder (empty = root)."))) var folder: String?
    @Option(name: .customLong("database-id"), help: ArgumentHelp(L("Notion: sessions database."))) var databaseID: String?
    @Option(name: .customLong("title-property"), help: ArgumentHelp(L("Notion: title column that holds the session identifier."))) var titleProperty: String?
    @Option(name: .long, help: ArgumentHelp(L("Notion: retrospective column."))) var property: String?
    @Option(name: .customLong("journal-sync"), help: ArgumentHelp(L("Notion: copy Title, Summary, Journal and Open items after each log (on|off)."))) var journalSync: String?
    @Option(name: .customLong("layout-sync"), help: ArgumentHelp(L("Notion: copy Window, Tab #, Pane and Claude status from the iTerm capture (on|off)."))) var layoutSync: String?
    func run() throws {
        guard !(on && off) else { fail(L("--on or --off, not both"), code: ExitCode.validationFailure.rawValue) }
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
    static let configuration = CommandConfiguration(commandName: "key", abstract: L("Store the Notion token in the keychain (read from standard input)."))
    @Argument(help: "notion.") var destination: String
    @Flag(help: ArgumentHelp(L("Remove the token."))) var delete = false
    func run() throws {
        var key = ""
        if !delete {
            if isatty(0) != 0 { FileHandle.standardError.write(L("token (standard input, then Return): ").data(using: .utf8)!) }
            key = (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { fail(L("empty token"), code: ExitCode.validationFailure.rawValue) }
        }
        let r = daemonCall("dest.key", ["destination": .string(destination), "key": .string(key)])
        print(L(format: "%@: %@", destination, r["token"]?.boolValue == true ? L("token stored") : L("no token")))
    }
}

struct DestTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "test", abstract: L("Check the connection without writing anything to the service."))
    @Argument(help: ArgumentHelp(L("obsidian or notion."))) var destination: String
    func run() throws {
        let r = daemonCall("dest.test", ["destination": .string(destination)])
        print(L(format: "%@: %@", destination, r["detail"]?.stringValue ?? "ok"))
    }
}

struct DestImportNotionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "import-notion",
        abstract: L("Import the token and database of cc-notion-logger (logger.env), without displaying them."), shouldDisplay: false)
    @Option(name: .long, help: ArgumentHelp(L("logger.env file."))) var path = "~/.claude/hooks/notion-session-logger/logger.env"
    func run() throws {
        let r = daemonCall("dest.import_notion", ["path": .string(path)])
        print(r["detail"]?.stringValue ?? "ok")
    }
}
