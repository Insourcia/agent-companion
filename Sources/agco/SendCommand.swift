import AgtCore
import ArgumentParser
import Foundation

struct SendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send",
        abstract: L("Send a session to a colleague through the space; resume a received session, or receive a file."),
        discussion: L("""
        The transcript is sent encrypted for the colleague's Macs, secrets masked after review, with the branch and the last
        commit: never a file of the repository, the code goes through git. The colleague resumes the session in their profile and
        their clone, under their own account. A send is announced by a bus message that carries “envoi:<id>”.
        """),
        subcommands: [SendSessionCommand.self, SendPushCommand.self, SendShowCommand.self, SendResumeCommand.self, SendReceiveCommand.self], aliases: ["envoi"])
}

/// Team bus: the named one, otherwise the only one. `teams`: `[{bus, nom}]`.
func sendBus(_ team: String?, teams: [JSONValue]) -> String {
    let all = teams.compactMap { t -> (bus: String, name: String)? in
        guard let b = t["bus"]?.stringValue else { return nil }
        return (b, t["name"]?.stringValue ?? b)
    }
    let matches = team.map { e in all.filter { $0.name.lowercased() == e.lowercased() || $0.bus == e || $0.bus == "espace-\(e)" } } ?? all
    guard matches.count == 1 else {
        let list = all.map(\.name).joined(separator: ", ")
        fail(all.isEmpty ? L("no reachable team (Settings › Team)")
             : team == nil ? L(format: "several teams, specify --team: %@", list) : L(format: "team “%@” not found: %@", team!, list), code: Exit.notFound)
    }
    return matches[0].bus
}

/// Display labels for the `type` of a send ("session", "fichier") and the `action` of an import (wire values).
func sendTypeLabel(_ t: String) -> String {
    switch t {
    case "session": return L("session")
    case "fichier": return L("file")
    default: return t
    }
}

func importActionLabel(_ a: String) -> String {
    switch a {
    case "copie": return L("session copied")
    case "fusion": return L("session merged")
    case "rattrapage": return L("session caught up")
    case "identique": return L("already up to date")
    default: return a
    }
}

/// Teams connected on this Mac, as buses.
func spaceTeamBuses() -> [JSONValue] {
    (daemonCall("space.status")["spaces"]?.arrayValue ?? []).flatMap { s in
        (s["teams"]?.arrayValue ?? []).compactMap { t -> JSONValue? in
            guard let id = t["id"]?.stringValue else { return nil }
            return ["bus": .string("espace-\(id)"), "name": t["name"] ?? .string(id)]
        }
    }
}

struct SendTeamOption: ParsableArguments {
    @Option(name: [.customLong("team"), .customLong("equipe")], help: ArgumentHelp(L("Team: name or identifier (optional if there is only one)."), valueName: "team")) var team: String?
}

/// Received send: the only team that knows it, or the named one.
func openSendInfo(_ id: String, _ team: SendTeamOption) -> (bus: String, info: JSONValue) {
    let teams = spaceTeamBuses()
    let buses = team.team == nil ? teams.compactMap { $0["bus"]?.stringValue } : [sendBus(team.team, teams: teams)]
    var lastError = L("no reachable team in the space")
    for b in buses {
        do { return (b, try AgtClient().call("send.open", ["bus": .string(b), "id": .string(id)], timeout: 600)) }
        catch { lastError = "\(error)" }
    }
    fail(lastError, code: Exit.notFound)
}

