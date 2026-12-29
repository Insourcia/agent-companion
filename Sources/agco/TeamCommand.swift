import AgtCore
import ArgumentParser
import Foundation
import GRDB

struct TeamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "team",
        abstract: L("Team: know when a colleague is working on the same topic (observation stage, nothing is shown)."),
        discussion: L("""
        Each live session of a followed repository publishes a card (repository, branch, title, masked summary, changed files,
        ticket, state) in the team bus bucket; never a transcript. Colleagues' cards are matched against
        yours on this Mac, and the report says how many pairs and which ones. Off by default (agco team set --on).
        Followed repositories come from the team space, described in the bucket (agco team space).
        """),
        subcommands: [TeamReportCommand.self, TeamStatusCommand.self, TeamSpaceCommand.self, TeamSetCommand.self, TeamCardCommand.self,
                      TeamDiscreetCommand.self, TeamVerdictCommand.self, TeamBucketCommand.self],
        defaultSubcommand: TeamReportCommand.self)
}

struct TeamReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "report", abstract: L("Report of this week's matches."))
    @Option(name: .long, help: ArgumentHelp(L("Number of days."))) var days = 7
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let r = try db.read { try TeamReport.load($0, days: days) }
        if opts.json { printJSON(try JSONValue.from(r)); return }
        r.render().forEach { print($0) }
    }
}

struct TeamStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Settings and publishing state."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("team.status")
        if opts.json { printJSON(st); return }
        let s = st["settings"]
        let label = teamStateLabel(st["state"]?.stringValue ?? "?")
        if let detail = st["detail"]?.stringValue { print(L(format: "Team %@: %@", label, detail)) } else { print(L(format: "Team %@", label)) }
        print(L(format: "  display name: %@", s?["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? L("(bus identity)")))
        print(L(format: "  bus: %@%@  · bucket %@  · identity %@", s?["bus"]?.stringValue ?? L("first active team bus"),
                st["bus"]?.stringValue.map { " → \($0)" } ?? "", st["bucket"]?.stringValue ?? "?", st["identity"]?.stringValue ?? "?"))
        if let space = st["space"]?.stringValue { print(L(format: "  space: %@", space)) }
        let rules = st["rules"]?.stringArray ?? []
        print(L(format: "  followed repositories: %@", rules.isEmpty ? L("none") : rules.joined(separator: ", ")))
        let local = s?["repos"]?.stringArray ?? []
        if !local.isEmpty { print(L(format: "  added on this Mac: %@", local.joined(separator: ", "))) }
        print(L(format: "  hidden sessions: %lld", s?["discreet"]?.stringArray.count ?? 0))
        print(L(format: "  published cards: %lld · colleagues seen: %lld", st["published"]?.intValue ?? 0, st["colleagues"]?.intValue ?? 0)
              + (st["lastSync"]?.intValue.map { L(format: " · last sync %@", formatAgo($0)) } ?? ""))
    }
}

struct TeamSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: L("Team settings."))
    @Flag(name: .long, help: ArgumentHelp(L("Turn on publishing and matching."))) var on = false
    @Flag(name: .long, help: ArgumentHelp(L("Turn off (published cards are removed from the bucket)."))) var off = false
    @Option(name: .long, help: ArgumentHelp(L("Name shown to colleagues."))) var name: String?
    @Option(name: .long, help: ArgumentHelp(L("Bus that holds the bucket (empty: the first active team bus)."))) var bus: String?
    @Option(name: .long, help: ArgumentHelp(L("Also follow on this Mac: remote URL, repository folder, or namespace (gitlab.com/group)."))) var addRepo: [String] = []
    @Option(name: .long, help: ArgumentHelp(L("Remove an addition made on this Mac (the space rules are changed with agco team space --edit)."))) var removeRepo: [String] = []
    func run() throws {
        if on && off { fail(L("--on or --off, not both"), code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = [:]
        if on { p["enabled"] = true }
        if off { p["enabled"] = false }
        if let name { p["name"] = .string(name) }
        if let bus { p["bus"] = .string(bus) }
        if !addRepo.isEmpty || !removeRepo.isEmpty {
            var repos = daemonCall("team.status")["settings"]?["repos"]?.stringArray ?? []
            for r in addRepo {
                guard let n = teamRule(r) else { fail(L(format: "unreadable repository: %@ (neither a remote URL, nor a repository folder with a remote, nor host/group)", r), code: Exit.error) }
                if !repos.contains(n) { repos.append(n) }
            }
            for r in removeRepo {
                let n = teamRule(r) ?? r
                repos.removeAll { $0 == n }
            }
            p["repos"] = .array(repos.map { .string($0) })
        }
        guard !p.isEmpty else { fail(L("nothing to change (see agco team set --help)"), code: ExitCode.validationFailure.rawValue) }
        let s = daemonCall("team.set", .object(p))
        let local = s["repos"]?.stringArray ?? []
        print(L(format: "Team %@ · added on this Mac: %@", s["enabled"]?.boolValue == true ? L("turned on") : L("turned off"), local.isEmpty ? L("none") : local.joined(separator: ", ")))
    }
}

/// Team state sent by the daemon (`team.status`, `team.space`), in words.
func teamStateLabel(_ state: String) -> String {
    switch state {
    case "desactive": return L("turned off")
    case "sans_bus": return L("no bus")
    case "seau_absent": return L("bucket missing")
    case "injoignable": return L("unreachable")
    case "peer_only": return L("cards not available")
    case "actif": return L("active")
    case "sans_espace": return L("space not described")
    case "illisible": return L("unreadable")
    default: return state
    }
}

/// Repository rule: a remote URL, a namespace (`gitlab.com/acme`), or the `origin` remote of a directory's
/// repository.
func teamRule(_ s: String) -> String? {
    let path = (s as NSString).expandingTildeInPath
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", path, "remote", "get-url", "origin"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? TeamRepo.normalize(String(decoding: d, as: UTF8.self)) : nil
    }
    return TeamRules.normalize(s)
}

