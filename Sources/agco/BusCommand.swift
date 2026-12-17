import AgtCore
import ArgumentParser
import Foundation
import GRDB

struct BusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "bus",
        abstract: L("Inter-session bus threads: read them, go to the session, send through the team scripts."),
        discussion: L("""
        Team buses come from ~/.agent-bus/buses/*/config and are only read once enabled (agco bus enable <bus>).
        The local bus runs on 127.0.0.1 (agco bus local --on). Sending goes through agent-bus-say.sh; its refusal is shown as is.
        """),
        subcommands: [BusStatusCommand.self, BusThreadsCommand.self, BusShowCommand.self, BusGoCommand.self, BusHandCommand.self, BusTopicCommand.self, BusTopicsCommand.self, BusDraftCommand.self,
                      BusSendCommand.self, BusListenCommand.self, BusReadCommand.self, BusEnableCommand.self, BusLocalCommand.self, BusAutoCommand.self,
                      BusSwitchCommand.self, BusWhereCommand.self, BusUseCommand.self, BusQueueCommand.self, BusTuneCommand.self])
}

/// Default bus: the one given by --bus, otherwise the only active one, otherwise the one chosen with `agco bus use`.
func defaultBus(_ given: String?) -> String {
    // The name the app shows ("Insourcia (peer to peer)") names its bus as well as the identifier does. Daemon
    // unreachable: the name as given, for the commands that only read the database.
    if let given {
        let buses = (try? AgtClient().call("bus.status"))?["buses"]?.arrayValue ?? []
        if buses.contains(where: { $0["bus"]?.stringValue == given }) { return given }
        let byLabel = buses.filter { $0["label"]?.stringValue?.caseInsensitiveCompare(given) == .orderedSame }.compactMap { $0["bus"]?.stringValue }
        return byLabel.count == 1 ? byLabel[0] : given
    }
    let st = daemonCall("bus.status")
    let active = (st["buses"]?.arrayValue ?? []).filter { $0["enabled"]?.boolValue == true }.compactMap { $0["bus"]?.stringValue }
    if active.count == 1 { return active[0] }
    if let chosen = st["default"]?.stringValue, active.contains(chosen) { return chosen }
    if active.isEmpty { fail(L("no active bus: agco bus enable <bus> or agco bus local --on"), code: Exit.error) }
    fail(L(format: "several active buses (%@): use --bus, or choose one with agco bus use <bus>", active.joined(separator: ", ")),
         code: ExitCode.validationFailure.rawValue)
}

/// `agco bus use <bus>`: the bus `agco bus` takes when several are active. This is how a Mac moves from the space
/// team to the peer-to-peer one while keeping the space readable.
struct BusUseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "use",
        abstract: L("Choose the bus agco bus uses when several are active (--clear: no default)."))
    @Argument(help: ArgumentHelp(L("Bus (see agco bus status)."))) var bus: String?
    @Flag(name: .long, help: ArgumentHelp(L("No default bus any more."))) var clear = false
    func run() throws {
        guard clear || bus != nil else {
            let d = daemonCall("bus.status")["default"]?.stringValue
            print(d.map { L(format: "default bus: %@", $0) } ?? L("no default bus"))
            return
        }
        let r = daemonCall("bus.use", ["bus": .string(clear ? "" : bus ?? "")])
        print(r["default"]?.stringValue.map { L(format: "default bus: %@", $0) } ?? L("no default bus"))
    }
}

