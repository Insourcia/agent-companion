import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Two copies of one session that each went on: what Claude Code resumes must hold both parts. The cases are the ones
/// found on a real Mac (2026-12-24: 7 sessions out of 61 with several copies).
@Suite(.serialized) struct CopyJoinTests {
    static let sid = "dddddddd-4444-4444-8444-444444444444"

    /// Lines written the way Claude Code does: `parentUuid` first, times in order.
    static func line(_ uuid: String, _ parent: String?, _ minute: Int, _ type: String, _ content: String, model: String? = nil, extra: String = "") -> Data {
        let p = parent.map { "\"\($0)\"" } ?? "null"
        let m = model.map { "\"model\":\"\($0)\"," } ?? ""
        return Data("""
            {"parentUuid":\(p),"isSidechain":false,\(extra)"type":"\(type)","message":{\(m)"role":"\(type)","content":\(content)},\
            "uuid":"\(uuid)","timestamp":"2026-12-24T10:\(String(format: "%02d", minute)):00.000Z","sessionId":"\(sid)","cwd":"/tmp/x"}
            """.utf8)
    }
    static func user(_ u: String, _ p: String?, _ t: Int) -> Data { line(u, p, t, "user", "\"prompt \(u)\"") }
    static func agent(_ u: String, _ p: String, _ t: Int, model: String = "claude-opus-5-6") -> Data {
        line(u, p, t, "assistant", "[{\"type\":\"text\",\"text\":\"answer \(u)\"}]", model: model)
    }
    static func call(_ u: String, _ p: String, _ t: Int, id: String) -> Data {
        line(u, p, t, "assistant", "[{\"type\":\"tool_use\",\"id\":\"\(id)\",\"name\":\"Bash\",\"input\":{\"command\":\"agco move\"}}]", model: "claude-opus-5-6")
    }
    static func result(_ u: String, _ p: String, _ t: Int, id: String, _ text: String, error: Bool = false) -> Data {
        line(u, p, t, "user", "[{\"type\":\"tool_result\",\"tool_use_id\":\"\(id)\",\"is_error\":\(error),\"content\":\"\(text)\"}]")
    }
    static func meta(_ type: String, _ value: String) -> Data { Data("{\"type\":\"\(type)\",\"value\":\"\(value)\"}".utf8) }
    static func boundary(_ u: String, after p: String, _ t: Int) -> Data {
        Data("""
            {"parentUuid":null,"logicalParentUuid":"\(p)","isSidechain":false,"type":"system","subtype":"compact_boundary","uuid":"\(u)",\
            "timestamp":"2026-12-24T10:\(String(format: "%02d", t)):00.000Z","sessionId":"\(sid)"}
            """.utf8)
    }

    /// Messages of the conversation `--resume` would load, in order.
    static func resumed(_ lines: [Data]) -> [String] {
        SessionMerge.activeChain(lines.compactMap(CopyJoin.object)).compactMap { $0["uuid"] as? String }
    }
    static func common(_ a: [Data], _ b: [Data]) -> Int { zip(a, b).prefix { $0 == $1 }.count }
    /// Joined in both directions: the order of the arguments must not matter.
    static func join(_ a: [Data], _ b: [Data]) throws -> CopyJoin.Joined {
        let one = try CopyJoin.join(a, b, common: common(a, b)), two = try CopyJoin.join(b, a, common: common(a, b))
        #expect(one.lines == two.lines && one.unseen == two.unseen)
        // Nothing is lost, nothing is doubled, no message has two answers for one call.
        let uuids = one.lines.compactMap { CopyJoin.object($0)?["uuid"] as? String }
        let all = Set((a + b).compactMap { CopyJoin.object($0)?["uuid"] as? String })
        #expect(uuids.count == Set(uuids).count && Set(uuids) == all)
        return one
    }

    let base = [user("u1", nil, 1), agent("a1", "u1", 2)]

