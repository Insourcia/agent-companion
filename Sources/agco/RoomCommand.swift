import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// `agco salle` : discussion entre sessions ouvertes, menée par une session animatrice (même chose que
/// « Ouvrir une salle… » dans l'app).
struct RoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "salle",
        abstract: "Salles : faire discuter plusieurs sessions ouvertes, menées par une session animatrice.",
        subcommands: [RoomOpenCommand.self, RoomListCommand.self, RoomThreadCommand.self, RoomStopCommand.self,
                      RoomInvitesCommand.self, RoomAcceptCommand.self, RoomDeclineCommand.self, RoomPostCommand.self],
        defaultSubcommand: RoomListCommand.self)
}

struct RoomOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ouvrir",
        abstract: "Ouvre une salle : lance l'animatrice dans un nouvel onglet avec la consigne.")
    @Argument(help: "Sessions ouvertes du même profil (identifiants ou préfixes), 2 à \(Rooms.maxParticipants) avec les collègues.") var sessions: [String]
    @Option(name: .long, help: "Collègue de l'espace à inviter (identité sur le bus) ; il choisit sa session en acceptant. Répétable.") var collegue: [String] = []
    @Option(name: .long, help: "Équipe des collègues invités : nom ou identifiant (facultatif s'il n'y en a qu'une qui les compte).") var equipe: String?
    @Option(name: .long, help: "Sujet de la discussion.") var sujet: String
    @Option(name: .long, help: "Tours au plus (\(Rooms.roundsRange.lowerBound)-\(Rooms.roundsRange.upperBound)), ou 0 pour ne pas limiter.") var tours = 3
    @Option(name: .long, help: "Budget de la salle en dollars au tarif API, participantes comprises : alerte à 80 %, arrêt au budget. Par défaut, environ 0,50 $ par session au premier tour puis 0,25 $ par tour.") var budget: Double?
    @Flag(name: .customLong("sans-budget"), help: "Pas de plafond de dépense : la salle tourne jusqu'à la synthèse ou jusqu'à « agco salle arreter ».") var sansBudget = false
    @Option(name: .long, help: "Dossier où s'ouvre l'animatrice : elle charge ses consignes (CLAUDE.md, skills). Par défaut, celui de la première session.") var dossier: String?
    @Flag(name: .long, help: "Afficher la consigne sans rien lancer.") var apercu = false
    @Flag(name: .long, help: "Réveiller d’abord les sessions endormies ou arrêtées (reprises dans un nouvel onglet) ; sans cette option, l’animatrice les interroge par agco demander, sans les réveiller.") var reveiller = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var o: [String: JSONValue] = ["ids": .array(sessions.map { .string($0) }), "subject": .string(sujet), "rounds": .int(Int64(tours)),
                                      "max_usd": sansBudget ? .null : .double(budget ?? Rooms.suggestedBudget(participants: sessions.count + collegue.count, rounds: max(tours, 1))),
                                      "local_ok": true]
        // Chemin relatif : résolu ici, le démon n'a pas le dossier courant de ce terminal.
        if let dossier { o["cwd"] = .string(URL(fileURLWithPath: (dossier as NSString).expandingTildeInPath).standardizedFileURL.path) }
        if !collegue.isEmpty {
            let teams = daemonCall("salles.collegues", nil).arrayValue ?? []
            o["collegues"] = .array(collegue.map { a in
                let mine = teams.filter { ($0["membres"]?.arrayValue ?? []).contains { $0.stringValue == a } }
                return ["bus": .string(envoiBus(equipe, teams: equipe == nil && !mine.isEmpty ? mine : teams)), "a": .string(a)]
            })
        }
        let p = JSONValue.object(o)
        if reveiller { try wakeAndWait(p) }
        if apercu {
            let r = daemonCall("rooms.draft", p)
            if opts.json { printJSON(r); return }
            print(r["prompt"]?.stringValue ?? "")
            return
        }
        let r = daemonCall("rooms.open", p)
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        let animator = r["room"]?["animatorSessionID"]?.stringValue ?? "?"
        print("salle ouverte : animatrice \(animator.prefix(8)) dans un nouvel onglet. Fil : agco salle fil \(animator.prefix(8))")
        if !collegue.isEmpty { print("invitation envoyée à \(collegue.joined(separator: ", ")) : sa session répondra une fois l'invitation acceptée") }
        for f in r["invitations_echouees"]?.arrayValue ?? [] { print("invitation non envoyée : \(f.stringValue ?? "")") }
    }
}

/// Réveille les participantes qui ne tournent pas, puis attend qu'elles soient ouvertes (une minute au plus).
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
    throw ValidationError("les sessions réveillées ne sont pas ouvertes au bout d'une minute")
}

struct RoomListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "liste", abstract: "Salles ouvertes depuis l'app ou le CLI.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.list", nil)
        if opts.json { printJSON(r); return }
        let rooms = r.arrayValue ?? []
        if rooms.isEmpty { print("aucune salle"); return }
        for room in rooms {
            let names = (room["participants"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            let stop = room["stopReason"]?.stringValue.map { "  ·  arrêtée (\($0))" } ?? ""
            print("\(room["animatorSessionID"]?.stringValue?.prefix(8) ?? "?")  \(room["subject"]?.stringValue ?? "")  ·  \(names.joined(separator: ", "))\(stop)")
        }
    }
}