/// `agco bus tune`: channels the current session listens to on top of its repository's scopes.
struct BusTuneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "tune",
        abstract: L("Listen to channels in this session, on top of its repository's scopes."),
        discussion: L("""
        A channel is a scope that matches no repository: two sessions tuned to it talk to each other for the time of \
        a topic (agco bus send <who> "<message>" --scope <channel>), the others see nothing. A session tuned to \
        accueil takes in what nobody else expects. Subscriptions last 7 days without a change.
        """))
    @Argument(help: ArgumentHelp(L("Channels to add."))) var channels: [String] = []
    @Flag(name: .long, help: ArgumentHelp(L("Show this session's channels."))) var list = false
    @Flag(name: .long, help: ArgumentHelp(L("With --list: every session's channels."))) var all = false
    @Flag(name: .long, help: ArgumentHelp(L("Stop listening to every channel: only the repository's scopes remain."))) var forget = false
    @Option(name: .long, help: ArgumentHelp(L("Session (ID or prefix; absent: the one the command runs in)."))) var session: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if list && all {
            let r = daemonCall("bus.tune")
            if opts.json { printJSON(r); return }
            let sessions = r["sessions"]?.objectValue ?? [:]
            if sessions.isEmpty { print(L("No session listens to a channel.")); return }
            for (sid, chans) in sessions.sorted(by: { $0.key < $1.key }) {
                print("\(sid.prefix(8))  " + (chans.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", "))
            }
            return
        }
        guard let sid = session ?? currentSessionID(openReadOnly()) else {
            fail(L("Claude Code session not found (use --session)"), code: Exit.error)
        }
        var p: [String: JSONValue] = ["session": .string(sid)]
        if forget { p["forget"] = .bool(true) } else if !channels.isEmpty { p["channels"] = .array(channels.map { .string($0) }) }
        let r = daemonCall("bus.tune", .object(p))
        if opts.json { printJSON(r); return }
        let mine = (r["channels"]?.arrayValue ?? []).compactMap(\.stringValue)
        print(mine.isEmpty ? L("This session listens to its repository's scopes only.")
                           : L(format: "This session also listens to: %@", mine.joined(separator: ", ")))
    }
}

/// `agco bus topic <channel>`: the session holds the topic the channel stands for, and says where it stands. A
/// message on that topic comes to it, even asleep. Waiting for a decision, whoever gets a message on it is told not to
/// act on it.
struct BusTopicCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "topic",
        abstract: L("Hold a topic through a channel, and say where it stands: in progress, waiting for a decision, or done."))
    @Argument(help: ArgumentHelp(L("Channel that names the topic (ocr, cadence-inpi)."))) var channel: String
    @Option(name: .long, help: ArgumentHelp(L("The topic waits for the user's decision: what it waits for."))) var waiting: String?
    @Flag(name: .long, help: ArgumentHelp(L("The topic is done: release the channel."))) var done = false
    @Option(name: .long, help: ArgumentHelp(L("Session (ID or prefix; absent: the one the command runs in)."))) var session: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        guard let sid = session ?? currentSessionID(openReadOnly()) else {
            fail(L("Claude Code session not found (use --session)"), code: Exit.error)
        }
        var p: [String: JSONValue] = ["session": .string(sid), "channel": .string(channel),
                                      "state": .string(done ? "done" : waiting != nil ? "waiting" : "active")]
        if let waiting { p["note"] = .string(waiting) }
        let r = daemonCall("bus.topic", .object(p))
        if opts.json { printJSON(r); return }
        if done { print(L(format: "Topic %@ released.", channel)) }
        else if let waiting { print(L(format: "Topic %@ held, waiting for a decision: %@", channel, waiting)) }
        else { print(L(format: "Topic %@ held, in progress.", channel)) }
    }
}

/// `agco bus topics`: the topics held on this Mac, by whom, and the decisions they wait for.
struct BusTopicsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "topics",
        abstract: L("Topics held on this Mac: which session, its state, and the decisions waiting."))
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("bus.topics")
        if opts.json { printJSON(r); return }
        let topics = r["topics"]?.arrayValue ?? []
        if topics.isEmpty { print(L("No topic held.")); return }
        for t in topics {
            let o = t.objectValue ?? [:]
            let sid = String((o["session"]?.stringValue ?? "").prefix(8))
            let title = o["title"]?.stringValue ?? ""
            let live = o["live"]?.boolValue == true ? L("live") : L("asleep")
            let state = o["state"]?.stringValue == "waiting"
                ? L(format: "waiting for a decision: %@", o["note"]?.stringValue ?? "")
                : L("in progress")
            print("\(o["channel"]?.stringValue ?? "")  \(sid) \(title.isEmpty ? "" : "“\(title)” ")(\(live))  \(state)")
        }
    }
}