struct SendSessionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session",
        abstract: L("Review then send a session to a colleague (secrets masked, git state checked)."))
    @Argument(help: ArgumentHelp(L("Session (identifier or prefix)."))) var session: String
    @Option(name: [.customLong("to"), .customLong("a")], help: ArgumentHelp(L("Recipient: short name on the team's bus."))) var to: String
    @Option(name: .long, help: ArgumentHelp(L("Note for the colleague."))) var note: String?
    @Flag(name: [.customLong("mask-doubtful"), .customLong("masquer-douteux")], help: ArgumentHelp(L("Also mask the flagged doubtful strings."))) var maskDoubtful = false
    @Flag(name: [.customLong("yes"), .customLong("oui")], help: ArgumentHelp(L("Send without asking (review done)."))) var yes = false
    @OptionGroup var team: SendTeamOption
    @OptionGroup var opts: JSONOption

    func run() throws {
        if !yes, isatty(0) == 0 { fail(L("review required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
        let prep = daemonCallLong("send.prepare", ["session": .string(session), "mask_doubtful": .bool(maskDoubtful)])
        let bus = sendBus(team.team, teams: prep["teams"]?.arrayValue ?? [])
        if !yes || !opts.json { Self.review(prep) }
        if !yes {
            FileHandle.standardError.write(("\n" + L(format: "Send to %@? (y/N) ", to)).data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), a == "o" || a == "oui" || a == "y" || a == "yes" else { print(L("nothing was sent")); return }
        }
        var p: [String: JSONValue] = ["preparation": prep["preparation"] ?? .null, "bus": .string(bus), "to": .string(to)]
        if let note { p["note"] = .string(note) }
        let r = daemonCallLong("send.send", .object(p))
        if opts.json { printJSON(r); return }
        print(L(format: "Sent: %@ (envoi:%@)", r["output"]?.stringValue ?? "", r["id"]?.stringValue ?? "?"))
    }

    static func review(_ p: JSONValue) {
        let size = ByteCountFormatter.string(fromByteCount: p["size"]?.intValue ?? 0, countStyle: .file)
        print(L(format: "Session “%@”: %lld file(s), %@", p["title"]?.stringValue ?? "?", p["files"]?.intValue ?? 0, size))
        if p["in_progress"]?.boolValue == true { print("  ⚠ " + L("session in progress: the transcript is sent as it is now")) }
        if let g = p["git"], g != .null {
            print("  " + L(format: "repository %@, branch %@", g["remote"]?.stringValue ?? L("no remote"), g["branch"]?.stringValue ?? L("detached")))
            if g["pushed"]?.boolValue != true {
                let ahead = g["ahead"]?.intValue ?? 0
                print(g["upstream"] == nil ? "  ⚠ " + L(format: "branch never pushed: agco send push %@", p["session"]?.stringValue ?? "")
                      : "  ⚠ " + L(format: "%lld commit(s) not pushed yet: agco send push %@", ahead, p["session"]?.stringValue ?? ""))
            }
            let dirty = g["modified_count"]?.intValue ?? 0
            if dirty > 0 { print("  ⚠ " + L(format: "%lld modified file(s) not committed: they are not sent", dirty)) }
        } else {
            print("  " + L("folder outside a git repository: the colleague will choose where to resume it"))
        }
        let masked = p["masked"]?.arrayValue ?? []
        print(L(format: "Masked: %lld", p["masked_count"]?.intValue ?? 0))
        for m in masked.prefix(20) { print("  · \(L(m["kind"]?.stringValue ?? "")) : \(m["excerpt"]?.stringValue ?? "")") }
        let doubtful = p["doubtful"]?.arrayValue ?? []
        print(L(format: "Doubtful (left as is, --mask-doubtful to mask them): %lld", p["doubtful_count"]?.intValue ?? 0))
        for m in doubtful.prefix(20) { print("  · \(m["excerpt"]?.stringValue ?? "")") }
    }
}

struct SendPushCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "push", abstract: L("Push the session's branch before sending it."), aliases: ["pousser"])
    @Argument(help: ArgumentHelp(L("Session (identifier or prefix)."))) var session: String
    func run() throws {
        let r = daemonCallLong("send.push", ["session": .string(session)])
        print(r["output"]?.stringValue ?? L("pushed"))
    }
}

struct SendShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: L("See what a received send contains, without resuming it."), aliases: ["ouvrir"])
    @Argument(help: ArgumentHelp(L("Send identifier (envoi:<id> in the message)."))) var id: String
    @OptionGroup var team: SendTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let (_, i) = openSendInfo(id.replacingOccurrences(of: "envoi:", with: ""), team)
        if opts.json { printJSON(i); return }
        print(L(format: "%@ “%@” from %@", sendTypeLabel(i["type"]?.stringValue ?? "?"), i["name"]?.stringValue ?? "?", i["from"]?.stringValue ?? "?") + (i["note"]?.stringValue.map { " : \($0)" } ?? ""))
        if let s = i["session"] {
            if let g = s["git"] { print("  " + L(format: "repository %@, branch %@", g["remote"]?.stringValue ?? "?", g["branch"]?.stringValue ?? L("not pushed"))) }
            let clones = i["folders"]?.stringArray ?? []
            print(clones.isEmpty ? "  " + L(format: "no known clone on this Mac (suggestion: %@, --clone)", i["suggestion"]?.stringValue ?? "?") : "  " + L(format: "clones: %@", clones.joined(separator: ", ")))
            print("  " + L(format: "profiles: %@", (i["profiles"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }.joined(separator: ", ")))
        }
        if let r = i["received"] { print("  " + L(format: "already received: %@", r["command"]?.stringValue ?? r["path"]?.stringValue ?? "")) }
    }
}

