import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// `agco room`: discussion between open sessions, led by a host session (same as
/// "Open a room…" in the app).
struct RoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "room",
        abstract: L("Rooms: have several open sessions talk to each other, led by a host session."),
        subcommands: [RoomOpenCommand.self, RoomListCommand.self, RoomThreadCommand.self, RoomStopCommand.self,
                      RoomInvitesCommand.self, RoomAcceptCommand.self, RoomDeclineCommand.self, RoomPostCommand.self],
        defaultSubcommand: RoomListCommand.self, aliases: ["salle"])
}

struct RoomOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open",
        abstract: L("Open a room: start the host in a new tab with the instructions."), aliases: ["ouvrir"])
    @Argument(help: ArgumentHelp(L(format: "Open sessions of the same profile (identifiers or prefixes), 2 to %lld with the colleagues.", Rooms.maxParticipants))) var sessions: [String]
    @Option(name: [.customLong("colleague"), .customLong("collegue")], help: ArgumentHelp(L("Space colleague to invite (identity on the bus); they choose their session when accepting. Repeatable."), valueName: "colleague")) var colleague: [String] = []
    @Option(name: [.customLong("team"), .customLong("equipe")], help: ArgumentHelp(L("Team of the invited colleagues: name or identifier (optional if only one team has them)."), valueName: "team")) var team: String?
    @Option(name: [.customLong("subject"), .customLong("sujet")], help: ArgumentHelp(L("Subject of the discussion."), valueName: "subject")) var subject: String
    @Option(name: [.customLong("rounds"), .customLong("tours")], help: ArgumentHelp(L(format: "Maximum number of rounds (%lld-%lld), or 0 for no limit.", Rooms.roundsRange.lowerBound, Rooms.roundsRange.upperBound), valueName: "rounds")) var rounds = 3
    @Option(name: .long, help: ArgumentHelp(L("Room budget in dollars at API prices, participants included: alert at 80%, stop at the budget. By default, about $0.50 per session on the first round, then $0.25 per round."))) var budget: Double?
    @Flag(name: [.customLong("no-budget"), .customLong("sans-budget")], help: ArgumentHelp(L("No spending cap: the room runs until the summary or until “agco room stop”."))) var noBudget = false
    @Option(name: [.customLong("folder"), .customLong("dossier")], help: ArgumentHelp(L("Folder where the host opens: it loads its instructions (CLAUDE.md, skills). By default, the folder of the first session."), valueName: "folder")) var folder: String?
    @Flag(name: [.customLong("preview"), .customLong("apercu")], help: ArgumentHelp(L("Show the instructions without starting anything."))) var preview = false
    @Flag(name: [.customLong("wake"), .customLong("reveiller")], help: ArgumentHelp(L("Wake the asleep or stopped sessions first (resumed in a new tab); without this option, the host asks them through agco ask, without waking them."))) var wake = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var o: [String: JSONValue] = ["ids": .array(sessions.map { .string($0) }), "subject": .string(subject), "rounds": .int(Int64(rounds)),
                                      "max_usd": noBudget ? .null : .double(budget ?? Rooms.suggestedBudget(participants: sessions.count + colleague.count, rounds: max(rounds, 1))),
                                      "local_ok": true]
        // Relative path: resolved here, the daemon does not have this terminal's current directory.
        if let folder { o["cwd"] = .string(URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).standardizedFileURL.path) }
        if !colleague.isEmpty {
            let teams = daemonCall("rooms.colleagues", nil).arrayValue ?? []
            o["colleagues"] = .array(colleague.map { a in
                let mine = teams.filter { ($0["members"]?.arrayValue ?? []).contains { $0.stringValue == a } }
                return ["bus": .string(sendBus(team, teams: team == nil && !mine.isEmpty ? mine : teams)), "to": .string(a)]
            })
        }
        let p = JSONValue.object(o)
        if wake { try wakeAndWait(p) }
        if preview {
            let r = daemonCall("rooms.draft", p)
            if opts.json { printJSON(r); return }
            print(r["prompt"]?.stringValue ?? "")
            return
        }
        let r = daemonCall("rooms.open", p)
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        let animator = r["room"]?["animatorSessionID"]?.stringValue ?? "?"
        print(L(format: "room open: host %1$@ in a new tab. Thread: agco room thread %1$@", String(animator.prefix(8))))
        if !colleague.isEmpty { print(L(format: "invitation sent to %@: their session will answer once the invitation is accepted", colleague.joined(separator: ", "))) }
        for f in r["failed_invitations"]?.arrayValue ?? [] { print(L(format: "invitation not sent: %@", f.stringValue ?? "")) }
    }
}