/// `agco bus queue`: messages of a peer-to-peer team still waiting for a recipient's Mac (send queue).
struct BusQueueCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "queue",
        abstract: L("Messages of a peer-to-peer team waiting for a recipient's Mac to come back online."))
    @Option(name: .long, help: "Bus.") var bus: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("bus.queue", ["bus": .string(defaultBus(bus))])
        if opts.json { printJSON(r); return }
        let items = r["items"]?.arrayValue ?? []
        if items.isEmpty { print(L("Nothing waiting: every message reached its recipients.")); return }
        for i in items {
            let waiting = (i["waiting"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ", ")
            let at = i["created"]?.intValue.map { formatAgo($0) } ?? "?"
            print(L(format: "%@  queued %@, waiting for %@", String((i["id"]?.stringValue ?? "?").prefix(8)), at, waiting))
        }
    }
}

struct BusStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Known buses, connection state."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("bus.status")
        if opts.json { printJSON(st); return }
        let buses = st["buses"]?.arrayValue ?? []
        if buses.isEmpty { print(L(format: "No bus: neither %@/buses nor a local bus (agco bus local --on).", st["team_home"]?.stringValue ?? "~/.agent-bus")) }
        for b in buses {
            let on = b["enabled"]?.boolValue == true
            let status = on ? busStatusLabel(b["status"]?.stringValue ?? "?") : L("inactive")
            print(L(format: "%@%@  %@  %@  identity %@", b["bus"]?.stringValue ?? "?", b["local"]?.boolValue == true ? " (local)" : "", status,
                    b["url"]?.stringValue ?? "", b["identity"]?.stringValue ?? "?")
                  + (on && b["scripts"]?.boolValue == false ? L("  · sending scripts missing") : ""))
            if let det = b["detail"]?.stringValue { print("  \(det)") }
        }
    }
}