struct TeamSpaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "space", abstract: L("Team space: description, members, creation, changes, access."),
        discussion: L("""
        The space is the team bus bucket and its description (name, repository rules) stored in the bucket: a \
        colleague who joins only has to pick the bus and turn the team on (agco team set --on). A rule is a repository \
        URL, or a namespace that follows all the repositories of the group, subgroups included (gitlab.com/acme).

        Examples:
          agco team space
          agco team space --create --name Acme --repo gitlab.com/acme
          agco team space --edit --name "Acme" --repo gitlab.com/acme
          agco team space --verify
        """), aliases: ["espace"])
    @Flag(name: [.customLong("create"), .customLong("creer")], help: ArgumentHelp(L("Create the space (and the bucket if missing)."))) var create = false
    @Flag(name: [.customLong("edit"), .customLong("modifier")], help: ArgumentHelp(L("Change the name or the rules (--repo replaces all the rules)."))) var edit = false
    @Flag(name: [.customLong("verify"), .customLong("verifier")], help: ArgumentHelp(L("Check access: write, read back and purge a test key."))) var verify = false
    @Option(name: [.customLong("name"), .customLong("nom")], help: ArgumentHelp(L("Space name (default at creation: the bus name)."), valueName: "name")) var name: String?
    @Option(name: [.customLong("repo"), .customLong("depot")], help: ArgumentHelp(L("Repository rule: URL, repository folder, or host/group namespace. Repeatable."), valueName: "repo")) var repo: [String] = []
    @OptionGroup var opts: JSONOption

    func run() throws {
        if [create, edit, verify].filter({ $0 }).count > 1 {
            fail(L("--create, --edit or --verify: only one at a time"), code: ExitCode.validationFailure.rawValue)
        }
        let rules = repo.map { r -> String in
            guard let n = teamRule(r) else { fail(L(format: "unreadable rule: %@ (expected host/group, repository URL or repository folder)", r), code: ExitCode.validationFailure.rawValue) }
            return n
        }
        if create {
            guard !rules.isEmpty else { fail(L("at least one rule expected: --repo gitlab.com/group"), code: ExitCode.validationFailure.rawValue) }
            let busName = daemonCall("team.space")["bus"]?.stringValue ?? ""
            let name = name ?? busName.prefix(1).uppercased() + busName.dropFirst()
            let r = daemonCall("team.space.create", ["name": .string(name), "repos": .array(rules.map { .string($0) })])
            if opts.json { printJSON(r); return }
            print(L(format: "Space “%@” created on bus %@ (bucket %@).", name, r["bus"]?.stringValue ?? "?", r["bucket"]?.stringValue ?? "?"))
            print(L("To take part on this Mac: agco team set --on"))
            return
        }
        if edit {
            guard name != nil || !rules.isEmpty else { fail(L("nothing to change: --name or --repo"), code: ExitCode.validationFailure.rawValue) }
            var p: [String: JSONValue] = [:]
            if let name { p["name"] = .string(name) }
            if !rules.isEmpty { p["repos"] = .array(rules.map { .string($0) }) }
            let r = daemonCall("team.space.update", .object(p))
            if opts.json { printJSON(r); return }
            print(L(format: "Space updated on bus %@.", r["bus"]?.stringValue ?? "?"))
            return
        }
        if verify {
            let r = daemonCall("team.space.check")
            if opts.json { printJSON(r); return }
            func ok(_ k: String) -> String { r[k]?.boolValue == true ? "ok" : L("failed") }
            var parts = [L(format: "write %@", ok("write")), L(format: "read back %@", ok("read")), L(format: "cleanup %@", ok("cleaned"))]
            if let ms = r["latency_ms"]?.intValue { parts.append("\(ms) ms") }
            if let h = r["ttl_hours"]?.doubleValue { parts.append(L(format: "entries kept %lld h", Int(h.rounded()))) }
            if let n = r["history"]?.intValue { parts.append(L(format: "history %lld", n)) }
            print(L(format: "Access to bucket %@ of bus %@: %@", r["bucket"]?.stringValue ?? "?", r["bus"]?.stringValue ?? "?", parts.joined(separator: " · ")))
            if let e = r["error"]?.stringValue { print("  \(e)") }
            if r["ok"]?.boolValue != true { Foundation.exit(Exit.error) }
            return
        }
        let v = daemonCall("team.space")
        if opts.json { printJSON(v); return }
        Self.render(v).forEach { print($0) }
    }

    static func render(_ v: JSONValue) -> [String] {
        let state = v["state"]?.stringValue ?? "?"
        let bus = v["bus"]?.stringValue ?? L("no bus")
        let bucket = v["bucket"]?.stringValue ?? "?"
        var out: [String] = []
        switch state {
        case "sans_bus":
            return [L(format: "No active team bus%@: turn the bus on in the app's Threads view (agco bus).", v["detail"]?.stringValue.map { " (\($0))" } ?? "")]
        case "seau_absent":
            return [L(format: "No space yet on bus %@: bucket %@ does not exist.", bus, bucket),
                    L("Create it: agco team space --create --name <name> --repo <host/group>")]
        case "injoignable":
            return [v["detail"]?.stringValue.map { L(format: "Bus %@ unreachable: %@.", bus, $0) } ?? L(format: "Bus %@ unreachable.", bus)]
        case "peer_only":
            return [L(format: "No space on bus %@: %@.", bus, v["detail"]?.stringValue ?? "")]
        case "sans_espace":
            out.append(L(format: "Bucket %@ of bus %@ exists but the space is not described%@.", bucket, bus, v["detail"]?.stringValue.map { " (\($0))" } ?? ""))
            out.append(L("Describe it: agco team space --create --name <name> --repo <host/group>"))
        case "illisible":
            out.append(L(format: "Space of bus %@: %@.", bus, v["detail"]?.stringValue ?? L("unreadable description")))
        default:
            let s = v["space"]
            out.append(L(format: "Space “%@” on bus %@ (bucket %@)", s?["name"]?.stringValue ?? "?", bus, bucket))
            out.append(L(format: "  rules: %@", s?["repos"]?.stringArray.joined(separator: ", ") ?? ""))
            var line = L(format: "  created by %@ on %@", s?["created_by"]?.stringValue ?? "?", s?["created_at"]?.intValue.map(formatAgo) ?? "?")
            if let e = s?["edition"]?.intValue, e > 1 {
                line += L(format: " · changed by %@ on %@ (edition %lld)", s?["updated_by"]?.stringValue ?? "?", s?["updated_at"]?.intValue.map(formatAgo) ?? "?", e)
            }
            out.append(line)
        }
        let members = v["members"]?.arrayValue ?? []
        if !members.isEmpty {
            out.append(L("  members:"))
            for m in members {
                var parts = ["\(m["name"]?.stringValue ?? "?")\(m["me"]?.boolValue == true ? L(" (you)") : "")"]
                if let t = m["last_seen"]?.intValue { parts.append(L(format: "seen on %@", formatAgo(t))) }
                let n = m["cards"]?.intValue ?? 0
                parts.append(L(format: "%lld card%@", n, n > 1 ? "s" : ""))
                if let ver = m["version"]?.stringValue { parts.append(ver) }
                out.append("    " + parts.joined(separator: " · "))
            }
        }
        let me = v["me"]
        let local = me?["local_rules"]?.stringArray ?? []
        out.append(L(format: "  this Mac: %@", me?["enabled"]?.boolValue == true ? L("takes part") : L("does not take part (agco team set --on)"))
                   + L(format: " · %lld card(s) published", me?["published"]?.intValue ?? 0)
                   + (local.isEmpty ? "" : L(format: " · local additions: %@", local.joined(separator: ", "))))
        return out
    }
}

