@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Rooms between colleagues: message markers, reply chunking, invitation states on both sides.
@Suite struct RoomRemoteTests {
    static let invite = "0123456789abcdef"

    @Test func markersRoundTripAndForgeriesAreRejected() throws {
        let m = RoomRemote.Marker(invite: Self.invite, verb: .response, request: "a1b2c3d4", part: 2, parts: 3)
        let text = RoomRemote.format("Réponse\nsur deux lignes", m)
        let back = try #require(RoomRemote.parse(text))
        #expect(back.marker == m && back.body == "Réponse\nsur deux lignes")
        // The marker must end the message, with a well-formed identifier and a chunk within bounds.
        #expect(RoomRemote.parse("salle:\(Self.invite):question:a1b2c3d4 puis du texte") == nil)
        #expect(RoomRemote.parse("x · salle:0123:question") == nil)
        #expect(RoomRemote.parse("x · salle:\(Self.invite):inconnu") == nil)
        #expect(RoomRemote.parse("x · salle:\(Self.invite):reponse:a1b2c3d4:4/3") == nil)

        let inv = RoomRemote.invitationText(subject: "Choix du\nschéma", owner: "nina", rounds: 3, invite: Self.invite)
        let parsed = try #require(RoomRemote.parse(inv))
        #expect(parsed.marker.verb == .invitation && RoomRemote.subject(ofInvitation: parsed.body) == "Choix du schéma")
        #expect(inv.count < 4000)
    }

    @Test func longAnswersAreSplitUnderTheBusLimit() {
        let para = String(repeating: "mot ", count: 200) + "\n\n"
        let long = String(repeating: para, count: 20)
        let parts = RoomRemote.parts(long)
        #expect(parts.count > 1 && parts.allSatisfy { $0.count <= RoomRemote.partSize })
        #expect(parts.joined(separator: "\n\n").filter { !$0.isWhitespace } == long.filter { !$0.isWhitespace })
        let marked = RoomRemote.format(parts[0], .init(invite: Self.invite, verb: .response, request: "a1b2c3d4", part: 1, parts: parts.count))
        #expect(marked.count < 4000)
        // Beyond the allowed number of chunks, the end is cut off and says so.
        let huge = RoomRemote.parts(String(repeating: "x", count: RoomRemote.partSize * (RoomRemote.maxParts + 3)))
        #expect(huge.count == RoomRemote.maxParts && huge.last!.hasSuffix("too long for the room]"))
    }

