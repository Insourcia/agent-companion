import AgtCore
import ArgumentParser
import Foundation
import GRDB

struct BusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "bus",
        abstract: "Fils du bus inter-sessions : lire, aller à la session, envoyer par les scripts d'équipe.",
        discussion: """
        Les bus d'équipe viennent de ~/.agent-bus/buses/*/config et ne sont lus qu'une fois activés (agco bus enable <bus>).
        Le bus local tourne sur 127.0.0.1 (agco bus local --on). L'envoi passe par agent-bus-say.sh ; son refus est affiché tel quel.
        """,
        subcommands: [BusStatusCommand.self, BusThreadsCommand.self, BusShowCommand.self, BusGoCommand.self, BusDraftCommand.self,
                      BusSendCommand.self, BusListenCommand.self, BusReadCommand.self, BusEnableCommand.self, BusLocalCommand.self, BusAutoCommand.self,
                      BusSwitchCommand.self, BusWhereCommand.self])
}

/// Bus par défaut : le seul actif, sinon celui donné par --bus.
func defaultBus(_ given: String?) -> String {
    if let given { return given }
    let st = daemonCall("bus.status")
    let active = (st["buses"]?.arrayValue ?? []).filter { $0["enabled"]?.boolValue == true }.compactMap { $0["bus"]?.stringValue }
    if active.count == 1 { return active[0] }
    if active.isEmpty { fail("aucun bus actif : agco bus enable <bus> ou agco bus local --on", code: Exit.error) }
    fail("plusieurs bus actifs (\(active.joined(separator: ", "))) : préciser --bus", code: ExitCode.validationFailure.rawValue)
}

struct BusStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Bus connus, état de la connexion.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("bus.status")
        if opts.json { printJSON(st); return }
        let buses = st["buses"]?.arrayValue ?? []
        if buses.isEmpty { print("Aucun bus : ni \(st["team_home"]?.stringValue ?? "~/.agent-bus")/buses, ni bus local (agco bus local --on).") }
        for b in buses {
            let on = b["enabled"]?.boolValue == true
            let status = on ? (b["status"]?.stringValue ?? "?") : "inactif"
            print("\(b["bus"]?.stringValue ?? "?")\(b["local"]?.boolValue == true ? " (local)" : "")  \(status)  \(b["url"]?.stringValue ?? "")  identité \(b["identity"]?.stringValue ?? "?")"
                  + (b["scripts"]?.boolValue == false ? "  · scripts d'envoi absents" : ""))
            if let det = b["detail"]?.stringValue { print("  \(det)") }
        }
    }
}

