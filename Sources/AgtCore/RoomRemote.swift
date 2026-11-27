import Foundation
import GRDB

/// Salles entre collègues (ticket « App : salles entre collègues ») : une salle ouverte sur ce Mac peut inviter la
/// session d'un collègue de l'espace. Tout passe par le bus chiffré de l'équipe, en messages directs : chacun est
/// scellé pour les seuls Mac de l'expéditeur et du destinataire, et une salle n'échange qu'entre son hôte et un
/// invité à la fois. Il n'y a donc pas de clé de salle à distribuer.
///
/// - L'hôte invite un collègue ; le collègue accepte dans son app, en choisissant sa session et un plafond.
/// - L'animatrice interroge l'invité par `agco demander @<collègue>` : la question part sur le bus, le démon du
///   collègue la pose à une copie de sa session (aucun outil, son compte Claude), masque les secrets de la
///   réponse et la renvoie.
/// - L'invité se retire quand il veut ; la fermeture de la salle le prévient.
///
/// Chaque message reste lisible dans la vue Bus des deux côtés, et porte en dernier un repère
/// `salle:<invitation>:<verbe>[:<question>[:<i>/<n>]]` que les démons lisent.
public enum RoomRemote {
    public enum Verb: String, Codable, Sendable, CaseIterable {
        case invitation, accord, refus, retrait, question, reponse, erreur, fin
    }

    public struct Marker: Equatable, Sendable {
        public var invite: String
        public var verb: Verb
        public var request: String?
        public var part: Int?
        public var parts: Int?
        public init(invite: String, verb: Verb, request: String? = nil, part: Int? = nil, parts: Int? = nil) {
            self.invite = invite; self.verb = verb; self.request = request; self.part = part; self.parts = parts
        }
        public var text: String {
            var s = "salle:\(invite):\(verb.rawValue)"
            if let request { s += ":\(request)" }
            if let part, let parts { s += ":\(part)/\(parts)" }
            return s
        }
    }