/// Salle désignée par un préfixe de son identifiant ou de celui de l'animatrice.
func resolveRoom(_ prefix: String) throws -> String {
    let hits = (daemonCall("rooms.list", nil).arrayValue ?? []).filter {
        ($0["animatorSessionID"]?.stringValue ?? "").hasPrefix(prefix) || ($0["id"]?.stringValue ?? "").hasPrefix(prefix)
    }
    guard hits.count == 1, let id = hits[0]["id"]?.stringValue else {
        throw ValidationError(hits.isEmpty ? "salle \(prefix) inconnue" : "préfixe \(prefix) ambigu")
    }
    return id
}

struct RoomStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "arreter",
        abstract: "Arrête une salle : endort l'animatrice (l'onglet se reprend, le fil reste lisible).")
    @Argument(help: "Salle : identifiant de l'animatrice ou de la salle (préfixe accepté).") var salle: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.stop", ["id": .string(try resolveRoom(salle)), "local_ok": true])
        if opts.json { printJSON(r); return }
        print("salle arrêtée")
    }
}

struct RoomThreadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "fil", abstract: "Fil d'une salle, relu dans le transcript de l'animatrice.")
    @Argument(help: "Salle : identifiant de l'animatrice ou de la salle (préfixe accepté).") var salle: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("rooms.thread", ["id": .string(try resolveRoom(salle))])
        if opts.json { printJSON(r); return }
        if let total = r["cost_usd"]?["total"]?.doubleValue {
            let max = r["room"]?["maxUSD"]?.doubleValue
            print(String(format: "coût : %.2f $", total) + (max.map { String(format: " sur %.2f $", $0) } ?? "") + " au tarif API\n")
        }
        for m in r["messages"]?.arrayValue ?? [] {
            let kind = m["kind"]?.stringValue ?? ""
            let head: String
            switch kind {
            case "envoi": head = "animatrice → \(m["to"]?.stringValue ?? "?")"
            case "reception": head = "\(m["from"]?.stringValue ?? "?") → animatrice"
            case "consigne": head = "consigne"
            case "utilisateur": head = "toi"
            default: head = "animatrice"
            }
            print("── \(head)")
            print((m["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            print()
        }
    }
}

/// `agco salle invitations` : salles de collègues où ce Mac est invité.
struct RoomInvitesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "invitations", abstract: "Invitations reçues dans des salles de collègues.")
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("salles.invitations", nil)
        if opts.json { printJSON(r); return }
        let list = r.arrayValue ?? []
        if list.isEmpty { print("aucune invitation"); return }
        for g in list {
            let statut = g["statut"]?.stringValue.flatMap(RoomRemote.Status.init(rawValue:)).map(RoomRemote.label) ?? "?"
            var line = "\(g["id"]?.stringValue ?? "?")  « \(g["sujet"]?.stringValue ?? "") » de \(g["de"]?.stringValue ?? "?")  ·  \(statut)"
            if let t = g["session_titre"]?.stringValue { line += "  ·  session « \(t) »" }
            if let m = g["plafond_usd"]?.doubleValue {
                line += String(format: "  ·  %.2f $ sur %.2f $, %lld question(s)", g["depense_usd"]?.doubleValue ?? 0, m, g["questions"]?.intValue ?? 0)
            }
            print(line)
        }
    }
}

/// Invitation désignée par un préfixe de son identifiant.
func resolveInvitation(_ prefix: String) throws -> String {
    let hits = (daemonCall("salles.invitations", nil).arrayValue ?? []).compactMap { $0["id"]?.stringValue }.filter { $0.hasPrefix(prefix) }
    guard hits.count == 1 else { throw ValidationError(hits.isEmpty ? "invitation \(prefix) inconnue" : "préfixe \(prefix) ambigu") }
    return hits[0]
}

struct RoomAcceptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accepter",
        abstract: "Accepte une invitation : la session choisie répondra aux questions de la salle, sans outils, sous ton compte.")
    @Argument(help: "Invitation (identifiant ou préfixe, voir agco salle invitations).") var invitation: String
    @Option(name: .long, help: "Session qui répondra (identifiant ou préfixe).") var session: String
    @Option(name: .long, help: "Plafond en dollars au tarif API pour toute la salle (\(RoomRemote.guestBudgetRange.lowerBound) à \(RoomRemote.guestBudgetRange.upperBound)).") var plafond = RoomRemote.defaultGuestBudget
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("salles.accepter", ["id": .string(try resolveInvitation(invitation)), "session": .string(session), "plafond_usd": .double(plafond)])
        if opts.json { printJSON(r); return }
        print("invitation acceptée : « \(r["session_titre"]?.stringValue ?? session) » répondra dans « \(r["sujet"]?.stringValue ?? "") »")
    }
}

struct RoomDeclineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "decliner",
        abstract: "Refuse une invitation, ou retire ta session d'une salle déjà acceptée.")
    @Argument(help: "Invitation (identifiant ou préfixe).") var invitation: String
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("salles.decliner", ["id": .string(try resolveInvitation(invitation))])
        if opts.json { printJSON(r); return }
        print(r["statut"]?.stringValue == "retiree" ? "session retirée de la salle" : "invitation refusée")
    }
}