struct BusThreadsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "threads", abstract: L("Threads, newest first."),
        discussion: L("""
        From a Claude Code session, only the threads this session takes part in: the others belong to other sessions, \
        which handle them. --all shows every thread of this Mac.
        """))
    @Option(name: .long, help: "Bus.") var bus: String?
    @Flag(name: .long, help: ArgumentHelp(L("Unread threads only."))) var unread = false
    @Flag(name: .long, help: ArgumentHelp(L("Every thread of this Mac, including those other sessions follow."))) var all = false
    @Option(name: .long, help: ArgumentHelp(L("Number of threads."))) var limit = 30
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let me = all ? nil : currentSessionID(db)
        let identities = me == nil ? [:] : busIdentities()
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT bus_id, thread, subject, remote, kind, claimed_by, updated_at, unread, awaiting, last_seq,
                  (SELECT count(*) FROM bus_messages m WHERE m.bus_id=t.bus_id AND m.thread=t.thread) AS n
                FROM bus_threads t WHERE (?1 IS NULL OR bus_id=?1) AND (?2 = 0 OR unread > 0)
                ORDER BY updated_at DESC LIMIT ?3
                """, arguments: [bus.map { defaultBus($0) }, unread ? 1 : 0, me == nil ? limit : 500])
        }
        var items: [JSONValue] = []
        var others = 0, free = 0
        try db.read { db in
            for r in rows {
                let parts = try BusDelivery.participants(db, bus: r["bus_id"], identity: identities[r["bus_id"] as String] ?? "",
                                                         thread: r["thread"])
                if let me, !parts.contains(where: { me.hasPrefix($0) || $0.hasPrefix(me) }) {
                    if parts.isEmpty { free += 1 } else { others += 1 }
                    continue
                }
                guard items.count < limit else { continue }
                items.append(["bus": .string(r["bus_id"]), "thread": .string(r["thread"]), "subject": .string(r["subject"] ?? ""),
                              "remote": .string(r["remote"] ?? ""), "kind": .string(r["kind"] ?? ""),
                              "claimed_by": (r["claimed_by"] as String?).map { .string($0) } ?? .null,
                              "participants": .array(parts.map { .string($0) }),
                              "updated_at": .int(r["updated_at"] ?? 0), "unread": .int(r["unread"] ?? 0),
                              "awaiting": .int(r["awaiting"] ?? 0), "messages": .int(r["n"] ?? 0)])
            }
        }
        if opts.json { printJSON(.array(items)); return }
        if items.isEmpty { print(me == nil ? L("No threads.") : L("No thread for this session.")) }
        for i in items {
            let u = i["unread"]?.intValue ?? 0
            let when = formatAgo(i["updated_at"]?.intValue ?? 0)
            let parts = (i["participants"]?.arrayValue ?? []).compactMap(\.stringValue).map { String($0.prefix(8)) }
            print("\(u > 0 ? "●" : " ") #\(i["thread"]?.stringValue ?? "")  \(i["remote"]?.stringValue ?? "")  \(i["kind"]?.stringValue ?? "")  \(when)  \(i["messages"]?.intValue ?? 0) msg"
                  + (u > 1 ? L(format: ", %lld unread", u) : u == 1 ? L(", 1 unread") : "")
                  + ((i["awaiting"]?.intValue ?? 0) > 0 ? L(", waiting for a reply") : "") + (parts.isEmpty ? "" : "  ↳ " + parts.joined(separator: " + ")))
            print("    \(i["subject"]?.stringValue ?? "")")
        }
        if me != nil, others + free > 0 {
            print(L(format: "\n%lld other thread(s) followed by other sessions, %lld followed by none: agco bus threads --all. Do not handle them from this session: tell the user which session follows them.",
                    others, free))
        }
    }
}

/// This Mac's identity on each active bus (bus → identity), empty when the daemon does not answer: the threads a
/// session wrote in are then recognized by their claim and their deliveries only.
func busIdentities() -> [String: String] {
    guard let r = try? AgtClient().call("bus.status", nil, timeout: 10) else { return [:] }
    var out: [String: String] = [:]
    for b in r["buses"]?.arrayValue ?? [] {
        if let name = b["bus"]?.stringValue, let id = b["identity"]?.stringValue, !id.isEmpty { out[name] = id }
    }
    return out
}

/// Bus connection state sent by the daemon (`connecte`, `injoignable`, `arrete`), in words.
func busStatusLabel(_ status: String) -> String {
    switch status {
    case "connecte": return L("connected")
    case "injoignable": return L("unreachable")
    case "relay_lost": return L("relay lost")
    case "team_not_on_node": return L("team not on the node")
    case "arrete": return L("stopped")
    default: return status
    }
}

/// `action` returned by `bus.go` and `sessions.open` (`focus`, `nouvel_onglet`, `reopened`, `reopen_scheduled`), in words.
func openActionLabel(_ action: String?) -> String {
    switch action {
    case "focus": return L("tab brought to front")
    case "nouvel_onglet": return L("resumed in a new tab")
    case "reopened": return L("no tab showed the session: stopped and resumed in a new tab")
    case "reopen_scheduled": return L("no tab shows the session: it will be stopped at the end of its turn and resumed in a new tab")
    case nil: return L("opened")
    default: return action ?? ""
    }
}

/// Status of an automatic reply (`BusAutoReply.Status`), in words.
func autoReplyStatusLabel(_ status: String) -> String {
    switch status {
    case BusAutoReply.Status.running: return L("in progress")
    case BusAutoReply.Status.draft: return L("draft")
    case BusAutoReply.Status.used: return L("picked up")
    case BusAutoReply.Status.dismissed: return L("dismissed")
    case BusAutoReply.Status.sent: return L("sent")
    case BusAutoReply.Status.failed: return L("failed")
    case BusAutoReply.Status.skipped: return L("skipped")
    default: return status
    }
}

func formatAgo(_ ms: Int64) -> String {
    let d = Date(timeIntervalSince1970: Double(ms) / 1000)
    let f = DateFormatter(); f.locale = Lang.locale; f.setLocalizedDateFormatFromTemplate("ddMMHHmm")
    return f.string(from: d)
}

struct BusShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: L("Messages of a thread, with their NATS sequence."))
    @Argument(help: ArgumentHelp(L("Thread (#xxxxxxxx or xxxxxxxx)."))) var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        let db = openReadOnly()
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT bus_id, stream, seq, sender, recipient, scope, kind, ts, text FROM bus_messages
                WHERE thread=?1 AND (?2 IS NULL OR bus_id=?2) ORDER BY ts, seq
                """, arguments: [t, bus.map { defaultBus($0) }])
        }
        if rows.isEmpty { fail(L(format: "unknown thread #%@", t), code: Exit.notFound) }
        let items: [JSONValue] = rows.map { r in
            ["bus": .string(r["bus_id"]), "stream": .string(r["stream"]), "seq": .int(r["seq"]), "sender": .string(r["sender"] ?? ""),
             "recipient": .string(r["recipient"] ?? ""), "scope": (r["scope"] as String?).map { .string($0) } ?? .null,
             "kind": .string(r["kind"] ?? ""), "ts": .int(r["ts"] ?? 0), "text": .string(r["text"] ?? "")]
        }
        // Read from a session that does not take part in the thread: say whose it is, before the session acts on it.
        if let me = currentSessionID(db), let busID = rows.first?["bus_id"] as String? {
            let identity = busIdentities()[busID] ?? ""
            if let other = try db.read({ try BusDelivery.followedElsewhere($0, bus: busID, identity: identity, thread: t, session: me) }) {
                let title = try db.read { try String.fetchOne($0, sql: "SELECT coalesce(cc_custom_title, cc_ai_title) FROM sessions WHERE id=?", arguments: [other]) }
                let who = title.map { "“\($0)”, \(other.prefix(8))" } ?? String(other.prefix(8))
                let warning = L(format: "[agco] Thread #%@ is followed by session %@, not this one: read it, but do not reply or act on it from here. Tell the user it belongs to that session (agco bus go #%@).",
                                t, who, t)
                if opts.json { FileHandle.standardError.write(Data((warning + "\n").utf8)) } else { print(warning + "\n") }
            }
        }
        if opts.json { printJSON(.array(items)); return }
        for i in items {
            let stream = i["stream"]?.stringValue ?? ""
            let seq = stream.hasSuffix(".log") ? "\(stream):\(i["seq"]?.intValue ?? 0)" : "seq \(i["seq"]?.intValue ?? 0)"
            print("── \(formatAgo(i["ts"]?.intValue ?? 0))  \(i["sender"]?.stringValue ?? "") → \(i["recipient"]?.stringValue ?? "")"
                  + (i["scope"]?.stringValue.map { " [\($0)]" } ?? "") + "  (\(seq))")
            print(i["text"]?.stringValue ?? "")
            print("")
        }
    }
}