/// Wakes up participants that are not running, then waits until they are open (one minute at most).
func wakeAndWait(_ p: JSONValue) throws {
    let db = openReadOnly()
    var woke = 0
    for ref in p["ids"]?.stringArray ?? [] {
        let id = (try? db.read { try String.fetchOne($0, sql: "SELECT id FROM sessions WHERE id LIKE ? || '%' LIMIT 1", arguments: [ref]) }) ?? ref
        let live = (try? db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM live_processes WHERE session_id=?)", arguments: [id]) }) ?? false
        if live { continue }
        let r = daemonCall("sessions.wake", ["id": .string(id), "local_ok": true])
        runHandoffs(r)
        woke += 1
    }
    guard woke > 0 else { return }
    for _ in 0..<30 {
        Thread.sleep(forTimeInterval: 2)
        if (try? AgtClient().call("rooms.draft", p)) != nil { return }
    }
    throw ValidationError(L("the woken sessions are still not open after one minute"))
}

struct RoomListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: L("Rooms opened from the app or the CLI."), aliases: ["liste"])
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.list", nil)
        if opts.json { printJSON(r); return }
        let rooms = r.arrayValue ?? []
        if rooms.isEmpty { print(L("no rooms")); return }
        for room in rooms {
            let names = (room["participants"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            let stop = room["stopReason"]?.stringValue.map { "  ·  " + L(format: "stopped (%@)", $0 == "budget" ? L("budget reached") : $0 == "manual" ? L("manually") : $0) } ?? ""
            print("\(room["animatorSessionID"]?.stringValue?.prefix(8) ?? "?")  \(room["subject"]?.stringValue ?? "")  ·  \(names.joined(separator: ", "))\(stop)")
        }
    }
}

/// Room designated by a prefix of its identifier or of its host's.
func resolveRoom(_ prefix: String) throws -> String {
    let hits = (daemonCall("rooms.list", nil).arrayValue ?? []).filter {
        ($0["animatorSessionID"]?.stringValue ?? "").hasPrefix(prefix) || ($0["id"]?.stringValue ?? "").hasPrefix(prefix)
    }
    guard hits.count == 1, let id = hits[0]["id"]?.stringValue else {
        throw ValidationError(hits.isEmpty ? L(format: "unknown room %@", prefix) : L(format: "ambiguous prefix %@", prefix))
    }
    return id
}

struct RoomStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stop",
        abstract: L("Stop a room: put the host to sleep (the tab can be resumed, the thread stays readable)."), aliases: ["arreter"])
    @Argument(help: ArgumentHelp(L("Room: identifier of the host or of the room (prefix accepted)."), valueName: "room")) var room: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.stop", ["id": .string(try resolveRoom(room)), "local_ok": true])
        if opts.json { printJSON(r); return }
        print(L("room stopped"))
    }
}

