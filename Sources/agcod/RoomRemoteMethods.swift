import AgtBus
import AgtCore
import Foundation
import GRDB

/// Rooms between teammates (`RoomRemote`) on the daemon side. Host: invitations on opening, the moderator's questions
/// (`rooms.ask.remote`, called by `agco ask @<collègue>`), closing. Guest: received invitations, acceptance,
/// refusal or withdrawal (`rooms.accept`, `rooms.decline`…), answering questions through a copy of the chosen session.
extension Services {
    /// Questions awaiting an answer (host), by question identifier.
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

        /// Answer chunk or error: accepted only from the expected guest, for the right invitation.
        func deliver(_ m: RoomRemote.Marker, body: String, from sender: String) {
            guard let req = m.request else { return }
            let w: Waiter? = lock.withLock {
                guard let e = waiters[req], e.invite == m.invite, e.from == sender, !e.w.done else { return nil }
                if m.verb == .error {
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
    /// One question at a time on the guest side: two rooms do not start two copies at once.
    static let roomGuestQueue = DispatchQueue(label: "agcod.salles.invite", qos: .utility)
    /// Timeout for an answer: the same as for a question asked to a session (`sessions.ask`).
    static let roomAnswerTimeout: TimeInterval = 600

    // MARK: Host

    static func colleagues(_ p: JSONValue?) -> [RoomRemote.Colleague] {
        (p?["colleagues"]?.arrayValue ?? []).compactMap { v in
            guard let bus = v["bus"]?.stringValue, let a = v["to"]?.stringValue, !bus.isEmpty, !a.isEmpty else { return nil }
            return RoomRemote.Colleague(bus: bus, handle: a)
        }
    }

    /// Each invited teammate must be a member of a reachable space team, and not oneself.
    static func checkColleagues(_ list: [RoomRemote.Colleague]) throws {
        guard !list.isEmpty else { return }
        guard let svc = bus else { throw AgtError.refused(L("bus module unavailable")) }
        for col in list {
            let c = try svc.config(col.bus)
            guard c.isTeamChannel else { throw AgtError.invalid(L(format: "%@ is not a space team", col.bus)) }
            guard let ch = svc.teamChannel(c), let s = try? ch.snapshot() else { throw AgtError.refused(L(format: "team %@: unreadable registry", c.label)) }
            let me = s.handle(of: ch.account)
            guard col.handle != me else { throw AgtError.invalid(L("you can't invite one of your own sessions as a colleague")) }
            guard s.handles.values.contains(col.handle) else { throw AgtError.notFound(L(format: "%@ is not a member of %@", col.handle, c.label)) }
        }
    }

    /// Invitations for a room that was just opened. Returns the failures (the room is opened anyway).
    static func sendRoomInvitations(_ d: Daemon, _ room: Room) -> [String] {
        var failures: [String] = []
        for p in room.participants {
            guard let r = p.remote else { continue }
            let invite = RoomRemote.Invite(id: RoomRemote.newInvite(), roomID: room.id, bus: r.bus, handle: r.handle, status: .pending,
                                           sessionTitle: nil, createdAt: nowMs(), answeredAt: nil)
            do {
                guard let svc = bus else { throw AgtError.refused(L("bus module unavailable")) }
                let owner = try svc.config(r.bus).identity
                try d.db.write { try RoomRemote.saveInvite($0, invite) }
                _ = try svc.send(bus: r.bus, to: r.handle,
                                 text: RoomRemote.invitationText(subject: room.subject, owner: owner, rounds: room.maxRounds, invite: invite.id),
                                 scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
                AgtLog.shared.info("salle \(room.id.prefix(8)) : invitation \(invite.id) envoyée à \(r.handle) (\(r.bus))")
            } catch {
                _ = try? d.db.write { try $0.execute(sql: "DELETE FROM room_invites WHERE id=?", arguments: [invite.id]) }
                failures.append(L(format: "%@: %@", r.handle, "\(error)"))
            }
        }
        if !failures.isEmpty { d.server.notifyChanged(["rooms"]) }
        return failures
    }

    /// Room stopped: the invited teammates are notified.
    static func closeRoomRemote(_ d: Daemon, roomID: String) {
        guard let open = try? d.db.write({ try RoomRemote.closeInvites($0, room: roomID) }), !open.isEmpty,
              let room = try? d.db.read({ try Rooms.find($0, id: roomID) }) else { return }
        for i in open {
            _ = try? bus?.send(bus: i.bus, to: i.handle,
                               text: RoomRemote.format("La salle « \(room.subject) » est fermée.", .init(invite: i.id, verb: .end)),
                               scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
        }
        d.server.notifyChanged(["rooms"])
    }

    static func inviteJSON(_ i: RoomRemote.Invite) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(i.id), "bus": .string(i.bus), "to": .string(i.handle),
                                      "status": .string(i.status.rawValue), "at": .int(i.createdAt)]
        if let t = i.sessionTitle { o["session"] = .string(t) }
        return .object(o)
    }

    /// The moderator's question to a teammate's session: sent over the bus, and the answer comes back in the output
    /// of `agco ask`.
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
            throw AgtError.invalid(L("room not found: run the command from a room's host session, or with --room"))
        }
        guard room.stoppedAt == nil else { throw AgtError.refused(L("room stopped")) }
        guard let p = room.participants.first(where: { $0.remote?.handle == handle }), let r = p.remote else {
            throw AgtError.notFound(L(format: "@%@ is not invited to this room", handle))
        }
        guard let invite = try d.db.read({ try RoomRemote.invites($0, room: room.id) }).first(where: { $0.handle == handle }) else {
            throw AgtError.refused(L(format: "invitation to %@ not sent (see the room in the app)", handle))
        }
        switch invite.status {
        case .pending: throw AgtError.refused(L(format: "%@ has not accepted the invitation yet: try again next round, or continue without this session", handle))
        case .declined: throw AgtError.refused(L(format: "%@ declined the invitation: carry on without this session", handle))
        case .left: throw AgtError.refused(L(format: "%@ removed their session from the room: carry on without it", handle))
        case .close: throw AgtError.refused(L("room closed"))
        case .accepted: break
        }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw AgtError.invalid(L("empty message")) }
        guard q.count <= RoomRemote.maxBody else {
            throw AgtError.invalid(L(format: "%lld-character message: %lld at most for a colleague's session, shorten it", q.count, RoomRemote.maxBody))
        }
        guard let svc = bus else { throw AgtError.refused(L("bus module unavailable")) }
        let req = RoomRemote.newRequest()
        let w = roomRelay.register(req, invite: invite.id, from: handle)
        defer { roomRelay.remove(req) }
        let started = Date()
        _ = try svc.send(bus: r.bus, to: handle, text: RoomRemote.format(q, .init(invite: invite.id, verb: .question, request: req)),
                         scope: nil, thread: nil, file: nil, session: (room.animatorSessionID, room.cwd))
        guard w.sem.wait(timeout: .now() + roomAnswerTimeout) == .success else {
            throw AgtError.refused(L(format: "no answer from %@ after %lld minutes (Mac off or offline): carry on without this session", handle, Int(roomAnswerTimeout / 60)))
        }
        if let e = w.error { throw AgtError.refused(L(format: "%@: %@", handle, "\(e)")) }
        let text = (1...(w.total ?? 1)).compactMap { w.parts[$0] }.joined(separator: "\n\n")
        return ["answer": .string(text), "to": .string(handle), "seconds": .double(Date().timeIntervalSince(started))]
    }