/// `agco bus hand <thread> <session>`: the thread goes to that session from now on, with its undelivered messages.
struct BusHandCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hand",
        abstract: L("Give a thread to a session: it follows the thread from now on, with the messages not yet delivered."))
    @Argument(help: ArgumentHelp(L("Thread."))) var thread: String
    @Argument(help: ArgumentHelp(L("Session (ID or prefix)."))) var session: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        let r = daemonCall("bus.hand", ["bus": .string(defaultBus(bus)), "thread": .string(t), "session": .string(session)])
        if opts.json { printJSON(r); return }
        print(L(format: "Thread #%@ given to session %@ (%lld unanswered message(s) put in its queue)", t, r["session"]?.stringValue ?? session,
                Int64(r["moved"]?.intValue ?? 0)))
    }
}

struct BusGoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "go", abstract: L("Open the session attached to the thread and mark it read."))
    @Argument(help: ArgumentHelp(L("Thread."))) var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @Flag(name: .long, help: ArgumentHelp(L("Show the session without opening it."))) var dryRun = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        let b = defaultBus(bus)
        let r = daemonCall(dryRun ? "bus.resolve" : "bus.go", ["bus": .string(b), "thread": .string(t)])
        if opts.json { printJSON(r); return }
        let sid = r["session"]?.stringValue ?? "?"
        print(dryRun ? "Session \(sid)" : L(format: "Session %@: %@", sid, openActionLabel(r["action"]?.stringValue)))
        if let c = r["command"]?.stringValue { print("  \(c)") }
    }
}

