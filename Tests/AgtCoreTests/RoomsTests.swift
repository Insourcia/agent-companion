@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Rooms: thread read back from the host's transcript, in the format observed on 23/11 with three sessions.
struct RoomsTests {
    let room = Room(id: "r1", subject: "Partage de docs/ecarts-spec.md", animatorSessionID: "aaaa", configDir: "/tmp/c2", cwd: "/tmp",
                    participants: [.init(sessionID: "s1", name: "RJ · Interface", address: "uds:/tmp/cc-socks/101.sock", cwd: "/p"),
                                   .init(sessionID: "s2", name: "RJ · Quotas", address: "uds:/tmp/cc-socks/202.sock", cwd: "/p")],
                    maxRounds: 2, createdAt: 1)

    func line(_ o: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self)
    }

    @Test func theAnimatorOpensInTheChosenFolderElseTheFirstParticipantFolderThatExists() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agt-salle-\(UUID().uuidString)")
        let a = tmp.appendingPathComponent("a"), b = tmp.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try Data().write(to: tmp.appendingPathComponent("fichier"))
        defer { try? FileManager.default.removeItem(at: tmp) }
        let parts: [Room.Participant] = [.init(sessionID: "s0", name: "disparue", address: "x", cwd: tmp.appendingPathComponent("absent").path),
                                         .init(sessionID: "s1", name: "A", address: "x", cwd: a.path),
                                         .init(sessionID: "s2", name: "B", address: "x", cwd: b.path)]
        // No choice: the first participant whose folder exists, not simply the first one.
        #expect(try Rooms.animatorDirectory(chosen: nil, participants: parts) == a.path)
        #expect(try Rooms.animatorDirectory(chosen: "  ", participants: parts) == a.path)
        #expect(try Rooms.animatorDirectory(chosen: nil, participants: [], home: "/maison") == "/maison")
        // Choice: it wins, even outside the participants' folders.
        #expect(try Rooms.animatorDirectory(chosen: b.path, participants: parts) == b.standardizedFileURL.path)
        #expect(try Rooms.animatorDirectory(chosen: tmp.path + "/a/../b", participants: parts) == b.standardizedFileURL.path)
        // A choice that does not exist, or is a file, is rejected rather than silently replaced.
        #expect(throws: AgtError.self) { try Rooms.animatorDirectory(chosen: tmp.path + "/absent", participants: parts) }
        #expect(throws: AgtError.self) { try Rooms.animatorDirectory(chosen: tmp.path + "/fichier", participants: parts) }
    }

    @Test func theThreadIsReadFromTheAnimatorTranscript() {
        let jsonl = [
            line(["type": "user", "timestamp": "t0", "message": ["role": "user", "content": "Tu animes une salle…"]]),
            line(["type": "assistant", "timestamp": "t1", "message": ["role": "assistant", "content": [
                ["type": "text", "text": "J'ouvre la salle."],
                ["type": "tool_use", "name": "SendMessage", "input": ["to": "uds:/tmp/cc-socks/101.sock", "message": "Qui garde ecarts-spec.md ?"]],
            ]]]),
            line(["type": "user", "timestamp": "t2", "message": ["role": "user", "content":
                "Another Claude session sent a message:\n<cross-session-message from=\"uds:/tmp/cc-socks/101.sock\" from-name=\"RJ · Interface (renommée)\" from-mode=\"bypass\">\nMoi, numéros 91 et 92.\n</cross-session-message>"]]),
            line(["type": "user", "timestamp": "t3", "message": ["role": "user", "content": [["type": "tool_result", "content": "ok"]]]]),
            line(["type": "assistant", "isSidechain": true, "message": ["role": "assistant", "content": [["type": "text", "text": "sous-agent"]]]]),
            line(["type": "queue-operation", "operation": "enqueue", "content": "<cross-session-message from=\"uds:/tmp/cc-socks/202.sock\">Plus tard.</cross-session-message>"]),
            line(["type": "attachment", "timestamp": "t3b", "attachment": ["type": "queued_command", "prompt":
                "<cross-session-message from=\"uds:/tmp/cc-socks/202.sock\" from-name=\"RJ · Quotas\" from-mode=\"prompting\">\nPlus tard.\n</cross-session-message>"]]),
            line(["type": "user", "timestamp": "t4", "message": ["role": "user", "content": "Arrête-toi après ce tour."]]),
        ].joined(separator: "\n")

        let t = Rooms.thread(jsonl: jsonl, room: room)
        #expect(t.map(\.kind) == [.brief, .animator, .send, .reception, .reception, .user])
        #expect(t[4].from == "RJ · Quotas" && t[4].text == "Plus tard.")
        #expect(t[2].to == "RJ · Interface")
        #expect(t[2].text == "Qui garde ecarts-spec.md ?")
        // The room's name stays the one it was opened with, even if the session has been renamed since.
        #expect(t[3].from == "RJ · Interface")
        #expect(t[3].text == "Moi, numéros 91 et 92.")
        #expect(t[3].ts == "t2")
    }

    @Test func aMessageFromAnUnknownSessionKeepsItsOwnName() throws {
        let m = try #require(Rooms.crossSession(#"<cross-session-message from="uds:/tmp/cc-socks/9.sock" from-name="Autre">Bonjour</cross-session-message>"#))
        #expect(m.from == "uds:/tmp/cc-socks/9.sock")
        #expect(m.name == "Autre")
        #expect(m.body == "Bonjour")
        #expect(Rooms.crossSession("texte ordinaire") == nil)
    }

    @Test func thePromptAddressesEachParticipantBySocketAndCapsTheRounds() {
        let p = Rooms.prompt(subject: room.subject, participants: room.participants, maxRounds: 2)
        #expect(p.contains("`uds:/tmp/cc-socks/101.sock`"))
        #expect(p.contains("`uds:/tmp/cc-socks/202.sock`"))
        #expect(p.contains("2 tours au plus"))
        #expect(!p.contains("Budget"))
        #expect(Rooms.prompt(subject: "s", participants: room.participants, maxRounds: 2, maxUSD: 1.5).contains("Budget : 1.50 $"))
        let cmd = Rooms.launchCommand(room, promptFile: "/tmp/consigne.txt")
        #expect(cmd.contains("--session-id aaaa"))
        #expect(cmd.contains("CLAUDE_CONFIG_DIR=/tmp/c2 claude"))
    }

    /// A command typed into a tab being opened is cut at 1024 bytes by the terminal: the instructions go
    /// through a file, and the session name only takes the start of the topic.
    @Test func theLaunchCommandStaysShortWhateverTheSubject() throws {
        let subject = String(repeating: "Je nettoie mon Mac mini pour en faire un nœud d'essai, et j'aimerais l'avis de chacune. ", count: 12)
        var r = room
        r.subject = subject
        r.participants[0].address = "ask:s1"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agt-consigne-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = Rooms.prompt(subject: subject, participants: r.participants, maxRounds: 2)
        let file = try Rooms.writePrompt(text, roomID: r.id, in: dir)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == text)
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
        let cmd = Rooms.launchCommand(r, promptFile: file)
        #expect(cmd.utf8.count < 700, "\(cmd.utf8.count) octets")
        #expect(cmd.hasSuffix(" -- \"$(cat \(shellQuoted(file)))\""))
        #expect(!cmd.contains("Tu animes"))
        #expect(r.animatorName == "Room · Je nettoie mon Mac mini pour en faire un nœud d'essai, et…")
        #expect(Rooms.shortSubject("Sujet court\nsur deux lignes") == "Sujet court sur deux lignes")
        #expect(Rooms.shortSubject(String(repeating: "a", count: 80)) == String(repeating: "a", count: 60) + "…")
    }

    @Test func aRoomCanRunWithoutRoundLimitOrBudget() {
        let p = Rooms.prompt(subject: room.subject, participants: room.participants, maxRounds: Rooms.unlimitedRounds, maxUSD: nil)
        #expect(p.contains("Pas de nombre de tours fixé"))
        #expect(!p.contains("tours au plus"))
        #expect(!p.contains("Budget"))
        #expect(Rooms.validRounds(0))
        #expect(Rooms.validRounds(3))
        #expect(!Rooms.validRounds(-1))
    }

    @Test func roomsAreKeptInTheDatabase() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        var r = room
        r.maxUSD = 2
        try q.write { try Rooms.save($0, r) }
        let back = try q.read { try Rooms.find($0, id: "aaaa") }
        #expect(back == r)
        try q.write { try $0.execute(sql: "UPDATE rooms SET stopped_at=5, stop_reason='budget'") }
        #expect(try q.read { try Rooms.find($0, id: "r1") }?.stopReason == "budget")
    }

    @Test func theSuggestedBudgetCoversTheFirstTurnOfEverySession() {
        // Measured on 23/11: a round with two awakened participants cost $1.21.
        #expect(Rooms.suggestedBudget(participants: 2, rounds: 1) == 1.5)
        #expect(Rooms.suggestedBudget(participants: 2, rounds: 3) == 3.0)
        #expect(Rooms.suggestedBudget(participants: 6, rounds: 10) == 19.5)
    }

    @Test func aSleepingParticipantIsAskedThroughAgcoAndItsAnswerReadFromTheToolResult() {
        let r = Room(id: "r2", subject: "S", animatorSessionID: "anim", configDir: "/tmp/c2", cwd: "/tmp",
                     participants: [.init(sessionID: "s1", name: "RJ · Ouverte", address: "uds:/tmp/cc-socks/1.sock", cwd: "/p"),
                                    .init(sessionID: "6a42bb3a-ae42", name: "RJ · Endormie", address: Room.Participant.askAddress("6a42bb3a-ae42"), cwd: "/q")],
                     maxRounds: 1, createdAt: 1)
        let p = Rooms.prompt(subject: "S", participants: r.participants, maxRounds: 1)
        #expect(p.contains("`agco ask 6a42bb3a-ae42 '<message>'`"))
        #expect(p.contains("`uds:/tmp/cc-socks/1.sock`"))
        #expect(Rooms.launchCommand(r, promptFile: "/tmp/consigne.txt").contains("claude --allowedTools 'Bash(agco ask:*)' --session-id anim"))
        #expect(!Rooms.launchCommand(room, promptFile: "/tmp/consigne.txt").contains("--allowedTools"))

        let jsonl = [
            line(["type": "user", "message": ["role": "user", "content": "consigne"]]),
            line(["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "agco ask 6a42bb3a 'Qu'\\''en penses-tu ?'"]],
                ["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "ls -la"]],
            ]]]),
            line(["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t1", "content": "Plutôt d'accord.\n\n— 0,32 $ au tarif API, 5 s"],
                ["type": "tool_result", "tool_use_id": "t2", "content": "fichiers"],
            ]]]),
        ].joined(separator: "\n")
        let t = Rooms.thread(jsonl: jsonl, room: r)
        #expect(t.map(\.kind) == [.brief, .send, .reception])
        #expect(t[1].to == "RJ · Endormie" && t[1].text == "Qu'en penses-tu ?")
        #expect(t[2].from == "RJ · Endormie" && t[2].text == "Plutôt d'accord.")
    }

    @Test func shellWordsHandleQuotes() {
        #expect(Rooms.shellWords(#"agco ask ab "un \"mot\"" 'deux mots' x\ y"#) == ["agco", "ask", "ab", #"un "mot""#, "deux mots", "x y"])
    }

    @Test func theTranscriptIsFoundInAnotherProfileWhenTheHostRanThere() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("rooms-profile-\(UUID().uuidString)")
        defer { try? fm.trashItem(at: tmp, resultingItemURL: nil) }
        let roomDir = tmp.appendingPathComponent("c2/projects/-tmp"), otherDir = tmp.appendingPathComponent("c1/projects/-tmp")
        try fm.createDirectory(at: roomDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherDir, withIntermediateDirectories: true)
        var r = room
        r.configDir = tmp.appendingPathComponent("c2").path
        // The host was started by a wrapper that picked another profile: nothing under the room's profile.
        let other = otherDir.appendingPathComponent("\(r.animatorSessionID).jsonl").path
        try "{}\n{}\n".write(toFile: other, atomically: true, encoding: .utf8)
        #expect(Rooms.transcript(r) == nil)
        #expect(Rooms.transcript(r, indexed: [other, otherDir.appendingPathComponent("unrelated.jsonl").path]) == other)
        // A copy under the room's profile too (session moved back): the largest one wins.
        let own = roomDir.appendingPathComponent("\(r.animatorSessionID).jsonl").path
        try "{}\n".write(toFile: own, atomically: true, encoding: .utf8)
        #expect(Rooms.transcript(r, indexed: [other]) == other)
        #expect(Rooms.transcript(r) == own)
    }

    @Test func theAnimatorTakesThePermissionModeOfTheMessagingParticipants() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rooms-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let path = dir.appendingPathComponent("t.jsonl").path
        try (line(["type": "user", "permissionMode": "default"]) + "\n" + line(["type": "user", "permissionMode": "bypassPermissions"]) + "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
        #expect(Rooms.permissionMode(transcript: path) == "bypassPermissions")
        #expect(Rooms.permissionMode(transcript: dir.appendingPathComponent("absent").path) == nil)

        var r = room
        r.participants[0].permissionMode = "bypassPermissions"
        #expect(Rooms.launchCommand(r, promptFile: "/tmp/consigne.txt").contains("claude --permission-mode bypassPermissions --session-id"))
        r.participants[0].permissionMode = "default"
        #expect(Rooms.launchCommand(r, promptFile: "/tmp/consigne.txt").contains("--permission-mode default --session-id"))
        r.participants[0].permissionMode = nil
        #expect(!Rooms.launchCommand(r, promptFile: "/tmp/consigne.txt").contains("--permission-mode"))
        // A participant queried by agco ask does not set the mode.
        let asleep = Room.Participant(sessionID: "z", name: "Z", address: Room.Participant.askAddress("z"), cwd: nil, permissionMode: "plan")
        #expect(Rooms.animatorMode([asleep]) == nil)
    }
}

