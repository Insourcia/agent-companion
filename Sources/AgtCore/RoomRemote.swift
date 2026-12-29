import Foundation
import GRDB

/// Rooms between colleagues (ticket "App : salles entre collègues"): a room opened on this Mac can invite a
/// colleague's session from the space. Everything goes through the team's encrypted bus, as direct messages: each is
/// sealed for the sender's and recipient's Macs only, and a room exchanges only between its host and one
/// guest at a time. So there is no room key to distribute.
///
/// - The host invites a colleague; the colleague accepts in their app, choosing their session and a cap.
/// - The facilitator questions the guest with `agco ask @<colleague>`: the question goes out on the bus, the
///   colleague's daemon asks it to a copy of their session (no tools, their Claude account), masks secrets in the
///   answer and sends it back.
/// - The guest leaves whenever they want; closing the room notifies them.
///
/// Each message stays readable in the Bus view on both sides, and ends with a marker
/// `salle:<invitation>:<verb>[:<question>[:<i>/<n>]]` that the daemons read.
public enum RoomRemote {
    public enum Verb: String, Codable, Sendable, CaseIterable {
        case invitation, accept = "accord", decline = "refus", removal = "retrait", question, response = "reponse", error = "erreur", end = "fin"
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

    /// Marker of a room message, and the text before it.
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

    /// A bus message is at most 4000 characters, marker included.
    public static let maxBody = 3900
    public static let partSize = 3600
    public static let maxParts = 12

