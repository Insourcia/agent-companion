import AgtCore
import ArgumentParser
import Foundation

struct KitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kit",
        abstract: L("Kit of a space team: shared settings, shared CLAUDE.md, plugins and skills."),
        discussion: L("""
        An admin publishes a folder (kit.json, CLAUDE.md, settings.json, plugins/<name>/); a member proposes theirs, and
        an admin accepts it. Everyone installs what they want, piece by piece, in the profiles they choose, and can remove
        everything. The kit is encrypted in the space; skills are only a reference to their repository (npx skills).
        """),
        subcommands: [KitStatusCommand.self, KitPublishCommand.self, KitProposeCommand.self, KitAcceptCommand.self,
                      KitRefuseCommand.self, KitExportCommand.self, KitInstallCommand.self, KitRemoveCommand.self],
        defaultSubcommand: KitStatusCommand.self)
}

struct KitTeamOption: ParsableArguments {
    @Option(name: [.customLong("team"), .customLong("equipe")], help: ArgumentHelp(L("Team: name or identifier (optional if there is only one)."), valueName: "team")) var team: String?

    /// Team server and identifier, based on the spaces connected on this Mac.
    func resolve() -> [String: JSONValue] {
        let spaces = daemonCall("space.status")["spaces"]?.arrayValue ?? []
        var found: [(server: String, id: String, name: String)] = []
        for s in spaces {
            let server = s["server"]?.stringValue ?? ""
            for t in s["teams"]?.arrayValue ?? [] {
                found.append((server, t["id"]?.stringValue ?? "", t["name"]?.stringValue ?? ""))
            }
        }
        let matches = team.map { e in found.filter { $0.id == e || $0.name.lowercased() == e.lowercased() } } ?? found
        guard matches.count == 1, let m = matches.first else {
            let list = found.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
            fail(found.isEmpty ? L("no team: join a team (Settings › Team)")
                 : team == nil ? L(format: "several teams, specify --team: %@", list) : L(format: "team “%@” not found: %@", team!, list), code: Exit.notFound)
        }
        return ["server": .string(m.server), "team": .string(m.id)]
    }
}

func kitCall(_ method: String, _ team: KitTeamOption, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    daemonCallLong(method, .object(team.resolve().merging(extra) { _, b in b }))
}

func printKitReport(_ r: JSONValue?) {
    for l in r?["done"]?.stringArray ?? [] { print("  ✓ \(l)") }
    for l in r?["errors"]?.stringArray ?? [] { print("  ✗ \(l)") }
    let conflicts = r?["conflicts"]?.stringArray ?? []
    if !conflicts.isEmpty { print("  " + L(format: "profile settings kept (different from the kit): %@", conflicts.joined(separator: ", "))) }
    if r?["restart"]?.boolValue == true { print("  " + L("restart the Claude Code sessions to load the plugins.")) }
}

struct KitStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Published kit, kit installed on this Mac, proposals."), aliases: ["etat"])
    @OptionGroup var team: KitTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = kitCall("kit.status", team)
        if opts.json { printJSON(st); return }
        if let e = st["error"]?.stringValue { print("⚠ \(e)") }
        if let k = st["published"] {
            print(L(format: "Published kit: version %lld by %@, %@", k["version"]?.intValue ?? 0, k["by"]?.stringValue ?? "?", formatAgo(k["at"]?.intValue ?? 0)))
            if let n = k["note"]?.stringValue { print("  \(n)") }
            if k["settings"] != nil { print("  " + L("shared settings")) }
            if k["claude_md"] != nil { print("  " + L("shared CLAUDE.md")) }
            for p in k["plugins"]?.arrayValue ?? [] {
                let mcp = p["mcp"]?.stringArray ?? []
                print("  plugin \(p["name"]?.stringValue ?? "?")\(mcp.isEmpty ? "" : " · MCP \(mcp.joined(separator: ", "))")\(p["hooks"]?.boolValue == true ? " · hooks" : "")")
            }
            for s in k["skills"]?.arrayValue ?? [] {
                print("  " + L(format: "skills %@ from %@", s["skills"]?.stringArray.joined(separator: ", ") ?? "", s["repo"]?.stringValue ?? "?") + (s["ref"]?.stringValue.map { "#\($0)" } ?? ""))
            }
            for h in k["secrets"]?.arrayValue ?? [] {
                print("  secret \(h["key"]?.stringValue ?? "?")\(h["plugin"]?.stringValue.map { " (\($0))" } ?? "")\(h["bitwarden"]?.stringValue.map { " → Bitwarden : \($0)" } ?? "")")
            }
        } else {
            print(L("No kit published for this team."))
        }
        let i = st["installed"]
        if let v = i?["version"]?.intValue, v > 0 {
            print(L(format: "Installed on this Mac: version %lld", v) + (st["update_available"]?.boolValue == true ? " (" + L("another version is published: agco kit install") + ")" : ""))
        } else {
            print(L("Nothing installed on this Mac."))
        }
        for p in st["proposals"]?.arrayValue ?? [] {
            print(L(format: "Proposal %@ from %@, %@ (on version %lld)", p["id"]?.stringValue ?? "?", p["by"]?.stringValue ?? "?", formatAgo(p["at"]?.intValue ?? 0), p["base"]?.intValue ?? 0)
                  + (p["note"]?.stringValue.map { " : \($0)" } ?? ""))
        }
    }
}