/// `agco bus draft <thread>`: the session attached to the thread drafts a reply; nothing is sent.
struct BusDraftCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "draft",
        abstract: L("Have the session attached to the thread draft a reply, without waking it up. Nothing is sent."), aliases: ["brouillon"])
    @Argument(help: ArgumentHelp(L("Thread."))) var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @Option(name: .long, help: ArgumentHelp(L("Session that drafts, instead of the one attached to the thread."))) var session: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        var p: JSONValue = ["bus": .string(defaultBus(bus)), "thread": .string(t)]
        if let session { p = ["bus": .string(defaultBus(bus)), "thread": .string(t), "session": .string(session)] }
        let r = daemonCallLong("bus.draft", p)
        if opts.json { printJSON(r); return }
        print(r["draft"]?.stringValue ?? "")
        let cost = r["cost_usd"]?.doubleValue.map { L(format: "$%.2f at API prices", $0) } ?? L("unknown cost")
        print(L(format: "\n— draft from session %@, %@. Nothing is sent: agco bus send to reply.", String((r["session"]?.stringValue ?? "?").prefix(8)), cost))
    }
}

struct BusSendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send",
        abstract: L("Send a message (or a file) to a team: peer to peer, team space, or the local bus."),
        discussion: L("""
        Without --session, the message is sent on behalf of the Claude Code session the command runs in, otherwise of the session linked to the thread (--thread), otherwise without a session.
        Without --scope, the message takes the first scope the repository declares (.agent-bus-scope): --scope all for everyone.
        --info marks a message that calls for no reply: it is delivered on the next turn, it never wakes a session.
        --to-session names the recipient's session (the 8 characters after # in its label, name@repo#xxxxxxxx): the message opens with "Re #xxxxxxxx", which every version files into that session's thread, and goes to that session on a Mac at 0.5.7 or later.
        A reply in a thread another open session of this Mac follows is refused: it would take the thread from that session. Reply from it (agco bus go), send on its behalf (--session), or take the thread over (--take).
        """))
    @Argument(help: ArgumentHelp(L("Recipient (name, or all)."))) var to: String
    @Argument(help: "Message.") var text: String = ""
    @Option(name: .long, help: "Bus.") var bus: String?
    @Option(name: .long, help: ArgumentHelp(L("Scope (slug, or all; absent: the repository's)."))) var scope: String?
    @Option(name: .long, help: ArgumentHelp(L("Thread to attach to."))) var thread: String?
    @Option(name: .long, help: ArgumentHelp(L("Sending session (ID or prefix)."))) var session: String?
    @Option(name: .long, help: ArgumentHelp(L("File to drop (agent-bus-file.sh put)."))) var file: String?
    @Flag(name: .long, help: ArgumentHelp(L("Calls for no reply: does not wake the recipient."))) var info = false
    @Option(name: .customLong("to-session"), help: ArgumentHelp(L("Recipient's session: the 8 characters after # in its label."))) var toSession: String?
    @Flag(name: .long, help: ArgumentHelp(L("Reply in the thread even though another session follows it: the thread comes to this session."))) var take = false
    @Flag(name: .customLong("new-thread"), help: ArgumentHelp(L("Open a new thread: named by --thread (otherwise an unknown thread is refused), or beside a thread where the recipient waits for your reply (otherwise refused)."))) var newThread = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        var text = self.text
        if let toSession {
            let tag = (toSession.hasPrefix("#") ? String(toSession.dropFirst()) : toSession).lowercased()
            guard tag.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil else {
                fail(L(format: "--to-session expects the 8 characters after # in the session's label, not %@", toSession), code: Exit.error)
            }
            text = "Re #\(tag) " + text
        }
        var p: [String: JSONValue] = ["bus": .string(defaultBus(bus)), "to": .string(to), "text": .string(text),
                                      "cwd": .string(FileManager.default.currentDirectoryPath)]
        if info { p["info"] = .bool(true) }
        if take { p["take"] = .bool(true) }
        if newThread { p["new_thread"] = .bool(true) }
        if let scope { p["scope"] = .string(scope) }
        if let thread { p["thread"] = .string(thread.hasPrefix("#") ? String(thread.dropFirst()) : thread) }
        if let session { p["session"] = .string(session) }
        // From a Claude Code session: that session is the writer, and the thread comes back to it (reply delivery).
        else if let current = currentSessionID(openReadOnly()) { p["current_session"] = .string(current) }
        if let file { p["file"] = .string((file as NSString).expandingTildeInPath) }
        let r = daemonCall("bus.send", .object(p))
        if opts.json { printJSON(r); return }
        print(r["output"]?.stringValue ?? L("sent"))
    }
}