    @Test func newestPartFollowsTheOlderOne() throws {
        let a = base + [Self.user("u2", "a1", 3), Self.agent("a2", "u2", 4), Self.meta("custom-title", "old name")]
        let b = base + [Self.meta("mode", "x"), Self.user("v2", "a1", 10), Self.agent("b2", "v2", 11), Self.meta("custom-title", "new name")]
        let j = try Self.join(a, b)
        #expect(Self.resumed(j.lines) == ["u1", "a1", "u2", "a2", "v2", "b2"] && j.unseen == 0)
        // The older copy is untouched, and the last value written wins.
        #expect(Array(j.lines.prefix(a.count)) == a && j.lines.last == Self.meta("custom-title", "new name"))
        // Only the parent changed in the attached line.
        #expect(String(decoding: j.lines[a.count + 1], as: UTF8.self)
            == String(decoding: Self.user("v2", "a1", 10), as: UTF8.self).replacingOccurrences(of: "\"parentUuid\":\"a1\"", with: "\"parentUuid\":\"a2\""))
    }

    /// `agco move` run by the session itself: the real result in one copy, the stand-in and the rest in the other.
    @Test func standInForAnInterruptedCallIsLeftAside() throws {
        let start = base + [Self.call("c1", "a1", 3, id: "t1")]
        let left = start + [Self.result("r1", "c1", 4, id: "t1", "copied"), Self.agent("e1", "r1", 5)]
        let resumed = start + [Self.result("s1", "c1", 6, id: "t1", "interrupted", error: true), Self.agent("n1", "s1", 6, model: "<synthetic>"),
                               Self.user("u2", "n1", 7), Self.agent("a2", "u2", 8)]
        let j = try Self.join(left, resumed)
        #expect(Self.resumed(j.lines) == ["u1", "a1", "c1", "r1", "e1", "u2", "a2"] && j.unseen == 0)
    }

    /// Same start, but the user went back to the first copy later on.
    @Test func endOfTheCommonTurnComesFirst() throws {
        let start = base + [Self.call("c1", "a1", 3, id: "t1")]
        let resumed = start + [Self.result("s1", "c1", 6, id: "t1", "interrupted", error: true), Self.agent("n1", "s1", 6, model: "<synthetic>"),
                               Self.user("u2", "n1", 7), Self.agent("a2", "u2", 8)]
        let back = start + [Self.result("r1", "c1", 4, id: "t1", "copied"), Self.agent("e1", "r1", 5), Self.user("v2", "e1", 20), Self.agent("b2", "v2", 21)]
        let j = try Self.join(resumed, back)
        #expect(Self.resumed(j.lines) == ["u1", "a1", "c1", "r1", "e1", "u2", "a2", "v2", "b2"] && j.unseen == 0)
        // Compacted since: the agent only reads what follows its summary, and that is said.
        let compacted = back + [Self.boundary("k1", after: "b2", 22), Self.line("k2", "k1", 22, "user", "\"summary\"", extra: "\"isCompactSummary\":true,"),
                                Self.user("v3", "k2", 23)]
        let c = try Self.join(resumed, compacted)
        #expect(Self.resumed(c.lines) == ["k1", "k2", "v3"] && c.unseen == 4)
    }

    /// The only thing after the fork is a compaction: it follows the other copy, by its logical link.
    @Test func compactionRightAfterTheFork() throws {
        let a = base + [Self.user("u2", "a1", 3), Self.agent("a2", "u2", 4)]
        let b = base + [Self.boundary("k1", after: "a1", 10), Self.line("k2", "k1", 10, "user", "\"summary\"", extra: "\"isCompactSummary\":true,"), Self.agent("b2", "k2", 11)]
        let j = try Self.join(a, b)
        let k = try #require(j.lines.compactMap(CopyJoin.object).first { $0["uuid"] as? String == "k1" })
        #expect(k["logicalParentUuid"] as? String == "a2" && k["parentUuid"] is NSNull)
        #expect(Self.resumed(j.lines) == ["k1", "k2", "b2"] && j.unseen == 2)
    }

    /// A first line that differs, then the same messages: they are recognised by their identifier.
    @Test func sameMessagesUnderAnotherFirstLine() throws {
        let a = [Self.meta("owner", "one")] + base + [Self.user("u2", "a1", 3), Self.agent("a2", "u2", 4)]
        let b = [Self.meta("owner", "two")] + base + [Self.user("v2", "a1", 10)]
        #expect(Self.resumed(try Self.join(a, b).lines) == ["u1", "a1", "u2", "a2", "v2"])
    }

    /// One side only wrote metadata, or a call cut short: the other one goes on, nothing to attach.
    @Test func sideWithoutAConversationOfItsOwn() throws {
        let a = base + [Self.meta("cost-state", "1")], b = base + [Self.user("u2", "a1", 3), Self.agent("a2", "u2", 4)]
        #expect(Self.resumed(try Self.join(a, b).lines) == ["u1", "a1", "u2", "a2"])
        let cut = base + [Self.user("w2", "a1", 2), Self.call("w3", "w2", 2, id: "t9")]
        // A call without a result cannot be followed by a prompt: the next part comes after the prompt before it.
        #expect(Self.resumed(try Self.join(cut, b).lines) == ["u1", "a1", "w2", "u2", "a2"])
    }

    @Test func bothCopiesFinishedTheSameTurn() throws {
        let start = base + [Self.call("c1", "a1", 3, id: "t1")]
        let a = start + [Self.result("r1", "c1", 4, id: "t1", "done"), Self.agent("e1", "r1", 5)]
        let b = start + [Self.result("r2", "c1", 6, id: "t1", "done too"), Self.agent("e2", "r2", 7), Self.user("u2", "e2", 8)]
        let j = try Self.join(a, b)
        #expect(Self.resumed(j.lines) == ["u1", "a1", "c1", "r1", "e1", "u2"] && j.unseen == 2)
    }

    @Test func movingWritesBothFilesAndTheirIndexFollows() throws {
        let sb = try LSandbox()
        func put(_ profile: String, _ lines: [Data], end: String = "\n") throws {
            try sb.write(profile, Self.sid, [lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + end])
        }
        let a = base + [Self.user("u2", "a1", 3), Self.agent("a2", "u2", 4)]
        let b = base + [Self.user("v2", "a1", 10), Self.agent("b2", "v2", 11), Self.user("v3", "b2", 12), Self.agent("b3", "v3", 13)]
        try put("p1", a)
        // A last line cut off by a killed process is not carried over.
        try put("p2", b, end: "\n{\"type\":\"us")
        try sb.ingester.fullScan()
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state='diverged'") == 1)

        let r = try sb.transfer.move(Self.sid, to: "p2")
        #expect(r.action == "fusion" && r.note == nil)
        let one = try Data(contentsOf: sb.file("p1", Self.sid)), two = try Data(contentsOf: sb.file("p2", Self.sid))
        #expect(one == two)
        #expect(Self.resumed(try sb.transfer.lines(sb.file("p2", Self.sid).path)) == ["u1", "a1", "u2", "a2", "v2", "b2", "v3", "b3"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: sb.dir("p2").path) == ["\(Self.sid).jsonl"], "no temporary file left")
        #expect(try FileManager.default.attributesOfItem(atPath: sb.file("p2", Self.sid).path)[.posixPermissions] as? Int == 0o600)

        // The index knows both copies are the same, where each message is now, and what it follows.
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state='identical'") == 2)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='v2' AND parent_uuid='a2'") == 1)
        let offsets = try sb.pool.read { try Row.fetchAll($0, sql: "SELECT uuid, byte_offset FROM messages") }
        #expect(offsets.count == 8)
        for o in offsets {
            let from: Int = o["byte_offset"], uuid: String = o["uuid"]
            #expect(String(decoding: two[from...].prefix { $0 != 0x0A }, as: UTF8.self).contains("\"uuid\":\"\(uuid)\""))
        }
        #expect(try sb.transfer.move(Self.sid, to: "p2").action == "identique")
    }
}