struct BusThreadsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "threads", abstract: "Fils, du plus récent au plus ancien.")
    @Option(name: .long, help: "Bus.") var bus: String?
    @Flag(name: .long, help: "Seulement les fils non lus.") var unread = false
    @Option(name: .long, help: "Nombre de fils.") var limit = 30
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT bus_id, thread, subject, remote, kind, claimed_by, updated_at, unread, last_seq,
                  (SELECT count(*) FROM bus_messages m WHERE m.bus_id=t.bus_id AND m.thread=t.thread) AS n
                FROM bus_threads t WHERE (?1 IS NULL OR bus_id=?1) AND (?2 = 0 OR unread > 0)
                ORDER BY updated_at DESC LIMIT ?3
                """, arguments: [bus, unread ? 1 : 0, limit])
        }
        let items: [JSONValue] = rows.map { r in
            ["bus": .string(r["bus_id"]), "thread": .string(r["thread"]), "subject": .string(r["subject"] ?? ""),
             "remote": .string(r["remote"] ?? ""), "kind": .string(r["kind"] ?? ""), "claimed_by": (r["claimed_by"] as String?).map { .string($0) } ?? .null,
             "updated_at": .int(r["updated_at"] ?? 0), "unread": .int(r["unread"] ?? 0), "messages": .int(r["n"] ?? 0)]
        }
        if opts.json { printJSON(.array(items)); return }
        if items.isEmpty { print("Aucun fil."); return }
        for i in items {
            let u = i["unread"]?.intValue ?? 0
            let when = formatAgo(i["updated_at"]?.intValue ?? 0)
            print("\(u > 0 ? "●" : " ") #\(i["thread"]?.stringValue ?? "")  \(i["remote"]?.stringValue ?? "")  \(i["kind"]?.stringValue ?? "")  \(when)  \(i["messages"]?.intValue ?? 0) msg"
                  + (u > 0 ? ", \(u) non lu\(u > 1 ? "s" : "")" : "") + (i["claimed_by"]?.stringValue.map { "  ↳ \($0.prefix(8))" } ?? ""))
            print("    \(i["subject"]?.stringValue ?? "")")
        }
    }
}

func formatAgo(_ ms: Int64) -> String {
    let d = Date(timeIntervalSince1970: Double(ms) / 1000)
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.dateFormat = "dd/MM HH:mm"
    return f.string(from: d)
}

struct BusShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Messages d'un fil, avec leur séquence NATS.")
    @Argument(help: "Fil (#xxxxxxxx ou xxxxxxxx).") var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        let db = openReadOnly()
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT bus_id, stream, seq, sender, recipient, scope, kind, ts, text FROM bus_messages
                WHERE thread=?1 AND (?2 IS NULL OR bus_id=?2) ORDER BY ts, seq
                """, arguments: [t, bus])
        }
        if rows.isEmpty { fail("fil #\(t) inconnu", code: Exit.notFound) }
        let items: [JSONValue] = rows.map { r in
            ["bus": .string(r["bus_id"]), "stream": .string(r["stream"]), "seq": .int(r["seq"]), "sender": .string(r["sender"] ?? ""),
             "recipient": .string(r["recipient"] ?? ""), "scope": (r["scope"] as String?).map { .string($0) } ?? .null,
             "kind": .string(r["kind"] ?? ""), "ts": .int(r["ts"] ?? 0), "text": .string(r["text"] ?? "")]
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

struct BusGoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "go", abstract: "Ouvre la session rattachée au fil et le marque lu.")
    @Argument(help: "Fil.") var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @Flag(name: .long, help: "Afficher la session sans l'ouvrir.") var dryRun = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        let b = defaultBus(bus)
        let r = daemonCall(dryRun ? "bus.resolve" : "bus.go", ["bus": .string(b), "thread": .string(t)])
        if opts.json { printJSON(r); return }
        print("Session \(r["session"]?.stringValue ?? "?")" + (dryRun ? "" : " : \(r["action"]?.stringValue ?? "ouverte")"))
        if let c = r["command"]?.stringValue { print("  \(c)") }
    }
}

/// `agco bus brouillon <fil>` : la session rattachée au fil rédige une réponse ; rien n'est envoyé.
struct BusDraftCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "brouillon",
        abstract: "Fait rédiger une réponse au fil par la session qui y est rattachée, sans la réveiller. Rien n'est envoyé.")
    @Argument(help: "Fil.") var thread: String
    @Option(name: .long, help: "Bus.") var bus: String?
    @Option(name: .long, help: "Session qui rédige, à la place de celle rattachée au fil.") var session: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let t = thread.hasPrefix("#") ? String(thread.dropFirst()) : thread
        var p: JSONValue = ["bus": .string(defaultBus(bus)), "thread": .string(t)]
        if let session { p = ["bus": .string(defaultBus(bus)), "thread": .string(t), "session": .string(session)] }
        let r = daemonCallLong("bus.draft", p)
        if opts.json { printJSON(r); return }
        print(r["draft"]?.stringValue ?? "")
        let cost = r["cost_usd"]?.doubleValue.map { String(format: "%.2f $ au tarif API", $0) } ?? "coût inconnu"
        print("\n— brouillon de la session \((r["session"]?.stringValue ?? "?").prefix(8)), \(cost). Rien n'est envoyé : agco bus send pour répondre.")
    }
}

