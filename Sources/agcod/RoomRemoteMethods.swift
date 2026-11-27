import AgtBus
import AgtCore
import Foundation
import GRDB

/// Salles entre collègues (`RoomRemote`) côté démon. Hôte : invitations à l'ouverture, questions de l'animatrice
/// (`rooms.ask.remote`, appelée par `agco demander @<collègue>`), fermeture. Invité : invitations reçues,
/// accord, refus ou retrait (`salles.*`), réponse aux questions par une copie de la session choisie.
extension Services {
    /// Questions en attente de réponse (hôte), par identifiant de question.
    final class RoomRelay: @unchecked Sendable {
        final class Waiter: @unchecked Sendable {
            let sem = DispatchSemaphore(value: 0)
            var parts: [Int: String] = [:]
            var total: Int?
            var error: String?
            var done = false
        }
        private let lock = NSLock()
        private var waiters: [String: (invite: String, from: String, w: Waiter)] = [:]

        func register(_ req: String, invite: String, from: String) -> Waiter {
            let w = Waiter()
            lock.withLock { waiters[req] = (invite, from, w) }
            return w
        }

        func remove(_ req: String) { lock.withLock { waiters[req] = nil } }

        /// Morceau de réponse ou erreur : accepté seulement de l'invité attendu, pour la bonne invitation.
        func deliver(_ m: RoomRemote.Marker, body: String, from sender: String) {
            guard let req = m.request else { return }
            let w: Waiter? = lock.withLock {
                guard let e = waiters[req], e.invite == m.invite, e.from == sender, !e.w.done else { return nil }
                if m.verb == .erreur {
                    e.w.error = body
                } else {
                    e.w.parts[m.part ?? 1] = body
                    e.w.total = m.parts ?? 1
                    guard e.w.parts.count >= (e.w.total ?? 1) else { return nil }
                }
                e.w.done = true
                return e.w
            }
            w?.sem.signal()
        }
    }

    nonisolated(unsafe) static let roomRelay = RoomRelay()
    /// Une question à la fois côté invité : deux salles ne lancent pas deux copies en même temps.
    static let roomGuestQueue = DispatchQueue(label: "agcod.salles.invite", qos: .utility)
    /// Délai d'attente d'une réponse : celui d'une question posée à une session (`sessions.ask`).
    static let roomAnswerTimeout: TimeInterval = 600

    // MARK: Hôte

    static func colleagues(_ p: JSONValue?) -> [RoomRemote.Colleague] {
        (p?["collegues"]?.arrayValue ?? []).compactMap { v in
            guard let bus = v["bus"]?.stringValue, let a = v["a"]?.stringValue, !bus.isEmpty, !a.isEmpty else { return nil }
            return RoomRemote.Colleague(bus: bus, handle: a)
        }
    }

    /// Chaque collègue invité doit être membre d'une équipe de l'espace joignable, et pas soi.
    static func checkColleagues(_ list: [RoomRemote.Colleague]) throws {
        guard !list.isEmpty else { return }
        guard let svc = bus else { throw AgtError.refused("module bus indisponible") }
        for col in list {
            let c = try svc.config(col.bus)
            guard c.espace != nil else { throw AgtError.invalid("\(col.bus) n'est pas une équipe de l'espace") }
            guard let ch = svc.espaceChannel(c), let s = try? ch.snapshot() else { throw AgtError.refused("équipe \(c.label) : registre illisible") }
            let me = s.handle(of: ch.account)
            guard col.handle != me else { throw AgtError.invalid("on n'invite pas l'une de ses propres sessions comme collègue") }
            guard s.handles.values.contains(col.handle) else { throw AgtError.notFound("\(col.handle) n'est pas membre de \(c.label)") }
        }
    }