/// Listener for an idle session: launched in the background by the session, it returns as soon as a message
/// is waiting for it (space thread, first reserved message, broadcast, room), which wakes the session up. It plays the
/// role of `agent-bus-listen.sh` for the old bus. The watch (`agco hook rewake`, installed by `agco hook install`) does
/// the same without a task to relaunch: the listener remains for a profile without it, and for the Monitor tool
/// (`--follow`). A stop is never silent: it says why, so that a dead listener does not pass for a quiet channel.
struct BusListenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "listen",
        abstract: L("Wait for messages addressed to this session, print them and return (run it in the background)."),
        discussion: L("""
        Without --follow, the command stops at the first message: the background task that ends wakes the session, which \
        listens again after handling the message. With --follow, each message is one more line (Monitor tool).
        Printed messages are acknowledged: the UserPromptSubmit hook does not deliver them a second time.
        """))
    @Option(name: .long, help: ArgumentHelp(L("Session (ID or prefix; absent: the one the command runs in)."))) var session: String?
    @Option(name: .long, help: ArgumentHelp(L("Seconds between two checks."))) var interval: Double = 3
    @Flag(name: .long, help: ArgumentHelp(L("Keep going after each message."))) var follow = false

    func run() throws {
        guard let sid = session ?? currentSessionID(openReadOnly()) else {
            fail(L("cannot listen: Claude Code session not found (use --session)"), code: Exit.error)
        }
        let cwd = FileManager.default.currentDirectoryPath
        let pause = max(1, interval)
        var failures = 0
        while true {
            do {
                let r = try AgtClient().call("rooms.inbox.take", ["session": .string(sid), "cwd": .string(cwd)])
                failures = 0
                if let out = r["output"]?.stringValue, !out.isEmpty {
                    var text = out
                    if !follow { text += L("\n\n[agco] Listening ended on this message. To continue: agco bus listen, in the background.") }
                    FileHandle.standardOutput.write(Data((text + "\n").utf8))
                    try? FileHandle.standardOutput.synchronize()
                    if let ids = r["ids"] { _ = try? AgtClient().call("rooms.inbox.ack", ["ids": ids]) }
                    if !follow { return }
                }
            } catch AgtClient.Failure.remote(let e) {
                fail(L(format: "listening stopped: %@", e.message), code: e.code == "not_found" ? Exit.notFound : Exit.error)
            } catch {
                // Daemon restarted (update, install): a few attempts before giving up, saying so.
                failures += 1
                if failures >= 20 {
                    fail(L(format: "listening stopped: the daemon no longer responds (%@), this session no longer receives anything", "\(error)"),
                         code: Exit.unreachable)
                }
            }
            Thread.sleep(forTimeInterval: pause)
        }
    }
}

struct BusReadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "read", abstract: L("Mark a thread as read, or the whole bus."))
    @Argument(help: ArgumentHelp(L("Thread (absent: all)."))) var thread: String?
    @Option(name: .long, help: "Bus.") var bus: String?
    func run() throws {
        var p: [String: JSONValue] = ["bus": .string(defaultBus(bus))]
        if let thread { p["thread"] = .string(thread.hasPrefix("#") ? String(thread.dropFirst()) : thread) }
        _ = daemonCall("bus.read", .object(p))
        print(L("marked as read"))
    }
}

struct BusEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable",
        abstract: L("Enable reading a team bus from ~/.agent-bus (ephemeral consumer, never the team's)."))
    @Argument(help: ArgumentHelp(L("Bus name (folder in ~/.agent-bus/buses)."))) var bus: String
    @Flag(name: .long, help: ArgumentHelp(L("Disable."))) var off = false
    func run() throws {
        _ = daemonCall("bus.enable", ["bus": .string(bus), "enabled": .bool(!off)])
        print(off ? L(format: "bus %@: disabled", bus) : L(format: "bus %@: enabled", bus))
    }
}