struct BusSendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send",
        abstract: "Envoie un message (ou un fichier) par agent-bus-say.sh / agent-bus-file.sh.",
        discussion: """
        Sans --session, l'envoi part au nom de la session Claude Code où la commande tourne, sinon de la session liée au fil (--thread), sinon sans session.
        Sans --scope, le message prend le premier périmètre que déclare le dépôt (.agent-bus-scope) : --scope all pour tout le monde.
        --info marque un message qui n'appelle aucune réponse : il est remis au tour suivant, il ne réveille jamais une session.
        """)
    @Argument(help: "Destinataire (nom, ou all).") var to: String
    @Argument(help: "Message.") var text: String = ""
    @Option(name: .long, help: "Bus.") var bus: String?
    @Option(name: .long, help: "Périmètre (slug, ou all ; absent : celui du dépôt).") var scope: String?
    @Option(name: .long, help: "Fil à rattacher.") var thread: String?
    @Option(name: .long, help: "Session émettrice (identifiant ou préfixe).") var session: String?
    @Option(name: .long, help: "Fichier à déposer (agent-bus-file.sh put).") var file: String?
    @Flag(name: .long, help: "N'appelle aucune réponse : ne réveille pas le destinataire.") var info = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        var p: [String: JSONValue] = ["bus": .string(defaultBus(bus)), "to": .string(to), "text": .string(text),
                                      "cwd": .string(FileManager.default.currentDirectoryPath)]
        if info { p["info"] = .bool(true) }
        if let scope { p["scope"] = .string(scope) }
        if let thread { p["thread"] = .string(thread.hasPrefix("#") ? String(thread.dropFirst()) : thread) }
        if let session { p["session"] = .string(session) }
        // Depuis une session Claude Code : c'est elle qui écrit, et le fil lui revient (remise des réponses).
        else if let current = currentSessionID(openReadOnly()) { p["current_session"] = .string(current) }
        if let file { p["file"] = .string((file as NSString).expandingTildeInPath) }
        let r = daemonCall("bus.send", .object(p))
        if opts.json { printJSON(r); return }
        print(r["output"]?.stringValue ?? "envoyé")
    }
}

/// Écoute d'une session inactive : lancée en tâche de fond par la session, elle rend la main dès qu'un message
/// l'attend (fil de l'espace, premier message réservé, diffusion, salle), ce qui réveille la session. C'est le
/// rôle d'`agent-bus-listen.sh` pour l'ancien bus. La veille (`agco hook rewake`, posée par `agco hook install`) fait
/// la même chose sans tâche à relancer : l'écoute reste pour un profil sans elle, et pour l'outil Monitor
/// (`--follow`). Un arrêt n'est jamais muet : il dit pourquoi, pour qu'une écoute morte ne passe pas pour un canal calme.
struct BusListenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "listen",
        abstract: "Attend les messages adressés à cette session, les affiche et rend la main (à lancer en tâche de fond).",
        discussion: """
        Sans --follow, la commande s'arrête au premier message : la tâche de fond qui se termine réveille la session, qui \
        relance l'écoute après avoir traité le message. Avec --follow, chaque message est une ligne de plus (outil Monitor).
        Les messages affichés sont accusés : le hook UserPromptSubmit ne les remet pas une seconde fois.
        """)
    @Option(name: .long, help: "Session (identifiant ou préfixe ; absent : celle où la commande tourne).") var session: String?
    @Option(name: .long, help: "Secondes entre deux relevés.") var interval: Double = 3
    @Flag(name: .long, help: "Continuer après chaque message.") var follow = false

    func run() throws {
        guard let sid = session ?? currentSessionID(openReadOnly()) else {
            fail("écoute impossible : session Claude Code introuvable (préciser --session)", code: Exit.error)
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
                    if !follow { text += "\n\n[agco] Écoute terminée sur ce message. Pour la suite : agco bus listen, en tâche de fond." }
                    FileHandle.standardOutput.write(Data((text + "\n").utf8))
                    try? FileHandle.standardOutput.synchronize()
                    if let ids = r["ids"] { _ = try? AgtClient().call("rooms.inbox.ack", ["ids": ids]) }
                    if !follow { return }
                }
            } catch AgtClient.Failure.remote(let e) {
                fail("arrêt de l'écoute : \(e.message)", code: e.code == "introuvable" ? Exit.notFound : Exit.error)
            } catch {
                // Démon redémarré (mise à jour, installation) : quelques essais avant d'abandonner, en le disant.
                failures += 1
                if failures >= 20 {
                    fail("arrêt de l'écoute : le démon ne répond plus (\(error)), cette session ne reçoit plus rien",
                         code: Exit.unreachable)
                }
            }
            Thread.sleep(forTimeInterval: pause)
        }
    }
}

struct BusReadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "read", abstract: "Marque lu un fil, ou tout le bus.")
    @Argument(help: "Fil (absent : tous).") var thread: String?
    @Option(name: .long, help: "Bus.") var bus: String?
    func run() throws {
        var p: [String: JSONValue] = ["bus": .string(defaultBus(bus))]
        if let thread { p["thread"] = .string(thread.hasPrefix("#") ? String(thread.dropFirst()) : thread) }
        _ = daemonCall("bus.read", .object(p))
        print("lu")
    }
}

struct BusEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable",
        abstract: "Active la lecture d'un bus d'équipe de ~/.agent-bus (consommateur éphémère, jamais celui de l'équipe).")
    @Argument(help: "Nom du bus (dossier de ~/.agent-bus/buses).") var bus: String
    @Flag(name: .long, help: "Désactiver.") var off = false
    func run() throws {
        _ = daemonCall("bus.enable", ["bus": .string(bus), "enabled": .bool(!off)])
        print("bus \(bus) : \(off ? "désactivé" : "activé")")
    }
}