struct TeamCardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "card", abstract: L("Card a session would publish, to review before the first send."))
    @Argument(help: ArgumentHelp(L("Session (ID or prefix)."))) var session: String
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("team.preview", ["session": .string(session)])
        if opts.json { printJSON(r); return }
        let reasons = r["reasons"]?.stringArray ?? []
        print(reasons.isEmpty ? L("This card is published:") : L(format: "This card is not published (%@):", reasons.joined(separator: "; ")))
        if let c = r["card"], c != .null { printJSON(c) } else { print(L("(no card)")) }
    }
}

struct TeamDiscreetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "discreet", abstract: L("Make a session hidden: its card is not published."))
    @Argument(help: ArgumentHelp(L("Session (ID or prefix)."))) var session: String
    @Flag(name: .long, help: ArgumentHelp(L("Make it visible again."))) var off = false
    func run() throws {
        let r = daemonCall("team.discreet", ["session": .string(session), "discreet": .bool(!off)])
        print(L(format: "%@: %@", String(r["session"]?.stringValue?.prefix(8) ?? ""), off ? L("visible to the team") : L("hidden, its card leaves the bucket at the next sync")))
    }
}

struct TeamVerdictCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "verdict", abstract: L("Say whether a match was a real duplicate."))
    @Argument(help: ArgumentHelp(L("Match number (agco team report)."))) var id: Int64
    @Argument(help: ArgumentHelp(L("true, false or none."))) var verdict: String
    func run() throws {
        guard TeamMatchStore.verdictInput.keys.contains(verdict) else { fail(L("verdict expected: true, false or none"), code: ExitCode.validationFailure.rawValue) }
        _ = daemonCall("team.verdict", ["id": .int(id), "verdict": .string(verdict)])
        print(L(format: "#%lld: %@", id, verdict))
    }
}

struct TeamBucketCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "bucket", abstract: L("Card bucket on the chosen bus: state, or creation."), aliases: ["seau"])
    @Flag(name: [.customLong("create"), .customLong("creer")], help: ArgumentHelp(L("Create the bucket if missing (TTL 72 h, one value per key)."))) var create = false
    func run() throws {
        if create {
            let r = daemonCall("team.bucket.create")
            print(L(format: "Bucket %@ ready on bus %@.", r["bucket"]?.stringValue ?? "?", r["bus"]?.stringValue ?? "?"))
        } else {
            let st = daemonCall("team.status")
            let state = st["state"]?.stringValue ?? "?"
            print(L(format: "Bucket %@ on %@: %@", st["bucket"]?.stringValue ?? "?", st["bus"]?.stringValue ?? L("no bus"),
                    state == "seau_absent" ? L("missing (agco team bucket --create)") : teamStateLabel(state)))
        }
    }
}