    /// Invitations d'une salle qu'on vient d'ouvrir. Rend les échecs (salle ouverte quand même).
    static func sendRoomInvitations(_ d: Daemon, _ room: Room) -> [String] {
        var failures: [String] = []
        for p in room.participants {
            guard let r = p.remote else { continue }
            let invite = RoomRemote.Invite(id: RoomRemote.newInvite(), roomID: room.id, bus: r.bus, handle: r.handle, status: .attente,
                                           sessionTitle: nil, createdAt: nowMs(), answeredAt: nil)
            do {
                guard let svc = bus else { throw AgtError.refused("module bus indisponible") }
                let owner = try svc.config(r.bus).identity
                try d.db.write { try RoomRemote.saveInvite($0, invite) }
                _ = try svc.send(bus: r.bus, to: r.handle,
                                 text: RoomRemote.invitationText(subject: room.subject, owner: owner, rounds: room.maxRounds, invite: invite.id),
                                 scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
                AgtLog.shared.info("salle \(room.id.prefix(8)) : invitation \(invite.id) envoyée à \(r.handle) (\(r.bus))")
            } catch {
                _ = try? d.db.write { try $0.execute(sql: "DELETE FROM room_invites WHERE id=?", arguments: [invite.id]) }
                failures.append("\(r.handle) : \(error)")
            }
        }
        if !failures.isEmpty { d.server.notifyChanged(["rooms"]) }
        return failures
    }

    /// Salle arrêtée : les collègues invités sont prévenus.
    static func closeRoomRemote(_ d: Daemon, roomID: String) {
        guard let open = try? d.db.write({ try RoomRemote.closeInvites($0, room: roomID) }), !open.isEmpty,
              let room = try? d.db.read({ try Rooms.find($0, id: roomID) }) else { return }
        for i in open {
            _ = try? bus?.send(bus: i.bus, to: i.handle,
                               text: RoomRemote.format("La salle « \(room.subject) » est fermée.", .init(invite: i.id, verb: .fin)),
                               scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
        }
        d.server.notifyChanged(["rooms"])
    }

    static func inviteJSON(_ i: RoomRemote.Invite) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(i.id), "bus": .string(i.bus), "a": .string(i.handle),
                                      "statut": .string(i.status.rawValue), "le": .int(i.createdAt)]
        if let t = i.sessionTitle { o["session"] = .string(t) }
        return .object(o)
    }

    /// Question de l'animatrice à la session d'un collègue : part sur le bus, et la réponse revient dans la sortie
    /// de `agco demander`.
    static func askRemote(_ d: Daemon, handle: String, question: String, animator: String?, roomRef: String?) throws -> JSONValue {
        let rooms = try d.db.read { try Rooms.list($0) }
        let room: Room?
        if let roomRef, !roomRef.isEmpty {
            room = rooms.first { $0.id.hasPrefix(roomRef) || $0.animatorSessionID.hasPrefix(roomRef) }
        } else if let animator {
            room = rooms.first { $0.animatorSessionID == animator }
        } else {
            room = nil
        }
        guard let room else {
            throw AgtError.invalid("salle introuvable : la commande se lance depuis l'animatrice d'une salle, ou avec --salle")
        }
        guard room.stoppedAt == nil else { throw AgtError.refused("salle arrêtée") }
        guard let p = room.participants.first(where: { $0.remote?.handle == handle }), let r = p.remote else {
            throw AgtError.notFound("@\(handle) n'est pas invité dans cette salle")
        }
        guard let invite = try d.db.read({ try RoomRemote.invites($0, room: room.id) }).first(where: { $0.handle == handle }) else {
            throw AgtError.refused("invitation de \(handle) non envoyée (voir la salle dans l'app)")
        }
        switch invite.status {
        case .attente: throw AgtError.refused("\(handle) n'a pas encore accepté l'invitation : réessaie au tour suivant, ou continue sans cette session")
        case .refusee: throw AgtError.refused("\(handle) a décliné l'invitation : poursuis sans cette session")
        case .retiree: throw AgtError.refused("\(handle) a retiré sa session de la salle : poursuis sans elle")
        case .close: throw AgtError.refused("salle fermée")
        case .acceptee: break
        }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw AgtError.invalid("message vide") }
        guard q.count <= RoomRemote.maxBody else {
            throw AgtError.invalid("message de \(q.count) caractères : \(RoomRemote.maxBody) au plus pour la session d'un collègue, raccourcis-le")
        }
        guard let svc = bus else { throw AgtError.refused("module bus indisponible") }
        let req = RoomRemote.newRequest()
        let w = roomRelay.register(req, invite: invite.id, from: handle)
        defer { roomRelay.remove(req) }
        let started = Date()
        _ = try svc.send(bus: r.bus, to: handle, text: RoomRemote.format(q, .init(invite: invite.id, verb: .question, request: req)),
                         scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
        guard w.sem.wait(timeout: .now() + roomAnswerTimeout) == .success else {
            throw AgtError.refused("pas de réponse de \(handle) au bout de \(Int(roomAnswerTimeout / 60)) minutes (Mac éteint ou hors ligne) : poursuis sans cette session")
        }
        if let e = w.error { throw AgtError.refused("\(handle) : \(e)") }
        let text = (1...(w.total ?? 1)).compactMap { w.parts[$0] }.joined(separator: "\n\n")
        return ["answer": .string(text), "a": .string(handle), "seconds": .double(Date().timeIntervalSince(started))]
    }