struct BusLocalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "local", abstract: "Lance ou arrête le bus local (nats-server sur 127.0.0.1).")
    @Flag(name: .long, help: "Lancer.") var on = false
    @Flag(name: .long, help: "Arrêter.") var off = false
    @Option(name: .long, help: "Port (défaut 4250).") var port: Int?
    func run() throws {
        guard on != off else { fail("--on ou --off", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["bus": "local", "enabled": .bool(on)]
        if let port { p["port"] = .int(Int64(port)) }
        _ = daemonCall("bus.enable", .object(p))
        print("bus local : \(on ? "lancé" : "arrêté")")
    }
}

/// `agco bus auto` : réponses automatiques d'une session aux messages reçus sur ses fils (`BusAutoReply`).
struct BusAutoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "auto",
        abstract: "Réponses automatiques : la session d'un fil répond aux demandes reçues, sans être réveillée ni rien exécuter.",
        discussion: """
        Sans argument : sessions réglées, dépense du jour par expéditeur et dernières réponses.
        Modes : off (par défaut), brouillon (la réponse attend dans la vue Fils, tu l'envoies), direct (session de garde :
        la réponse part en ton nom, précédée de « [réponse automatique … non relue] »).
        Garde-fous : demandes adressées à ce poste seulement, jamais de réponse à une réponse automatique,
        \(BusAutoReply.maxPerThreadPerHour) réponses par fil et par heure au plus, plafond par expéditeur et par jour (\(BusAutoReply.defaultDailyUSD) $ par défaut, au tarif API).
        """)
    @Argument(help: "Session (identifiant ou préfixe).") var session: String?
    @Argument(help: "Mode : off, brouillon ou direct.") var mode: String?
    @Option(name: .long, help: "Plafond du jour par expéditeur, en dollars au tarif API.") var plafond: Double?
    @OptionGroup var opts: JSONOption

    func run() throws {
        if let plafond { _ = daemonCall("bus.autoreply.cap", ["usd": .double(plafond)]) }
        if let session {
            guard let mode else { throw ValidationError("mode attendu : off, brouillon ou direct") }
            let raw = ["off": "off", "brouillon": "draft", "draft": "draft", "direct": "direct"][mode]
            guard let raw else { throw ValidationError("mode inconnu : \(mode) (off, brouillon ou direct)") }
            let r = daemonCall("bus.autoreply.set", ["id": .string(session), "mode": .string(raw)])
            if opts.json { printJSON(r); return }
            let label = ["off": "désactivées", "draft": "en brouillon", "direct": "directes (session de garde)"][raw]!
            print("réponses automatiques de \((r["session"]?.stringValue ?? session).prefix(8)) : \(label)")
            return
        }
        let st = daemonCall("bus.autoreply.status")
        if opts.json { printJSON(st); return }
        let modes = st["modes"]?.objectValue ?? [:]
        print(String(format: "plafond par expéditeur et par jour : %.2f $", st["daily_usd"]?.doubleValue ?? BusAutoReply.defaultDailyUSD))
        if modes.isEmpty { print("aucune session ne répond automatiquement (agco bus auto <session> brouillon|direct)") }
        for (id, m) in modes.sorted(by: { $0.key < $1.key }) {
            print("  \(id.prefix(8))  \(m.stringValue == "direct" ? "direct" : "brouillon")")
        }
        let today = st["today"]?.arrayValue ?? []
        if !today.isEmpty {
            print("aujourd'hui :")
            for t in today {
                print(String(format: "  %@  %.2f $  (%lld réponse(s))", t["sender"]?.stringValue ?? "?", t["usd"]?.doubleValue ?? 0, t["count"]?.intValue ?? 0))
            }
        }
        let recent = st["recent"]?.arrayValue ?? []
        if !recent.isEmpty { print("dernières :") }
        for r in recent.prefix(10) {
            let cost = r["cost_usd"]?.doubleValue.map { String(format: "  %.2f $", $0) } ?? ""
            let why = r["failure"]?.stringValue.map { "  · \($0)" } ?? ""
            print("  #\(r["thread"]?.stringValue ?? "?")  \(r["sender"]?.stringValue ?? "?")  \(r["status"]?.stringValue ?? "?")\(cost)\(why)")
        }
    }
}
