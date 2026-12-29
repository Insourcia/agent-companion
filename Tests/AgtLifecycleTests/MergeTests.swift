import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Merge on synthetic sessions reproducing the cases of the `session-dedup` format test: two
/// compacted sources, a copy in the other profile that shares one's history then diverges, a segment
/// kept as is by compaction.
@Suite(.serialized) struct MergeTests {
    let S1 = "11111111-aaaa-4aaa-8aaa-000000000001"
    let S2 = "22222222-bbbb-4bbb-8bbb-000000000002"

    func entry(_ uuid: String, _ parent: String?, _ sid: String, _ text: String, at ts: String, cwd: String,
               type: String = "user", extra: [String: Any] = [:]) -> String {
        var o: [String: Any] = ["type": type, "uuid": uuid, "sessionId": sid, "timestamp": ts, "cwd": cwd,
                                "message": ["role": type == "assistant" ? "assistant" : "user", "content": text]]
        o["parentUuid"] = parent ?? NSNull()
        for (k, v) in extra { o[k] = v }
        return String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) + "\n"
    }

    func boundary(_ uuid: String, _ sid: String, at ts: String, cwd: String, kept: [String: String]? = nil) -> String {
        var meta: [String: Any] = ["trigger": "manual", "preTokens": 1000, "postTokens": 300]
        if let kept { meta["preservedSegment"] = kept }
        return entry(uuid, nil, sid, "Conversation compacted", at: ts, cwd: cwd, type: "system",
                     extra: ["subtype": "compact_boundary", "compactMetadata": meta])
    }

    func summary(_ uuid: String, _ parent: String, _ sid: String, _ text: String, at ts: String, cwd: String) -> String {
        entry(uuid, parent, sid, text, at: ts, cwd: cwd, extra: ["isCompactSummary": true, "isVisibleInTranscriptOnly": true])
    }

    /// S1 (p1): ALPHA-7, BRAVO-3, compacted. S2 (p1): CHARLIE-5, DELTA-9, compacted with a kept segment, then
    /// FOXTROT-4. Copy of S2 in p2, extended by ECHO-2 (same id: copy diverged between profiles).
    func fixture(_ sb: LSandbox) throws {
        let c = sb.project
        try sb.write("p1", S1, [
            entry("a1", nil, S1, "Mot de code : ALPHA-7", at: "2026-11-01T10:00:00.000Z", cwd: c),
            entry("a2", "a1", S1, "OK", at: "2026-11-01T10:00:01.000Z", cwd: c, type: "assistant"),
            entry("a3", "a2", S1, "Autre : BRAVO-3", at: "2026-11-01T10:00:02.000Z", cwd: c),
            boundary("b1", S1, at: "2026-11-01T10:01:00.000Z", cwd: c),
            summary("s1", "b1", S1, "Résumé : codes ALPHA-7 et BRAVO-3", at: "2026-11-01T10:01:01.000Z", cwd: c),
            entry("a4", "s1", S1, "Suite de S1", at: "2026-11-01T10:02:00.000Z", cwd: c),
        ])
        let shared = [
            entry("c1", nil, S2, "Mot de code : CHARLIE-5", at: "2026-11-02T10:00:00.000Z", cwd: c),
            entry("c2", "c1", S2, "OK", at: "2026-11-02T10:00:01.000Z", cwd: c, type: "assistant"),
            entry("k1", "c2", S2, "Segment gardé KEPT-1", at: "2026-11-02T10:00:02.000Z", cwd: c),
            entry("k2", "k1", S2, "Segment gardé KEPT-2", at: "2026-11-02T10:00:03.000Z", cwd: c, type: "assistant"),
            boundary("b2", S2, at: "2026-11-02T10:01:00.000Z", cwd: c, kept: ["anchorUuid": "s2", "headUuid": "k1", "tailUuid": "k2"]),
            summary("s2", "b2", S2, "Résumé : codes CHARLIE-5 et DELTA-9", at: "2026-11-02T10:01:01.000Z", cwd: c),
        ]
        try sb.write("p1", S2, shared + [entry("f1", "s2", S2, "Autre : FOXTROT-4", at: "2026-11-04T10:00:00.000Z", cwd: c)])
        try sb.write("p2", S2, shared + [entry("e1", "s2", S2, "Autre : ECHO-2", at: "2026-11-03T10:00:00.000Z", cwd: c)])
        // Tool result cited by its path in the transcript.
        let files = sb.dir("p1").appendingPathComponent("\(S1)/tool-results")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try "sortie".write(to: files.appendingPathComponent("r1.txt"), atomically: true, encoding: .utf8)
        try sb.ingester.fullScan()
    }

    func merger(_ sb: LSandbox, version: String = "9.9.9") throws -> SessionMerge {
        let fake = sb.root.appendingPathComponent("fake-claude")
        try "#!/bin/sh\necho '\(version) (Claude Code)'\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        let m = SessionMerge(transfer: sb.transfer)
        m.claudePath = { fake.path }
        return m
    }

    @Test func spliceKeepsEveryPartOnTheLoadedChain() throws {
        let sb = try LSandbox()
        try fixture(sb)
        let m = try merger(sb)
        let (pivot, ordered, notes) = try m.gather(pivot: S2, others: [S1], pivotProfile: "p1")
        #expect(notes.isEmpty)
        #expect(ordered.map(\.profile) == ["p1", "p2", "p1"])   // S1, p2 copy of S2, S2 from p1
        let (id, dest, wnotes, lost) = try m.write(pivot: pivot, ordered: ordered, name: "Sujet fusionné")
        #expect(lost.isEmpty)
        let text = SessionMerge.loadedText(dest)
        for code in ["ALPHA-7", "BRAVO-3", "CHARLIE-5", "DELTA-9", "ECHO-2", "FOXTROT-4", "KEPT-1", "KEPT-2", "Suite de S1"] {
            #expect(text.contains(code), "\(code) absent de la chaîne chargée")
        }
        let lines = SessionMerge.load(dest).lines
        // A single boundary, the first source's; no summary marked as such after it.
        #expect(lines.filter(SessionMerge.isBoundary).count == 1)
        #expect(lines.filter { ($0["isCompactSummary"] as? Bool) == true }.count == 1)
        // The history shared by both copies of S2 is written only once.
        #expect(lines.filter { ($0["uuid"] as? String) == "c1" }.count == 1)
        #expect(lines.allSatisfy { ($0["sessionId"] as? String) == id })
        #expect(lines.last?["customTitle"] as? String == "Sujet fusionné")
        #expect(wnotes.contains { $0.contains("compaction boundary removed") && $0.contains("2 kept message(s)") })
        // The pivot sets the project; the sources' files are copied over.
        #expect((dest as NSString).deletingLastPathComponent == sb.dir("p1").path)
        #expect(FileManager.default.fileExists(atPath: "\((dest as NSString).deletingPathExtension)/tool-results/r1.txt"))
    }

    @Test func runRefusesWithoutSelftestThenMergesAndTrashes() throws {
        let sb = try LSandbox()
        try fixture(sb)
        let m = try merger(sb)
        var o = SessionMerge.Options()
        o.compact = false
        o.trash = true
        o.pivotProfile = "p1"
        #expect(throws: AgtError.self) { try m.run(pivot: S2, others: [S1], options: o) }

        let plan = try m.plan(pivot: S2, others: [S1], pivotProfile: "p1")
        #expect(plan.to_trash == [S1])
        #expect(plan.problems.isEmpty)
        #expect(!plan.selftest_ok)

        try sb.pool.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('merge.selftest', ?)",
                                           arguments: [#"{"9.9.9 (rev \#(SessionMerge.selftestRev))": {"ok": true}}"#]) }
        let r = try m.run(pivot: S2, others: [S1], options: o)
        #expect(r.trashed == [S1])
        #expect(!FileManager.default.fileExists(atPath: sb.file("p1", S1).path))
        #expect(FileManager.default.fileExists(atPath: sb.file("p1", S2).path))   // the pivot stays
        #expect(FileManager.default.fileExists(atPath: r.transcript))
        #expect(try sb.count("SELECT count(*) FROM sessions WHERE id=? AND deleted_at IS NULL", [r.session]) == 1)
        #expect(r.resume_command.contains(r.session))
        // Another Claude Code version asks for the test again.
        let other = try merger(sb, version: "9.9.10")
        #expect(!other.selftestOK("9.9.10"))
    }

    @Test func singleSourceIsRefused() throws {
        let sb = try LSandbox()
        try fixture(sb)
        let m = try merger(sb)
        #expect(throws: AgtError.self) { try m.gather(pivot: S1, others: [], pivotProfile: nil) }
    }
}