struct BusLocalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "local", abstract: L("Start or stop the local bus (nats-server on 127.0.0.1)."))
    @Flag(name: .long, help: ArgumentHelp(L("Start."))) var on = false
    @Flag(name: .long, help: ArgumentHelp(L("Stop."))) var off = false
    @Option(name: .long, help: ArgumentHelp(L("Port (default 4250)."))) var port: Int?
    func run() throws {
        guard on != off else { fail(L("--on or --off"), code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["bus": "local", "enabled": .bool(on)]
        if let port { p["port"] = .int(Int64(port)) }
        _ = daemonCall("bus.enable", .object(p))
        print(on ? L("local bus: started") : L("local bus: stopped"))
    }
}

/// `agco bus auto`: automatic replies from a session to messages received on its threads (`BusAutoReply`).
struct BusAutoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "auto",
        abstract: L("Automatic replies: a thread's session answers the requests it receives, without being woken up or running anything."),
        discussion: L(format: """
        Without arguments: configured sessions, today's spending per sender and latest replies.
        Modes: off (default), draft (the reply waits in the Threads view, you send it), direct (on-call session:
        the reply goes out in your name, preceded by “[réponse automatique … non relue]”).
        Safeguards: requests addressed to this machine only, never a reply to an automatic reply,
        at most %lld replies per thread per hour, a cap per sender per day ($%@ by default, at API prices).
        """, BusAutoReply.maxPerThreadPerHour, "\(BusAutoReply.defaultDailyUSD)"))
    @Argument(help: ArgumentHelp(L("Session (ID or prefix)."))) var session: String?
    @Argument(help: ArgumentHelp(L("Mode: off, draft or direct."))) var mode: String?
    @Option(name: [.customLong("cap"), .customLong("plafond")], help: ArgumentHelp(L("Daily cap per sender, in dollars at API prices."), valueName: "cap")) var cap: Double?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if let cap { _ = daemonCall("bus.autoreply.cap", ["usd": .double(cap)]) }
        if let session {
            guard let mode else { throw ValidationError(L("mode expected: off, draft or direct")) }
            let raw = ["off": "off", "brouillon": "draft", "draft": "draft", "direct": "direct"][mode]
            guard let raw else { throw ValidationError(L(format: "unknown mode: %@ (off, draft or direct)", mode)) }
            let r = daemonCall("bus.autoreply.set", ["id": .string(session), "mode": .string(raw)])
            if opts.json { printJSON(r); return }
            let label = ["off": L("replies off"), "draft": L("as drafts"), "direct": L("direct (on-call session)")][raw]!
            print(L(format: "automatic replies from %@: %@", String((r["session"]?.stringValue ?? session).prefix(8)), label))
            return
        }
        let st = daemonCall("bus.autoreply.status")
        if opts.json { printJSON(st); return }
        let modes = st["modes"]?.objectValue ?? [:]
        print(L(format: "cap per sender per day: $%.2f", st["daily_usd"]?.doubleValue ?? BusAutoReply.defaultDailyUSD))
        if modes.isEmpty { print(L("no session replies automatically (agco bus auto <session> draft|direct)")) }
        for (id, m) in modes.sorted(by: { $0.key < $1.key }) {
            print("  \(id.prefix(8))  \(m.stringValue == "direct" ? "direct" : L("draft"))")
        }
        let today = st["today"]?.arrayValue ?? []
        if !today.isEmpty {
            print(L("today:"))
            for t in today {
                print(L(format: "  %@  $%.2f  (%lld replies)", t["sender"]?.stringValue ?? "?", t["usd"]?.doubleValue ?? 0, t["count"]?.intValue ?? 0))
            }
        }
        let recent = st["recent"]?.arrayValue ?? []
        if !recent.isEmpty { print(L("latest:")) }
        for r in recent.prefix(10) {
            let cost = r["cost_usd"]?.doubleValue.map { L(format: "  $%.2f", $0) } ?? ""
            let why = r["failure"]?.stringValue.map { "  · \($0)" } ?? ""
            print("  #\(r["thread"]?.stringValue ?? "?")  \(r["sender"]?.stringValue ?? "?")  \(autoReplyStatusLabel(r["status"]?.stringValue ?? "?"))\(cost)\(why)")
        }
    }
}