    // MARK: Guest

    static func guestJSON(_ d: Daemon, _ g: RoomRemote.Guest) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(g.id), "bus": .string(g.bus), "from": .string(g.owner), "subject": .string(g.subject),
                                      "status": .string(g.status.rawValue), "spent_usd": .double(g.spentUSD),
                                      "questions": .int(Int64(g.questions)), "at": .int(g.createdAt)]
        if let s = g.sessionID {
            o["session"] = .string(s)
            if let t = try? d.db.read({ try String.fetchOne($0, sql: "SELECT coalesce(title, id) FROM sessions WHERE id=?", arguments: [s]) }) {
                o["session_title"] = .string(t)
            }
        }
        if let m = g.maxUSD { o["max_usd"] = .double(m) }
        if let t = g.lastQuestionAt { o["last_question_at"] = .int(t) }
        if let c = bus.flatMap({ try? $0.config(g.bus) }), let team = c.space?.teamName ?? c.peer?.teamName { o["team"] = .string(team) }
        return .object(o)
    }

    static func sessionTitle(_ d: Daemon, _ id: String) -> String {
        (try? d.db.read { try String.fetchOne($0, sql: "SELECT title FROM sessions WHERE id=?", arguments: [id]) }).flatMap { $0 } ?? String(id.prefix(8))
    }

    /// The guest's reply to the host (acceptance, refusal, withdrawal, answer, error), signed by the chosen session.
    static func sendToOwner(_ d: Daemon, _ g: RoomRemote.Guest, _ text: String) throws {
        guard let svc = bus else { throw AgtError.refused(L("bus module unavailable")) }
        let session = g.sessionID.flatMap { id in (try? lifecycle.target(id)).map { (id, $0.cwd ?? NSHomeDirectory()) } }
        _ = try svc.send(bus: g.bus, to: g.owner, text: text, scope: nil, thread: nil, file: nil, session: session)
    }

    /// Question received: the chosen session answers it through a copy (no tools, this Claude account), secrets redacted.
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
            case .refuse(let why): reply(.error, why)
            case .answer(let session, let maxUSD):
                guard let g = try? d.db.read({ try RoomRemote.guest($0, id: m.invite) }) else { return }
                do {
                    let r = try askSession(d, id: session, question: RoomRemote.guestPrompt(question: body, subject: g.subject, owner: sender),
                                           maxUSD: maxUSD, scope: "salle:\(m.invite)")
                    let cost = r["cost_usd"]?.doubleValue
                    try d.db.write { try RoomRemote.charge($0, id: m.invite, costUSD: cost) }
                    d.server.notifyChanged(["rooms"])
                    let answer = SecretScan.scan(Outbound.stripTags(r["answer"]?.stringValue ?? "")).text
                    let costLine = cost.map { L(format: "$%.2f at API prices", $0) } ?? L("unknown cost")
                    let full = "\(answer)\n\n— " + L(format: "%@ (%@'s account), %lld s", costLine, c.identity, Int(r["seconds"]?.doubleValue ?? 0))
                    let parts = RoomRemote.parts(full)
                    for (i, part) in parts.enumerated() { reply(.response, part, part: i + 1, parts: parts.count) }
                    AgtLog.shared.info("salle \(m.invite) : question de \(sender) servie par \(session.prefix(8)) (\(costLine))")
                } catch {
                    reply(.error, L(format: "the session could not answer: %@", "\(error)"))
                }
            }
        }
    }

    // MARK: Receiving

    /// Room message received on a space team. Returns true if it is one (it then triggers neither a regular
    /// notification nor an auto-reply).
    static func roomIncoming(_ d: Daemon, _ c: BusConfig, _ thread: String, _ env: BusEnvelope, sentAt: Int64) -> Bool {
        guard c.isTeamChannel, let (m, body) = RoomRemote.parse(env.text) else { return false }
        let sender = env.senderName
        switch m.verb {
        case .invitation:
            let subject = RoomRemote.subject(ofInvitation: body)
            let new = (try? d.db.write { try RoomRemote.receiveInvitation($0, id: m.invite, bus: c.name, owner: sender, subject: subject) }) ?? false
            if new {
                notify(d, title: L(format: "%@ invites you to a room", sender), body: L(format: "“%@”: accept or decline it in Rooms.", subject), bus: c.name, thread: thread)
                d.server.notifyChanged(["rooms"])
            }
        case .accept, .decline, .removal:
            let title = lastQuoted(body)
            if let i = try? d.db.write({ try RoomRemote.answer($0, invite: m.invite, bus: c.name, from: sender, verb: m.verb,
                                                              sessionTitle: m.verb == .accept ? title : nil) }) {
                let heading = m.verb == .accept ? L(format: "%@ accepted the room", sender)
                    : m.verb == .decline ? L(format: "%@ declined the room", sender) : L(format: "%@ removed their session from the room", sender)
                let subject = (try? d.db.read { try Rooms.find($0, id: i.roomID) })?.subject ?? ""
                notify(d, title: heading, body: L(format: "“%@”", subject), bus: c.name, thread: thread)
                d.server.notifyChanged(["rooms"])
            }
        case .question:
            answerRoomQuestion(d, c, m, body: body, from: sender, sentAt: sentAt)
        case .response, .error:
            roomRelay.deliver(m, body: body, from: sender)
        case .end:
            if (try? d.db.write({ try RoomRemote.closeGuest($0, id: m.invite, from: sender, bus: c.name) })) == true {
                d.server.notifyChanged(["rooms"])
            }
        }
        return true
    }

    /// Last passage between « », if any.
    static func lastQuoted(_ s: String) -> String? {
        guard let close = s.range(of: " »", options: .backwards),
              let open = s.range(of: "« ", options: .backwards, range: s.startIndex..<close.lowerBound) else { return nil }
        return String(s[open.upperBound..<close.lowerBound])
    }

    static func registerRoomRemoteMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server
        s.register("rooms.ask.remote") { p in
            guard let handle = p?["to"]?.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")), !handle.isEmpty else {
                throw AgtError.invalid(L("colleague expected (to)"))
            }
            return try askRemote(d, handle: handle, question: p?["question"]?.stringValue ?? "",
                                 animator: p?["animator"]?.stringValue, roomRef: p?["room"]?.stringValue)
        }
        s.register("rooms.colleagues") { _ in sendTargets(svc) }
        s.register("rooms.invitations") { _ in
            .array(try d.db.read { try RoomRemote.guests($0) }.map { guestJSON(d, $0) })
        }
        s.register("rooms.accept") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("invitation expected (id)")) }
            let session = try d.resolveSession(p?["session"]?.stringValue ?? "")
            _ = try lifecycle.target(session)
            let g = try d.db.write { try RoomRemote.accept($0, id: id, session: session, maxUSD: p?["max_usd"]?.doubleValue ?? RoomRemote.defaultGuestBudget) }
            do {
                try sendToOwner(d, g, RoomRemote.format("J'accepte la salle « \(g.subject) » avec ma session « \(sessionTitle(d, session)) ».",
                                                        .init(invite: id, verb: .accept)))
            } catch {
                // The host was not told: the invitation is still to be accepted.
                _ = try? d.db.write { try $0.execute(sql: "UPDATE room_guests SET status='pending', session_id=NULL, max_usd=NULL WHERE id=?", arguments: [id]) }
                throw error
            }
            d.server.notifyChanged(["rooms"])
            return guestJSON(d, g)
        }
        s.register("rooms.decline") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("invitation expected (id)")) }
            let (g, verb) = try d.db.write { try RoomRemote.decline($0, id: id) }
            let text = verb == .decline ? "Je décline la salle « \(g.subject) »." : "Je retire ma session de la salle « \(g.subject) »."
            do { try sendToOwner(d, g, RoomRemote.format(text, .init(invite: id, verb: verb))) } catch {
                AgtLog.shared.error("salle \(id) : \(verb.rawValue) non transmis à \(g.owner) : \(error)")
            }
            d.server.notifyChanged(["rooms"])
            return guestJSON(d, g)
        }
    }
}