struct RoomThreadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "thread", abstract: L("Thread of a room, read from the host's transcript."), aliases: ["fil"])
    @Argument(help: ArgumentHelp(L("Room: identifier of the host or of the room (prefix accepted)."), valueName: "room")) var room: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.thread", ["id": .string(try resolveRoom(room))])
        if opts.json { printJSON(r); return }
        if let total = r["cost_usd"]?["total"]?.doubleValue {
            let max = r["room"]?["maxUSD"]?.doubleValue
            print(L(format: "cost: $%.2f", total) + (max.map { " " + L(format: "out of $%.2f", $0) } ?? "") + " " + L("at API prices") + "\n")
        }
        for m in r["messages"]?.arrayValue ?? [] {
            let kind = m["kind"]?.stringValue ?? ""
            let head: String
            switch kind {
            case "envoi": head = L(format: "host → %@", m["to"]?.stringValue ?? "?")
            case "reception": head = L(format: "%@ → host", m["from"]?.stringValue ?? "?")
            case "consigne": head = L("instructions")
            case "utilisateur": head = L("you")
            default: head = L("host")
            }
            print("── \(head)")
            print((m["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            print()
        }
    }
}

/// `agco room invitations`: teammates' rooms this Mac is invited to.
struct RoomInvitesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "invitations", abstract: L("Invitations received to colleagues' rooms."))
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.invitations", nil)
        if opts.json { printJSON(r); return }
        let list = r.arrayValue ?? []
        if list.isEmpty { print(L("no invitations")); return }
        for g in list {
            let status = g["status"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)).map { L(RoomRemote.label($0)) } ?? "?"
            var line = "\(g["id"]?.stringValue ?? "?")  " + L(format: "“%@” from %@", g["subject"]?.stringValue ?? "", g["from"]?.stringValue ?? "?") + "  ·  \(status)"
            if let t = g["session_title"]?.stringValue { line += "  ·  " + L(format: "session “%@”", t) }
            if let m = g["max_usd"]?.doubleValue {
                line += "  ·  " + L(format: "$%.2f of $%.2f, %lld question(s)", g["spent_usd"]?.doubleValue ?? 0, m, g["questions"]?.intValue ?? 0)
            }
            print(line)
        }
    }
}

/// Invitation designated by a prefix of its identifier.
func resolveInvitation(_ prefix: String) throws -> String {
    let hits = (daemonCall("rooms.invitations", nil).arrayValue ?? []).compactMap { $0["id"]?.stringValue }.filter { $0.hasPrefix(prefix) }
    guard hits.count == 1 else { throw ValidationError(hits.isEmpty ? L(format: "unknown invitation %@", prefix) : L(format: "ambiguous prefix %@", prefix)) }
    return hits[0]
}

struct RoomAcceptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accept",
        abstract: L("Accept an invitation: the chosen session will answer the room's questions, without tools, under your account."), aliases: ["accepter"])
    @Argument(help: ArgumentHelp(L("Invitation (identifier or prefix, see agco room invitations)."))) var invitation: String
    @Option(name: .long, help: ArgumentHelp(L("Session that will answer (identifier or prefix)."))) var session: String
    @Option(name: [.customLong("cap"), .customLong("plafond")], help: ArgumentHelp(L(format: "Cap in dollars at API prices for the whole room (%@ to %@).", "\(RoomRemote.guestBudgetRange.lowerBound)", "\(RoomRemote.guestBudgetRange.upperBound)"), valueName: "cap")) var cap = RoomRemote.defaultGuestBudget
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.accept", ["id": .string(try resolveInvitation(invitation)), "session": .string(session), "max_usd": .double(cap)])
        if opts.json { printJSON(r); return }
        print(L(format: "invitation accepted: “%@” will answer in “%@”", r["session_title"]?.stringValue ?? session, r["subject"]?.stringValue ?? ""))
    }
}

struct RoomDeclineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "decline",
        abstract: L("Decline an invitation, or withdraw your session from a room already accepted."), aliases: ["decliner"])
    @Argument(help: ArgumentHelp(L("Invitation (identifier or prefix)."))) var invitation: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.decline", ["id": .string(try resolveInvitation(invitation))])
        if opts.json { printJSON(r); return }
        print(r["status"]?.stringValue == "left" ? L("session withdrawn from the room") : L("invitation declined"))
    }
}