    /// Answer split into chunks of at most `partSize` characters, at paragraph or line ends when
    /// possible. Beyond `maxParts` chunks, the end is cut off and says so.
    public static func parts(_ text: String) -> [String] {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var out: [String] = []
        while !rest.isEmpty {
            if out.count == maxParts - 1, rest.count > partSize {
                out.append(String(rest.prefix(partSize - 40)) + "\n" + L("[… reply cut off: too long for the room]"))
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

    // MARK: Message texts

    public static func invitationText(subject: String, owner: String, rounds: Int, invite: String) -> String {
        format("Invitation dans la salle « \(oneLine(subject)) », ouverte par \(owner) (\(rounds == Rooms.unlimitedRounds ? "sans limite de tours" : "\(rounds) tour\(rounds > 1 ? "s" : "") au plus")) : une de tes sessions y répondrait depuis son contexte, sans outils et sous ton compte. À accepter ou refuser dans Agent Companion.",
               Marker(invite: invite, verb: .invitation))
    }

    /// Subject of an invitation, read back from its text.
    public static func subject(ofInvitation body: String) -> String {
        guard let a = body.range(of: "salle « "), let b = body.range(of: " », ouverte par", range: a.upperBound..<body.endIndex) else {
            return String(body.prefix(120))
        }
        return String(body[a.upperBound..<b.lowerBound])
    }

    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    // MARK: States

    public enum Status: String, Codable, Sendable {
        /// Invitation sent (host) or received (guest), with no reply.
        case pending
        case accepted
        case declined
        /// The guest has left.
        case left
        /// The room is closed.
        case close
    }

    /// Invitation sent from this Mac (host side).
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

    /// Invitation received by this Mac (guest side).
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

    /// Colleague invited at opening: their identity on the bus of one of the space's teams.
    public struct Colleague: Codable, Sendable, Hashable {
        public var bus: String
        public var handle: String
        public init(bus: String, handle: String) { self.bus = bus; self.handle = handle }
    }

    public static let defaultGuestBudget = 2.0
    public static let guestBudgetRange = 0.1...20.0
    /// An older question no longer gets an answer: the facilitator has stopped waiting.
    public static let staleQuestionMs: Int64 = 10 * 60_000

    // MARK: Host

    public static func saveInvite(_ db: Database, _ i: Invite) throws {
        try db.execute(sql: """
            INSERT INTO room_invites(id, room_id, bus, handle, status, session_title, created_at, answered_at) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO NOTHING
            """, arguments: [i.id, i.roomID, i.bus, i.handle, i.status.rawValue, i.sessionTitle, i.createdAt, i.answeredAt])
    }

    static func invite(_ row: Row) -> Invite {
        Invite(id: row["id"], roomID: row["room_id"], bus: row["bus"], handle: row["handle"],
               status: Status(rawValue: row["status"]) ?? .pending, sessionTitle: row["session_title"],
               createdAt: row["created_at"], answeredAt: row["answered_at"])
    }

    public static func invites(_ db: Database, room: String) throws -> [Invite] {
        try Row.fetchAll(db, sql: "SELECT * FROM room_invites WHERE room_id=? ORDER BY created_at", arguments: [room]).map(invite)
    }

    public static func invite(_ db: Database, id: String) throws -> Invite? {
        try Row.fetchOne(db, sql: "SELECT * FROM room_invites WHERE id=?", arguments: [id]).map(invite)
    }

    /// A guest's reply (accept, decline, leave), taken into account only if it comes from the invited colleague, on
    /// the invitation's bus, and if the room is not closed. Returns the updated invitation, or nil.
    @discardableResult
    public static func answer(_ db: Database, invite id: String, bus: String, from sender: String, verb: Verb,
                              sessionTitle: String?, now: Int64 = nowMs()) throws -> Invite? {
        guard var i = try invite(db, id: id), i.bus == bus, i.handle == sender, i.status != .close else { return nil }
        let next: Status
        switch verb {
        case .accept: guard i.status == .pending else { return nil }; next = .accepted
        case .decline: guard i.status == .pending else { return nil }; next = .declined
        case .removal: guard i.status == .accepted || i.status == .pending else { return nil }; next = .left
        default: return nil
        }
        i.status = next; i.answeredAt = now
        if let sessionTitle, !sessionTitle.isEmpty { i.sessionTitle = sessionTitle }
        try db.execute(sql: "UPDATE room_invites SET status=?, answered_at=?, session_title=? WHERE id=?",
                       arguments: [next.rawValue, now, i.sessionTitle, id])
        return i
    }

    /// Room closed: its still-open invitations move to `close`. Returns the ones to notify.
    public static func closeInvites(_ db: Database, room: String) throws -> [Invite] {
        let open = try invites(db, room: room).filter { $0.status == .pending || $0.status == .accepted }
        try db.execute(sql: "UPDATE room_invites SET status='close' WHERE room_id=? AND status IN ('pending','accepted')", arguments: [room])
        return open
    }

    // MARK: Guest

    /// Invitation received. An invitation already known is not rewritten (the stream may replay it).
    @discardableResult
    public static func receiveInvitation(_ db: Database, id: String, bus: String, owner: String, subject: String,
                                         now: Int64 = nowMs()) throws -> Bool {
        try db.execute(sql: """
            INSERT INTO room_guests(id, bus, owner, subject, status, spent_usd, questions, created_at) VALUES(?,?,?,?,'pending',0,0,?)
            ON CONFLICT(id) DO NOTHING
            """, arguments: [id, bus, owner, subject, now])
        return db.changesCount > 0
    }

    static func guest(_ row: Row) -> Guest {
        Guest(id: row["id"], bus: row["bus"], owner: row["owner"], subject: row["subject"], sessionID: row["session_id"],
              status: Status(rawValue: row["status"]) ?? .pending, maxUSD: row["max_usd"], spentUSD: row["spent_usd"] ?? 0,
              questions: row["questions"] ?? 0, createdAt: row["created_at"], answeredAt: row["answered_at"],
              lastQuestionAt: row["last_question_at"])
    }

    public static func guests(_ db: Database) throws -> [Guest] {
        try Row.fetchAll(db, sql: "SELECT * FROM room_guests ORDER BY created_at DESC").map(guest)
    }

    public static func guest(_ db: Database, id: String) throws -> Guest? {
        try Row.fetchOne(db, sql: "SELECT * FROM room_guests WHERE id=?", arguments: [id]).map(guest)
    }

    /// The colleague accepts: their session will answer, within `maxUSD` for the whole room.
    public static func accept(_ db: Database, id: String, session: String, maxUSD: Double, now: Int64 = nowMs()) throws -> Guest {
        guard let g = try guest(db, id: id) else { throw AgtError.notFound(L(format: "invitation %@ unknown", id)) }
        guard g.status == .pending else { throw AgtError.refused(L(format: "invitation already %@", label(g.status))) }
        guard guestBudgetRange.contains(maxUSD) else {
            throw AgtError.invalid(L(format: "cap: between %@ and %@ $", "\(guestBudgetRange.lowerBound)", "\(guestBudgetRange.upperBound)"))
        }
        try db.execute(sql: "UPDATE room_guests SET status='accepted', session_id=?, max_usd=?, answered_at=? WHERE id=?",
                       arguments: [session, maxUSD, now, id])
        return try guest(db, id: id)!
    }

    /// Decline (pending invitation) or leave (accepted invitation).
    public static func decline(_ db: Database, id: String, now: Int64 = nowMs()) throws -> (Guest, Verb) {
        guard let g = try guest(db, id: id) else { throw AgtError.notFound(L(format: "invitation %@ unknown", id)) }
        let (next, verb): (Status, Verb)
        switch g.status {
        case .pending: (next, verb) = (.declined, .decline)
        case .accepted: (next, verb) = (.left, .removal)
        default: throw AgtError.refused(L(format: "invitation already %@", label(g.status)))
        }
        try db.execute(sql: "UPDATE room_guests SET status=?, answered_at=? WHERE id=?", arguments: [next.rawValue, now, id])
        return (try guest(db, id: id)!, verb)
    }

    /// The host closed the room.
    public static func closeGuest(_ db: Database, id: String, from sender: String, bus: String) throws -> Bool {
        try db.execute(sql: "UPDATE room_guests SET status='close' WHERE id=? AND owner=? AND bus=? AND status IN ('pending','accepted')",
                       arguments: [id, sender, bus])
        return db.changesCount > 0
    }

    public enum Decision: Equatable, Sendable {
        case answer(session: String, maxUSD: Double)
        case refuse(String)
        /// Message to ignore without replying (not from the host, or already too old).
        case ignore
    }

    /// What this Mac does with a question received for invitation `id`.
    public static func decide(_ db: Database, id: String, bus: String, from sender: String, sentAt: Int64,
                              now: Int64 = nowMs()) throws -> Decision {
        guard let g = try guest(db, id: id), g.bus == bus, g.owner == sender else { return .ignore }
        guard now - sentAt < staleQuestionMs else { return .ignore }
        switch g.status {
        case .pending: return .refuse(L("invitation not accepted yet: try again next round, or carry on without this session"))
        case .declined: return .refuse(L("invitation declined: carry on without this session"))
        case .left: return .refuse(L("the colleague removed their session from the room: carry on without it"))
        case .close: return .refuse(L("room closed"))
        case .accepted: break
        }
        guard let session = g.sessionID else { return .refuse(L("no session chosen")) }
        let remaining = (g.maxUSD ?? defaultGuestBudget) - g.spentUSD
        guard remaining >= 0.05 else {
            return .refuse(L(format: "colleague's cap reached ($%.2f): carry on without this session", g.maxUSD ?? defaultGuestBudget))
        }
        return .answer(session: session, maxUSD: remaining)
    }

    /// Question served: its cost is added to what the room has consumed on this account.
    public static func charge(_ db: Database, id: String, costUSD: Double?, now: Int64 = nowMs()) throws {
        try db.execute(sql: "UPDATE room_guests SET spent_usd=spent_usd+?, questions=questions+1, last_question_at=? WHERE id=?",
                       arguments: [costUSD ?? 0, now, id])
    }

    /// Framing given to every question coming from a colleague's room.
    public static func guestPrompt(question: String, subject: String, owner: String) -> String {
        """
        [Salle « \(oneLine(subject)) », ouverte par ton collègue \(owner) : son animatrice te relaie ce message. Réponds depuis ce que tu sais de cette session, en quelques paragraphes au plus. Ne recopie ni secret (jeton, mot de passe, clé) ni donnée personnelle.]

        \(question.trimmingCharacters(in: .whitespacesAndNewlines))
        """
    }

    public static func label(_ s: Status) -> String {
        switch s {
        case .pending: L("pending")
        case .accepted: L("accepted by the guest")
        case .declined: L("denied")
        case .left: L("withdrawn")
        case .close: L("room closed")
        }
    }
}