struct KitPublishCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "publish", abstract: L("Publish a folder as the team's kit (admin)."), aliases: ["publier"])
    @Argument(help: ArgumentHelp(L("Kit folder."), valueName: "folder")) var folder: String
    @Option(name: .long, help: ArgumentHelp(L("What changes, for the members."))) var note: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["folder": .string(URL(fileURLWithPath: folder).path)]
        if let note { extra["note"] = .string(note) }
        print(L(format: "Kit published: version %lld.", kitCall("kit.publish", team, extra)["version"]?.intValue ?? 0))
    }
}

struct KitProposeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "propose", abstract: L("Propose a folder as the next kit (an admin accepts it)."), aliases: ["proposer"])
    @Argument(help: ArgumentHelp(L("Folder of the proposed kit (start from agco kit export)."), valueName: "folder")) var folder: String
    @Option(name: .long, help: ArgumentHelp(L("What the proposal changes."))) var note: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["folder": .string(URL(fileURLWithPath: folder).path)]
        if let note { extra["note"] = .string(note) }
        print(L(format: "Proposal %@ submitted.", kitCall("kit.propose", team, extra)["id"]?.stringValue ?? "?"))
    }
}

struct KitAcceptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accept", abstract: L("Publish a proposal (admin)."), aliases: ["accepter"])
    @Argument(help: ArgumentHelp(L("Proposal identifier."))) var id: String
    @OptionGroup var team: KitTeamOption
    func run() throws {
        print(L(format: "Proposal published: version %lld.", kitCall("kit.proposal.accept", team, ["id": .string(id)])["version"]?.intValue ?? 0))
    }
}

struct KitRefuseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reject", abstract: L("Reject a proposal (admin), or withdraw your own."), aliases: ["refuser"])
    @Argument(help: ArgumentHelp(L("Proposal identifier."))) var id: String
    @OptionGroup var team: KitTeamOption
    func run() throws {
        _ = kitCall("kit.proposal.remove", team, ["id": .string(id)])
        print(L(format: "Proposal %@ withdrawn.", id))
    }
}

struct KitExportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "export", abstract: L("Write the published kit (or a proposal) to an empty folder."), aliases: ["exporter"])
    @Argument(help: ArgumentHelp(L("Destination folder (empty or missing)."), valueName: "folder")) var folder: String
    @Option(name: [.customLong("proposal"), .customLong("proposition")], help: ArgumentHelp(L("Identifier of a proposal."), valueName: "proposal")) var proposal: String?
    @OptionGroup var team: KitTeamOption
    func run() throws {
        var extra: [String: JSONValue] = ["folder": .string(URL(fileURLWithPath: folder).path)]
        if let proposal { extra["proposal"] = .string(proposal) }
        print(L(format: "Kit written to %@.", kitCall("kit.export", team, extra)["folder"]?.stringValue ?? folder))
    }
}

struct KitInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install",
        abstract: L("Install or update the chosen parts of the kit (without an option: what is already installed)."), aliases: ["installer"])
    @Flag(name: [.customLong("all"), .customLong("tout")], help: ArgumentHelp(L("The whole kit."))) var all = false
    @Flag(name: [.customLong("settings"), .customLong("reglages")], help: ArgumentHelp(L("Shared settings."))) var settings = false
    @Flag(name: .customLong("claude-md"), help: ArgumentHelp(L("Shared CLAUDE.md."))) var claudeMd = false
    @Option(name: .long, help: ArgumentHelp(L("Plugin to install (repeatable)."))) var plugin: [String] = []
    @Option(name: .long, help: ArgumentHelp(L("Skill to install (repeatable)."))) var skill: [String] = []
    @Option(name: [.customLong("profile"), .customLong("profil")], help: ArgumentHelp(L("Claude Code profile folder (repeatable; all active profiles by default)."), valueName: "profile")) var profile: [String] = []
    @OptionGroup var team: KitTeamOption
    func run() throws {
        let st = kitCall("kit.status", team)
        guard let k = st["published"] else { fail(L("no kit published for this team"), code: Exit.notFound) }
        var choice: [String: JSONValue]
        if all {
            choice = ["settings": .bool(k["settings"] != nil), "claude_md": .bool(k["claude_md"] != nil),
                      "plugins": .array((k["plugins"]?.arrayValue ?? []).compactMap { $0["name"] }),
                      "skills": .array((k["skills"]?.arrayValue ?? []).flatMap { $0["skills"]?.arrayValue ?? [] })]
        } else if settings || claudeMd || !plugin.isEmpty || !skill.isEmpty {
            choice = ["settings": .bool(settings), "claude_md": .bool(claudeMd), "plugins": .array(plugin.map { .string($0) }),
                      "skills": .array(skill.map { .string($0) })]
        } else {
            guard let c = st["installed"]?["choice"]?.objectValue, (st["installed"]?["version"]?.intValue ?? 0) > 0 else {
                fail(L("nothing installed: choose --all, --settings, --claude-md, --plugin or --skill"), code: Exit.error)
            }
            choice = c
        }
        // Profiles: the ones given, otherwise those of the current install, otherwise all active profiles (empty list).
        if !profile.isEmpty { choice["profiles"] = .array(profile.map { .string(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path) }) }
        else if choice["profiles"] == nil { choice["profiles"] = .array([]) }
        let r = kitCall("kit.install", team, ["choice": .object(choice), "fingerprint": k["fingerprint"] ?? .null])
        print(L(format: "Kit version %lld applied:", r["installed"]?["version"]?.intValue ?? 0))
        printKitReport(r["report"])
    }
}

struct KitRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: L("Remove from this Mac everything the kit installed."), aliases: ["retirer"])
    @OptionGroup var team: KitTeamOption
    func run() throws {
        let r = kitCall("kit.uninstall", team)
        print(L("Kit removed:"))
        printKitReport(r["report"])
    }
}