    // MARK: Invité

    static func guestJSON(_ d: Daemon, _ g: RoomRemote.Guest) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(g.id), "bus": .string(g.bus), "de": .string(g.owner), "sujet": .string(g.subject),
                                      "statut": .string(g.status.rawValue), "depense_usd": .double(g.spentUSD),
                                      "questions": .int(Int64(g.questions)), "le": .int(g.createdAt)]
        if let s = g.sessionID {
            o["session"] = .string(s)
            if let t = try? d.db.read({ try String.fetchOne($0, sql: "SELECT coalesce(title, id) FROM sessions WHERE id=?", arguments: [s]) }) {
                o["session_titre"] = .string(t)
            }
        }
        if let m = g.maxUSD { o["plafond_usd"] = .double(m) }
        if let t = g.lastQuestionAt { o["derniere_question"] = .int(t) }
        if let team = bus.flatMap({ try? $0.config(g.bus) })?.espace?.teamName { o["equipe"] = .string(team) }
        return .object(o)
    }

    static func sessionTitle(_ d: Daemon, _ id: String) -> String {
        (try? d.db.read { try String.fetchOne($0, sql: "SELECT title FROM sessions WHERE id=?", arguments: [id]) }).flatMap { $0 } ?? String(id.prefix(8))
    }

    /// Réponse de l'invité à l'hôte (accord, refus, retrait, réponse, erreur), signée par la session choisie.
    static func sendToOwner(_ d: Daemon, _ g: RoomRemote.Guest, _ text: String) throws {
        guard let svc = bus else { throw AgtError.refused("module bus indisponible") }
        let session = g.sessionID.flatMap { id in (try? lifecycle.target(id)).map { (id, $0.cwd ?? NSHomeDirectory()) } }
        _ = try svc.send(bus: g.bus, to: g.owner, text: text, scope: nil, thread: nil, file: nil, session: session)
    }

    /// Question reçue : la session choisie y répond par une copie (aucun outil, ce compte Claude), secrets masqués.
    static func answerRoomQuestion(_ d: Daemon, _ c: BusConfig, _ m: RoomRemote.Marker, body: String, from sender: String, sentAt: Int64) {
        guard let req = m.request else { return }
        roomGuestQueue.async {
            func reply(_ verb: RoomRemote.Verb, _ text: String, part: Int? = nil, parts: Int? = nil) {
                guard let g = try? d.db.read({ try RoomRemote.guest($0, id: m.invite) }) else { return }
                do {
                    try sendToOwner(d, g, RoomRemote.format(text, .init(invite: m.invite, verb: verb, request: req, part: part, parts: parts)))
                } catch {
                    AgtLog.shared.error("salle \(m.invite) : réponse à \(sender) non envoyée : \(error)")
                }
            }
            let decision = (try? d.db.read { try RoomRemote.decide($0, id: m.invite, bus: c.name, from: sender, sentAt: sentAt) }) ?? .ignore
            switch decision {
            case .ignore: return
            case .refuse(let why): reply(.erreur, why)
            case .answer(let session, let maxUSD):
                guard let g = try? d.db.read({ try RoomRemote.guest($0, id: m.invite) }) else { return }
                do {
                    let r = try askSession(d, id: session, question: RoomRemote.guestPrompt(question: body, subject: g.subject, owner: sender),
                                           maxUSD: maxUSD, scope: "salle:\(m.invite)")
                    let cost = r["cost_usd"]?.doubleValue
                    try d.db.write { try RoomRemote.charge($0, id: m.invite, costUSD: cost) }
                    d.server.notifyChanged(["rooms"])
                    let answer = SecretScan.scan(Outbound.stripTags(r["answer"]?.stringValue ?? "")).text
                    let costLine = cost.map { String(format: "%.2f $ au tarif API", $0) } ?? "coût inconnu"
                    let full = "\(answer)\n\n— \(costLine) (compte de \(c.identity)), \(Int(r["seconds"]?.doubleValue ?? 0)) s"
                    let parts = RoomRemote.parts(full)
                    for (i, part) in parts.enumerated() { reply(.reponse, part, part: i + 1, parts: parts.count) }
                    AgtLog.shared.info("salle \(m.invite) : question de \(sender) servie par \(session.prefix(8)) (\(costLine))")
                } catch {
                    reply(.erreur, "la session n'a pas pu répondre : \(error)")
                }
            }
        }
    }

    // MARK: Réception

    /// Message de salle reçu sur une équipe de l'espace. Rend true s'il en est un (il n'appelle alors ni
    /// notification ordinaire ni réponse automatique).
    static func roomIncoming(_ d: Daemon, _ c: BusConfig, _ thread: String, _ env: BusEnvelope, sentAt: Int64) -> Bool {
        guard c.espace != nil, let (m, body) = RoomRemote.parse(env.text) else { return false }
        let sender = env.senderName
        switch m.verb {
        case .invitation:
            let subject = RoomRemote.subject(ofInvitation: body)
            let new = (try? d.db.write { try RoomRemote.receiveInvitation($0, id: m.invite, bus: c.name, owner: sender, subject: subject) }) ?? false
            if new {
                notify(d, title: "\(sender) t'invite dans une salle", body: "« \(subject) » : à accepter ou refuser dans Salles.", bus: c.name, thread: thread)
                d.server.notifyChanged(["rooms"])
            }
        case .accord, .refus, .retrait:
            let title = lastQuoted(body)
            if let i = try? d.db.write({ try RoomRemote.answer($0, invite: m.invite, bus: c.name, from: sender, verb: m.verb,
                                                              sessionTitle: m.verb == .accord ? title : nil) }) {
                let what = m.verb == .accord ? "a accepté" : m.verb == .refus ? "a décliné" : "a retiré sa session de"
                let subject = (try? d.db.read { try Rooms.find($0, id: i.roomID) })?.subject ?? ""
                notify(d, title: "\(sender) \(what) la salle", body: "« \(subject) »", bus: c.name, thread: thread)
                d.server.notifyChanged(["rooms"])
            }
        case .question:
            answerRoomQuestion(d, c, m, body: body, from: sender, sentAt: sentAt)
        case .reponse, .erreur:
            roomRelay.deliver(m, body: body, from: sender)
        case .fin:
            if (try? d.db.write({ try RoomRemote.closeGuest($0, id: m.invite, from: sender, bus: c.name) })) == true {
                d.server.notifyChanged(["rooms"])
            }
        }
        return true
    }

    /// Dernier passage entre « », s'il y en a.
    static func lastQuoted(_ s: String) -> String? {
        guard let close = s.range(of: " »", options: .backwards),
              let open = s.range(of: "« ", options: .backwards, range: s.startIndex..<close.lowerBound) else { return nil }
        return String(s[open.upperBound..<close.lowerBound])
    }

    static func registerRoomRemoteMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server
        s.register("rooms.ask.remote") { p in
            guard let handle = p?["a"]?.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")), !handle.isEmpty else {
                throw AgtError.invalid("collègue attendu (a)")
            }
            return try askRemote(d, handle: handle, question: p?["question"]?.stringValue ?? "",
                                 animator: p?["animatrice"]?.stringValue, roomRef: p?["salle"]?.stringValue)
        }
        s.register("salles.collegues") { _ in sendTargets(svc) }
        s.register("salles.invitations") { _ in
            .array(try d.db.read { try RoomRemote.guests($0) }.map { guestJSON(d, $0) })
        }
        s.register("salles.accepter") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid("invitation attendue (id)") }
            let session = try d.resolveSession(p?["session"]?.stringValue ?? "")
            _ = try lifecycle.target(session)
            let g = try d.db.write { try RoomRemote.accept($0, id: id, session: session, maxUSD: p?["plafond_usd"]?.doubleValue ?? RoomRemote.defaultGuestBudget) }
            do {
                try sendToOwner(d, g, RoomRemote.format("J'accepte la salle « \(g.subject) » avec ma session « \(sessionTitle(d, session)) ».",
                                                        .init(invite: id, verb: .accord)))
            } catch {
                // L'hôte n'a rien su : l'invitation reste à accepter.
                _ = try? d.db.write { try $0.execute(sql: "UPDATE room_guests SET status='attente', session_id=NULL, max_usd=NULL WHERE id=?", arguments: [id]) }
                throw error
            }
            d.server.notifyChanged(["rooms"])
            return guestJSON(d, g)
        }
        s.register("salles.decliner") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid("invitation attendue (id)") }
            let (g, verb) = try d.db.write { try RoomRemote.decline($0, id: id) }
            let text = verb == .refus ? "Je décline la salle « \(g.subject) »." : "Je retire ma session de la salle « \(g.subject) »."
            do { try sendToOwner(d, g, RoomRemote.format(text, .init(invite: id, verb: verb))) } catch {
                AgtLog.shared.error("salle \(id) : \(verb.rawValue) non transmis à \(g.owner) : \(error)")
            }
            d.server.notifyChanged(["rooms"])
            return guestJSON(d, g)
        }
    }
}