    nonisolated(unsafe) private static let markerRE = try! NSRegularExpression(
        pattern: #"(?:^|\s)· salle:([0-9a-f]{16}):([a-z]+)(?::([0-9a-f]{8}))?(?::(\d{1,2})/(\d{1,2}))?\s*$"#)

    /// Repère d'un message de salle, et le texte qui le précède.
    public static func parse(_ text: String) -> (marker: Marker, body: String)? {
        let ns = text as NSString
        guard let m = markerRE.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
        guard let verb = Verb(rawValue: g(2) ?? "") else { return nil }
        let marker = Marker(invite: g(1)!, verb: verb, request: g(3), part: g(4).flatMap(Int.init), parts: g(5).flatMap(Int.init))
        if let p = marker.part, let n = marker.parts, !(1...n).contains(p) { return nil }
        let body = ns.substring(to: m.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
        return (marker, body)
    }

    public static func format(_ body: String, _ m: Marker) -> String {
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return b.isEmpty ? "· \(m.text)" : "\(b) · \(m.text)"
    }

    public static func newInvite() -> String { hex(8) }
    public static func newRequest() -> String { hex(4) }
    static func hex(_ bytes: Int) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// Un message du bus fait 4000 caractères au plus, repère compris.
    public static let maxBody = 3900
    public static let partSize = 3600
    public static let maxParts = 12

    /// Réponse découpée en morceaux d'au plus `partSize` caractères, aux fins de paragraphe ou de ligne quand c'est
    /// possible. Au-delà de `maxParts` morceaux, la fin est coupée et le dit.
    public static func parts(_ text: String) -> [String] {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var out: [String] = []
        while !rest.isEmpty {
            if out.count == maxParts - 1, rest.count > partSize {
                out.append(String(rest.prefix(partSize - 40)) + "\n[… réponse coupée : trop longue pour la salle]")
                break
            }
            guard rest.count > partSize else { out.append(String(rest)); break }
            let window = rest.prefix(partSize)
            let cut = window.range(of: "\n\n", options: .backwards)?.upperBound
                ?? window.range(of: "\n", options: .backwards)?.upperBound
                ?? window.range(of: " ", options: .backwards)?.upperBound
            let end = cut.flatMap { rest.distance(from: rest.startIndex, to: $0) > partSize / 2 ? $0 : nil } ?? window.endIndex
            out.append(String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[end...].drop { $0.isWhitespace }
        }
        return out.isEmpty ? [""] : out
    }

    // MARK: Textes des messages

    public static func invitationText(subject: String, owner: String, rounds: Int, invite: String) -> String {
        format("Invitation dans la salle « \(oneLine(subject)) », ouverte par \(owner) (\(rounds == Rooms.unlimitedRounds ? "sans limite de tours" : "\(rounds) tour\(rounds > 1 ? "s" : "") au plus")) : une de tes sessions y répondrait depuis son contexte, sans outils et sous ton compte. À accepter ou refuser dans Agent Companion.",
               Marker(invite: invite, verb: .invitation))
    }

    /// Sujet d'une invitation, relu dans son texte.
    public static func subject(ofInvitation body: String) -> String {
        guard let a = body.range(of: "salle « "), let b = body.range(of: " », ouverte par", range: a.upperBound..<body.endIndex) else {
            return String(body.prefix(120))
        }
        return String(body[a.upperBound..<b.lowerBound])
    }

    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    // MARK: États

    public enum Status: String, Codable, Sendable {
        /// Invitation envoyée (hôte) ou reçue (invité), sans réponse.
        case attente
        case acceptee
        case refusee
        /// L'invité s'est retiré.
        case retiree
        /// La salle est fermée.
        case close
    }

    /// Invitation envoyée depuis ce Mac (côté hôte).
    public struct Invite: Codable, Sendable, Hashable {
        public var id: String
        public var roomID: String
        public var bus: String
        public var handle: String
        public var status: Status
        public var sessionTitle: String?
        public var createdAt: Int64
        public var answeredAt: Int64?
        public init(id: String, roomID: String, bus: String, handle: String, status: Status, sessionTitle: String?,
                    createdAt: Int64, answeredAt: Int64?) {
            self.id = id; self.roomID = roomID; self.bus = bus; self.handle = handle; self.status = status
            self.sessionTitle = sessionTitle; self.createdAt = createdAt; self.answeredAt = answeredAt
        }
    }

    /// Invitation reçue par ce Mac (côté invité).
    public struct Guest: Codable, Sendable, Hashable {
        public var id: String
        public var bus: String
        public var owner: String
        public var subject: String
        public var sessionID: String?
        public var status: Status
        public var maxUSD: Double?
        public var spentUSD: Double
        public var questions: Int
        public var createdAt: Int64
        public var answeredAt: Int64?
        public var lastQuestionAt: Int64?
    }

    /// Collègue invité à l'ouverture : son identité sur le bus d'une équipe de l'espace.
    public struct Colleague: Codable, Sendable, Hashable {
        public var bus: String
        public var handle: String
        public init(bus: String, handle: String) { self.bus = bus; self.handle = handle }
    }

    public static let defaultGuestBudget = 2.0
    public static let guestBudgetRange = 0.1...20.0
    /// Une question plus vieille ne reçoit plus de réponse : l'animatrice a cessé d'attendre.
    public static let staleQuestionMs: Int64 = 10 * 60_000

    // MARK: Hôte

    public static func saveInvite(_ db: Database, _ i: Invite) throws {
        try db.execute(sql: """
            INSERT INTO room_invites(id, room_id, bus, handle, status, session_title, created_at, answered_at) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """, arguments: [i.id, i.roomID, i.bus, i.handle, i.status.rawValue, i.sessionTitle, i.createdAt, i.answeredAt])
    }

    static func invite(_ row: Row) -> Invite {
        Invite(id: row["id"], roomID: row["room_id"], bus: row["bus"], handle: row["handle"],
               status: Status(rawValue: row["status"]) ?? .attente, sessionTitle: row["session_title"],
               createdAt: row["created_at"], answeredAt: row["answered_at"])
    }

    public static func invites(_ db: Database, room: String) throws -> [Invite] {
        try Row.fetchAll(db, sql: "SELECT * FROM room_invites WHERE room_id=? ORDER BY created_at", arguments: [room]).map(invite)
    }

    public static func invite(_ db: Database, id: String) throws -> Invite? {
        try Row.fetchOne(db, sql: "SELECT * FROM room_invites WHERE id=?", arguments: [id]).map(invite)
    }

    /// Réponse d'un invité (accord, refus, retrait), prise en compte seulement si elle vient du collègue invité, sur
    /// le bus de l'invitation, et si la salle n'est pas fermée. Rend l'invitation mise à jour, ou nil.
    @discardableResult
    public static func answer(_ db: Database, invite id: String, bus: String, from sender: String, verb: Verb,
                              sessionTitle: String?, now: Int64 = nowMs()) throws -> Invite? {
        guard var i = try invite(db, id: id), i.bus == bus, i.handle == sender, i.status != .close else { return nil }
        let next: Status
        switch verb {
        case .accord: guard i.status == .attente else { return nil }; next = .acceptee
        case .refus: guard i.status == .attente else { return nil }; next = .refusee
        case .retrait: guard i.status == .acceptee || i.status == .attente else { return nil }; next = .retiree
        default: return nil
        }
        i.status = next; i.answeredAt = now
        if let sessionTitle, !sessionTitle.isEmpty { i.sessionTitle = sessionTitle }
        try db.execute(sql: "UPDATE room_invites SET status=?, answered_at=?, session_title=? WHERE id=?",
                       arguments: [next.rawValue, now, i.sessionTitle, id])
        return i
    }

    /// Salle fermée : ses invitations encore ouvertes passent à `close`. Rend celles à prévenir.
    public static func closeInvites(_ db: Database, room: String) throws -> [Invite] {
        let open = try invites(db, room: room).filter { $0.status == .attente || $0.status == .acceptee }
        try db.execute(sql: "UPDATE room_invites SET status='close' WHERE room_id=? AND status IN ('attente','acceptee')", arguments: [room])
        return open
    }

    // MARK: Invité

    /// Invitation reçue. Une invitation déjà connue n'est pas réécrite (le flux peut la rejouer).
    @discardableResult
    public static func receiveInvitation(_ db: Database, id: String, bus: String, owner: String, subject: String,
                                         now: Int64 = nowMs()) throws -> Bool {
        try db.execute(sql: """
            INSERT INTO room_guests(id, bus, owner, subject, status, spent_usd, questions, created_at) VALUES(?,?,?,?,'attente',0,0,?)
            ON CONFLICT(id) DO NOTHING
            """, arguments: [id, bus, owner, subject, now])
        return db.changesCount > 0
    }

    static func guest(_ row: Row) -> Guest {
        Guest(id: row["id"], bus: row["bus"], owner: row["owner"], subject: row["subject"], sessionID: row["session_id"],
              status: Status(rawValue: row["status"]) ?? .attente, maxUSD: row["max_usd"], spentUSD: row["spent_usd"] ?? 0,
              questions: row["questions"] ?? 0, createdAt: row["created_at"], answeredAt: row["answered_at"],
              lastQuestionAt: row["last_question_at"])
    }

    public static func guests(_ db: Database) throws -> [Guest] {
        try Row.fetchAll(db, sql: "SELECT * FROM room_guests ORDER BY created_at DESC").map(guest)
    }

    public static func guest(_ db: Database, id: String) throws -> Guest? {
        try Row.fetchOne(db, sql: "SELECT * FROM room_guests WHERE id=?", arguments: [id]).map(guest)
    }

    /// Le collègue accepte : sa session répondra, dans la limite de `maxUSD` pour toute la salle.
    public static func accept(_ db: Database, id: String, session: String, maxUSD: Double, now: Int64 = nowMs()) throws -> Guest {
        guard let g = try guest(db, id: id) else { throw AgtError.notFound("invitation \(id) inconnue") }
        guard g.status == .attente else { throw AgtError.refused("invitation déjà \(label(g.status))") }
        guard guestBudgetRange.contains(maxUSD) else {
            throw AgtError.invalid("plafond : entre \(guestBudgetRange.lowerBound) et \(guestBudgetRange.upperBound) $")
        }
        try db.execute(sql: "UPDATE room_guests SET status='acceptee', session_id=?, max_usd=?, answered_at=? WHERE id=?",
                       arguments: [session, maxUSD, now, id])
        return try guest(db, id: id)!
    }

    /// Refus (invitation en attente) ou retrait (invitation acceptée).
    public static func decline(_ db: Database, id: String, now: Int64 = nowMs()) throws -> (Guest, Verb) {
        guard let g = try guest(db, id: id) else { throw AgtError.notFound("invitation \(id) inconnue") }
        let (next, verb): (Status, Verb)
        switch g.status {
        case .attente: (next, verb) = (.refusee, .refus)
        case .acceptee: (next, verb) = (.retiree, .retrait)
        default: throw AgtError.refused("invitation déjà \(label(g.status))")
        }
        try db.execute(sql: "UPDATE room_guests SET status=?, answered_at=? WHERE id=?", arguments: [next.rawValue, now, id])
        return (try guest(db, id: id)!, verb)
    }

    /// L'hôte a fermé la salle.
    public static func closeGuest(_ db: Database, id: String, from sender: String, bus: String) throws -> Bool {
        try db.execute(sql: "UPDATE room_guests SET status='close' WHERE id=? AND owner=? AND bus=? AND status IN ('attente','acceptee')",
                       arguments: [id, sender, bus])
        return db.changesCount > 0
    }

    public enum Decision: Equatable, Sendable {
        case answer(session: String, maxUSD: Double)
        case refuse(String)
        /// Message à ignorer sans répondre (pas de l'hôte, ou déjà trop vieux).
        case ignore
    }

    /// Ce que fait ce Mac d'une question reçue pour l'invitation `id`.
    public static func decide(_ db: Database, id: String, bus: String, from sender: String, sentAt: Int64,
                              now: Int64 = nowMs()) throws -> Decision {
        guard let g = try guest(db, id: id), g.bus == bus, g.owner == sender else { return .ignore }
        guard now - sentAt < staleQuestionMs else { return .ignore }
        switch g.status {
        case .attente: return .refuse("invitation pas encore acceptée : réessaie au tour suivant, ou continue sans cette session")
        case .refusee: return .refuse("invitation refusée : poursuis sans cette session")
        case .retiree: return .refuse("le collègue a retiré sa session de la salle : poursuis sans elle")
        case .close: return .refuse("salle fermée")
        case .acceptee: break
        }
        guard let session = g.sessionID else { return .refuse("aucune session choisie") }
        let remaining = (g.maxUSD ?? defaultGuestBudget) - g.spentUSD
        guard remaining >= 0.05 else {
            return .refuse(String(format: "plafond du collègue atteint (%.2f $) : poursuis sans cette session", g.maxUSD ?? defaultGuestBudget))
        }
        return .answer(session: session, maxUSD: remaining)
    }

    /// Question servie : son coût s'ajoute à ce que la salle a consommé sur ce compte.
    public static func charge(_ db: Database, id: String, costUSD: Double?, now: Int64 = nowMs()) throws {
        try db.execute(sql: "UPDATE room_guests SET spent_usd=spent_usd+?, questions=questions+1, last_question_at=? WHERE id=?",
                       arguments: [costUSD ?? 0, now, id])
    }

    /// Cadre donné à chaque question venue d'une salle de collègue.
    public static func guestPrompt(question: String, subject: String, owner: String) -> String {
        """
        [Salle « \(oneLine(subject)) », ouverte par ton collègue \(owner) : son animatrice te relaie ce message. Réponds depuis ce que tu sais de cette session, en quelques paragraphes au plus. Ne recopie ni secret (jeton, mot de passe, clé) ni donnée personnelle.]

        \(question.trimmingCharacters(in: .whitespacesAndNewlines))
        """
    }

    public static func label(_ s: Status) -> String {
        switch s {
        case .attente: "en attente"
        case .acceptee: "acceptée"
        case .refusee: "refusée"
        case .retiree: "retirée"
        case .close: "fermée"
        }
    }
}