struct SendResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume",
        abstract: L("Import a received session into a profile and its clone of the repository, then open it."), aliases: ["reprendre"])
    @Argument(help: ArgumentHelp(L("Send identifier."))) var id: String
    @Option(name: [.customLong("profile"), .customLong("profil")], help: ArgumentHelp(L("Claude Code profile (folder or name; the only active one by default)."), valueName: "profile")) var profile: String?
    @Option(name: [.customLong("folder"), .customLong("dossier")], help: ArgumentHelp(L("Clone of the repository (the only known one by default), or folder to clone into with --clone."), valueName: "folder")) var folder: String?
    @Flag(name: [.customLong("clone"), .customLong("cloner")], help: ArgumentHelp(L("Clone the repository into --folder."))) var clone = false
    @Flag(name: [.customLong("open"), .customLong("ouvrir")], help: ArgumentHelp(L("Open the session in a new terminal tab."))) var open = false
    @OptionGroup var team: SendTeamOption
    @OptionGroup var opts: JSONOption
    func run() throws {
        let clean = id.replacingOccurrences(of: "envoi:", with: "")
        let (bus, i) = openSendInfo(clean, team)
        guard i["type"]?.stringValue == "session" else { fail(L(format: "this send is a file: agco send receive %@", clean), code: Exit.error) }
        let profiles = i["profiles"]?.arrayValue ?? []
        guard let profile = profile ?? (profiles.count == 1 ? profiles[0]["folder"]?.stringValue : nil) else {
            fail(L(format: "specify --profile: %@", profiles.compactMap { $0["name"]?.stringValue }.joined(separator: ", ")), code: Exit.error)
        }
        let clones = i["folders"]?.stringArray ?? []
        guard let dir = folder ?? (clone ? i["suggestion"]?.stringValue : clones.count == 1 ? clones[0] : nil) else {
            fail(clones.isEmpty ? L("no known clone: --folder <clone>, or --clone [--folder <where>]") : L(format: "specify --folder: %@", clones.joined(separator: ", ")), code: Exit.error)
        }
        let r = daemonCallLong("send.resume", ["bus": .string(bus), "id": .string(clean), "profile": .string(profile),
                                                   "folder": .string(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath).path),
                                                   "clone": .bool(clone), "open": .bool(open)])
        if opts.json { printJSON(r); return }
        print(L(format: "Session imported into %@ (%@), folder %@", r["profile"]?.stringValue ?? "?", importActionLabel(r["action"]?.stringValue ?? ""), r["folder"]?.stringValue ?? "?"))
        for n in r["git"]?.stringArray ?? [] { print("  " + L(format: "git: %@", n)) }
        if let e = r["open_error"]?.stringValue { print("  " + L(format: "cannot open: %@", e)) }
        print(r["command"]?.stringValue ?? "")
    }
}

struct SendReceiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "receive", abstract: L("Save a file dropped for you (Downloads by default)."), aliases: ["recevoir"])
    @Argument(help: ArgumentHelp(L("Send identifier."))) var id: String
    @Option(name: .shortAndLong, help: ArgumentHelp(L("Destination folder or path."))) var output: String?
    @OptionGroup var team: SendTeamOption
    func run() throws {
        let clean = id.replacingOccurrences(of: "envoi:", with: "")
        let (bus, i) = openSendInfo(clean, team)
        guard i["type"]?.stringValue == "fichier" else { fail(L(format: "this send is a session: agco send resume %@", clean), code: Exit.error) }
        var p: [String: JSONValue] = ["bus": .string(bus), "id": .string(clean)]
        if let output { p["destination"] = .string(URL(fileURLWithPath: (output as NSString).expandingTildeInPath).path) }
        let r = daemonCallLong("send.receive", .object(p))
        print(L(format: "Received from %@: %@", r["from"]?.stringValue ?? "?", r["path"]?.stringValue ?? "?"))
    }
}