    @Test func invitationLifecycleOnBothMacs() throws {
        let host = try DatabaseQueue(), guest = try DatabaseQueue()
        try AgtSchema.migrator.migrate(host)
        try AgtSchema.migrator.migrate(guest)
        let t0: Int64 = 1_000_000_000

        try host.write { try RoomRemote.saveInvite($0, .init(id: Self.invite, roomID: "r1", bus: "espace-e", handle: "victor", status: .pending,
                                                             sessionTitle: nil, createdAt: t0, answeredAt: nil)) }
        #expect(try guest.write { try RoomRemote.receiveInvitation($0, id: Self.invite, bus: "espace-e", owner: "nina", subject: "S", now: t0) })
        #expect(try !guest.write { try RoomRemote.receiveInvitation($0, id: Self.invite, bus: "espace-e", owner: "nina", subject: "S", now: t0) })

        // Before agreement: the question gets an explicit refusal (the host does not wait for nothing).
        let early = try guest.read { try RoomRemote.decide($0, id: Self.invite, bus: "espace-e", from: "nina", sentAt: t0, now: t0 + 1000) }
        guard case .refuse = early else { Issue.record("attendu : refus, obtenu \(early)"); return }
        // Another team member, or a question that is too old: ignored.
        #expect(try guest.read { try RoomRemote.decide($0, id: Self.invite, bus: "espace-e", from: "bob", sentAt: t0, now: t0 + 1000) } == .ignore)

        _ = try guest.write { try RoomRemote.accept($0, id: Self.invite, session: "sess-v", maxUSD: 1.0, now: t0 + 2000) }
        #expect(throws: AgtError.self) { try guest.write { try RoomRemote.accept($0, id: Self.invite, session: "sess-v", maxUSD: 1.0) } }
        // The agreement is recorded on the host's side only if it comes from the invited colleague.
        #expect(try host.write { try RoomRemote.answer($0, invite: Self.invite, bus: "espace-e", from: "bob", verb: .accept, sessionTitle: "x") } == nil)
        let accepted = try host.write { try RoomRemote.answer($0, invite: Self.invite, bus: "espace-e", from: "victor", verb: .accept, sessionTitle: "API") }
        #expect(accepted?.status == .accepted && accepted?.sessionTitle == "API")

        let ok = try guest.read { try RoomRemote.decide($0, id: Self.invite, bus: "espace-e", from: "nina", sentAt: t0 + 3000, now: t0 + 4000) }
        #expect(ok == .answer(session: "sess-v", maxUSD: 1.0))
        #expect(try guest.read { try RoomRemote.decide($0, id: Self.invite, bus: "espace-e", from: "nina", sentAt: t0, now: t0 + RoomRemote.staleQuestionMs + 1) } == .ignore)

        // The colleague's cap bounds the room.
        try guest.write { try RoomRemote.charge($0, id: Self.invite, costUSD: 0.97) }
        let capped = try guest.read { try RoomRemote.decide($0, id: Self.invite, bus: "espace-e", from: "nina", sentAt: t0 + 5000, now: t0 + 6000) }
        guard case .refuse(let why) = capped, why.contains("cap") else { Issue.record("attendu : plafond, obtenu \(capped)"); return }
        #expect(try guest.read { try RoomRemote.guest($0, id: Self.invite) }?.questions == 1)

        // Removal, then closing the room changes nothing more on the invitee's side.
        let (g, verb) = try guest.write { try RoomRemote.decline($0, id: Self.invite) }
        #expect(g.status == .left && verb == .removal)
        #expect(try host.write { try RoomRemote.answer($0, invite: Self.invite, bus: "espace-e", from: "victor", verb: .removal, sessionTitle: nil) }?.status == .left)
        #expect(try host.write { try RoomRemote.closeInvites($0, room: "r1") }.isEmpty)
        #expect(try !guest.write { try RoomRemote.closeGuest($0, id: Self.invite, from: "nina", bus: "espace-e") })
    }

    @Test func roomForksStayInTheirScope() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let mine = try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c", now: 10) }
        let room = try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c", scope: "salle:\(Self.invite)", now: 20) }
        #expect(room.new && room.id != mine.id)
        #expect(try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c", now: 30) }.id == mine.id)
        #expect(try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c", scope: "salle:\(Self.invite)", now: 40) }.id == room.id)
    }

    @Test func theAnimatorAsksColleaguesThroughTheCommandAndTheThreadShowsIt() {
        let parts = [Room.Participant(sessionID: "aaaa1111-0000", name: "API", address: "uds:/tmp/s", cwd: "/r"),
                     Room.Participant.remote(bus: "espace-e", handle: "victor")]
        #expect(parts[1].remote?.handle == "victor" && parts[1].answersByCommand && !parts[1].answersByAsk)
        let prompt = Rooms.prompt(subject: "Schéma", participants: parts, maxRounds: 2)
        #expect(prompt.contains("`agco ask @victor '<message>'`") && prompt.contains("délai de 10 minutes") && prompt.contains("collègues"))
        let room = Room(id: "r", subject: "Schéma", animatorSessionID: "anim", configDir: "/c", cwd: "/r", participants: parts, maxRounds: 2, createdAt: 0)
        #expect(Rooms.launchCommand(room, promptFile: "/tmp/consigne.txt").contains("--allowedTools 'Bash(agco ask:*)'"))
        #expect(Rooms.askCommand("agco ask @victor 'Ton avis ?'", participants: parts)?.name == "victor (colleague)")
        #expect(Rooms.askCommand("agco ask @bob 'x'", participants: parts) == nil)
        // Transcript of a room opened by an earlier version.
        #expect(Rooms.askCommand("agco demander @victor 'Ton avis ?'", participants: parts)?.name == "victor (colleague)")
    }
}
