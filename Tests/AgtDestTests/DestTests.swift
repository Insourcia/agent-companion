import AgtCore
import AgtDest
import AgtLLM
import Foundation
import GRDB
import Testing

/// Recording transport: canned responses, no network call.
final class Recorder: @unchecked Sendable {
    var calls: [(method: String, path: String, body: [String: Any])] = []
    var respond: (String, String) -> (Int, String) = { _, _ in (200, "{}") }

    func transport() -> DestinationService.Transport {
        { [self] m, u, _, b in
            let body = b.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            calls.append((m, u.path, body))
            let (st, text) = respond(m, u.path)
            return Curl.Response(status: st, data: Data(text.utf8))
        }
    }
}

struct Fixture {
    let pool: DatabasePool
    let svc: DestinationService
    let rec = Recorder()
    let sid = "bbbbbbbb-1111-2222-3333-444444444444"
    let vault: URL

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agco-dest-\(UUID().uuidString)")
        pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: tmp))
        vault = tmp.appendingPathComponent("Coffre")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let sid = self.sid
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/prof-essai', 'essai')")
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, '/tmp/projet-essai')")
            try db.execute(sql: "INSERT INTO sessions(id, project_id, started_at, last_message_at, message_count) VALUES(?, 1, 1, 2, 4)", arguments: [sid])
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value) VALUES(?, 'title', 'Migration du flamant')", arguments: [sid])
            try db.execute(sql: "INSERT INTO open_points(session_id, text, origin) VALUES(?, 'écrire les tests', 'machine'), (?, 'pousser la branche', 'user')",
                           arguments: [sid, sid])
        }
        svc = DestinationService(db: pool, keys: KeyStore(service: "agco-tests-inexistant"))
        svc.token = { d in d == .obsidian ? nil : "jeton-\(d.rawValue)" }
        svc.transport = rec.transport()
        svc.drafter = { _, _ in
            Draft(title: "Migrer un flamant", body: "## Concepts\n- le flamant", tags: ["Swift", "migration"])
        }
        for d in Destination.allCases { try svc.setSetting("dest.\(d.rawValue).enabled", .bool(true)) }
        try svc.setSetting("dest.obsidian.vault", .string(vault.path))
        try svc.setSetting("dest.obsidian.folder", .string("Claude Code"))
        try svc.setSetting("dest.notion.database_id", .string("db1"))
    }

    func state(_ d: Destination) throws -> JSONValue? {
        try svc.status(session: sid).arrayValue?.first { $0["destination"]?.stringValue == d.rawValue }
    }
}

@Suite struct DestTests {
    @Test func markdownBecomesNotionBlocks() {
        let b = NotionMarkdown.blocks("# Bilan\n\nUn **gras** et `code` et [lien](https://x.y).\nsuite\n\n- puce\n1. un\n> cité\n---\n```sh\nls -l\n```")
        #expect(b.map { $0["type"] as? String } == ["heading_1", "paragraph", "bulleted_list_item", "numbered_list_item", "quote", "divider", "code"])
        let rich = ((b[1]["paragraph"] as? [String: Any])?["rich_text"] as? [[String: Any]]) ?? []
        #expect(rich.count == 7)
        #expect((rich[1]["annotations"] as? [String: Bool])?["bold"] == true)
        #expect(((rich[5]["text"] as? [String: Any])?["link"] as? [String: String])?["url"] == "https://x.y")
        #expect(((rich[6]["text"] as? [String: Any])?["content"] as? String) == ". suite", "lignes d'un paragraphe jointes")
        #expect(((b[6]["code"] as? [String: Any])?["language"] as? String) == "shell")
        #expect(NotionMarkdown.richTextChunks(String(repeating: "a", count: 4000)).count == 3)
    }

    @Test func obsidianWritesTheNoteAndRewritesTheSameFile() throws {
        let f = try Fixture()
        // A file with the same name, written by someone else, is never overwritten.
        let dir = f.vault.appendingPathComponent("Claude Code")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "à moi".write(to: dir.appendingPathComponent("Migrer un flamant.md"), atomically: true, encoding: .utf8)
        let r = try f.svc.send(session: f.sid, .obsidian)
        #expect(r["external_id"]?.stringValue == "Claude Code/Migrer un flamant (2).md")
        #expect(r["url"]?.stringValue?.hasPrefix("obsidian://open?vault=Coffre&file=Claude%20Code/Migrer%20un%20flamant%20(2)") == true)
        let text = try String(contentsOf: dir.appendingPathComponent("Migrer un flamant (2).md"), encoding: .utf8)
        #expect(text.hasPrefix("---\ntitle: \"Migrer un flamant\"\ndate: "))
        #expect(text.contains("tags:\n  - swift\n  - migration\n") && text.contains("session: \"\(f.sid)\""))
        #expect(text.contains("# Migrer un flamant\n\n## Concepts"))
        #expect(try String(contentsOf: dir.appendingPathComponent("Migrer un flamant.md"), encoding: .utf8) == "à moi")
        // Sent again with another title: same file.
        try f.svc.send(session: f.sid, .obsidian, draft: Draft(title: "Autre titre", body: "corps 2"))
        let again = try String(contentsOf: dir.appendingPathComponent("Migrer un flamant (2).md"), encoding: .utf8)
        #expect(again.contains("title: \"Autre titre\"") && again.contains("corps 2"))
        #expect(try f.svc.test(.obsidian) == "vault “Coffre”")
    }

    @Test func notionNeedsARetrospectiveThenReplacesThePageBody() throws {
        let f = try Fixture()
        #expect(throws: DestFailure.self) { try f.svc.send(session: f.sid, .notion) }
        #expect(try f.state(.notion)?["ready"]?.boolValue == false)
        func addRetro(_ body: String) throws {
            try f.pool.write { try $0.execute(sql: "INSERT INTO analysis_results(kind, scope, body_markdown, created_at) VALUES('retrospective', ?, ?, 1)",
                                              arguments: ["[\"\(f.sid)\"]", body]) }
        }
        try addRetro("## Résumé\n- fait")
        f.rec.respond = { m, p in
            if p.hasSuffix("/query") { return (200, #"{"results":[{"id":"page1","url":"https://www.notion.so/page1"}]}"#) }
            if m == "GET" { return (200, #"{"results":[{"id":"vieux1"}],"has_more":false}"#) }
            return (200, "{}")
        }
        let r = try f.svc.send(session: f.sid, .notion)
        #expect(r["url"]?.stringValue == "https://www.notion.so/page1")
        #expect(f.rec.calls.map { "\($0.method) \($0.path)" } == [
            "POST /v1/databases/db1/query", "PATCH /v1/pages/page1", "GET /v1/blocks/page1/children",
            "DELETE /v1/blocks/vieux1", "PATCH /v1/blocks/page1/children"])
        let filter = f.rec.calls[0].body["filter"] as? [String: Any]
        #expect(filter?["property"] as? String == "Session ID")
        let props = f.rec.calls[1].body["properties"] as? [String: Any]
        #expect(props?["Retrospective"] != nil)
        #expect((f.rec.calls[4].body["children"] as? [[String: Any]])?.count == 2)
        #expect(try f.state(.notion)?["changed"]?.boolValue == false)
        try addRetro("## Résumé\n- fait, puis refait")
        #expect(try f.state(.notion)?["changed"]?.boolValue == true)
    }

    @Test func journalMirrorPatchesTheSummarizerColumnsOnlyWhenChanged() throws {
        let f = try Fixture()
        f.rec.respond = { m, p in p.hasSuffix("/query") ? (200, #"{"results":[{"id":"page1"}]}"#) : (200, "{}") }
        #expect(try f.svc.syncJournal(session: f.sid) == "désactivé")
        try f.svc.setSetting("dest.notion.journal_sync", .bool(true))
        try f.pool.write { try $0.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value, user_value) VALUES(?, 'summary', 'généré', 'corrigé à la main')", arguments: [f.sid]) }
        #expect(try f.svc.syncJournal(session: f.sid) == "mis à jour")
        let patch = try #require(f.rec.calls.last)
        #expect(patch.method == "PATCH" && patch.path.hasSuffix("/pages/page1"))
        let props = try #require(patch.body["properties"] as? [String: Any])
        #expect(Set(props.keys) == ["Title", "Summary", "Open items"])
        let text = { (k: String) in (((props[k] as? [String: Any])?["rich_text"] as? [[String: Any]])?.first?["text"] as? [String: Any])?["content"] as? String }
        #expect(text("Summary") == "corrigé à la main", "la couche utilisateur gagne")
        #expect(text("Open items") == "- écrire les tests\n- pousser la branche")
        let n = f.rec.calls.count
        #expect(try f.svc.syncJournal(session: f.sid) == "inchangé")
        #expect(f.rec.calls.count == n, "aucun appel quand rien n'a changé")
        f.rec.respond = { _, _ in (200, #"{"results":[]}"#) }
        try f.pool.write { try $0.execute(sql: "UPDATE open_points SET done=1") }
        #expect(try f.svc.syncJournal(session: f.sid) == "pas de ligne")
    }

    @Test func layoutMirrorPatchesPositionsOnlyWhenTheyMove() throws {
        let f = try Fixture()
        f.rec.respond = { _, p in p.hasSuffix("/query") ? (200, #"{"results":[{"id":"page9"}]}"#) : (200, "{}") }
        f.svc.loggerStateDir = URL(fileURLWithPath: "/nonexistent")
        let pane = DestinationService.PanePosition(session: f.sid, window: 1, tab: 4, pane: 0, status: "idle")
        #expect(f.svc.syncLayout([pane]) == 0, "désactivé par défaut")
        try f.svc.setSetting("dest.notion.layout_sync", .bool(true))
        let t0 = Date()
        #expect(f.svc.syncLayout([pane], now: t0) == 1)
        let props = try #require(f.rec.calls.last?.body["properties"] as? [String: Any])
        #expect((props["Tab #"] as? [String: Int])?["number"] == 4)
        #expect(((props["Claude status"] as? [String: Any])?["select"] as? [String: String])?["name"] == "idle")
        #expect(f.svc.syncLayout([pane], now: t0.addingTimeInterval(60)) == 0, "rien n'a bougé")
        var busy = pane; busy.status = "busy"
        #expect(f.svc.syncLayout([busy], now: t0.addingTimeInterval(120)) == 0, "statut seul : au plus toutes les 5 min")
        #expect(f.svc.syncLayout([busy], now: t0.addingTimeInterval(400)) == 1)
        var moved = busy; moved.tab = 5
        #expect(f.svc.syncLayout([moved], now: t0.addingTimeInterval(410)) == 1, "un déplacement part aussitôt")
        #expect(f.rec.calls.filter { $0.path.hasSuffix("/query") }.count == 1, "page cherchée une seule fois")
    }

    @Test func obsidianFolderCanBeChosenPerNote() throws {
        let f = try Fixture()
        let r = try f.svc.send(session: f.sid, .obsidian, draft: Draft(title: "Rangée ailleurs", body: "corps", tags: ["a"]), folder: "Perso/IT/Notes")
        #expect(r["external_id"]?.stringValue == "Perso/IT/Notes/Rangée ailleurs.md")
        #expect(FileManager.default.fileExists(atPath: f.vault.appendingPathComponent("Perso/IT/Notes/Rangée ailleurs.md").path))
        let again = try f.svc.send(session: f.sid, .obsidian, draft: Draft(title: "Autre sujet", body: "b", tags: []), folder: "Perso/IT/Notes", fresh: true)
        #expect(again["external_id"]?.stringValue == "Perso/IT/Notes/Autre sujet.md")
        #expect(FileManager.default.fileExists(atPath: f.vault.appendingPathComponent("Perso/IT/Notes/Rangée ailleurs.md").path), "la première note reste")
        let f2 = try Fixture()
        #expect(throws: DestFailure.self) { try f2.svc.send(session: f2.sid, .obsidian, draft: Draft(title: "x", body: "y", tags: []), folder: "../hors") }
    }

    @Test func disabledOrIncompleteDestinationRefuses() throws {
        let f = try Fixture()
        try f.svc.setSetting("dest.obsidian.enabled", .bool(false))
        #expect { try f.svc.send(session: f.sid, .obsidian) } throws: { ($0 as? DestFailure)?.message.contains("disabled") == true }
        f.svc.token = { _ in nil }
        #expect(f.svc.missing(.notion) == ["token"])
        try f.svc.setSetting("dest.notion.database_id", .string(""))
        #expect(f.svc.missing(.notion) == ["token", "database"])
        #expect(f.rec.calls.isEmpty)
    }

    @Test func notionImportReadsLoggerEnvWithoutPrintingTheToken() throws {
        let f = try Fixture()
        let env = FileManager.default.temporaryDirectory.appendingPathComponent("logger-\(UUID().uuidString).env")
        try "# essai\nNOTION_TOKEN=\"secret-essai\"\nNOTION_DB_ID=abc123\nOPENROUTER_MODEL=x\n".write(to: env, atomically: true, encoding: .utf8)
        let service = "agco-tests-dest-\(UUID().uuidString)"
        let svc = DestinationService(db: f.pool, keys: KeyStore(service: service))
        let msg = try svc.importNotion(from: env.path)
        defer { try? svc.keys.deleteKey(for: "notion") }
        #expect(!msg.contains("secret-essai"))
        #expect(svc.keys.key(for: "notion") == "secret-essai")
        #expect(svc.setting("dest.notion.database_id")?.stringValue == "abc123")
    }

    /// The keychain services follow `AgtIdentity.keychainFamilies` (gap 98, plus borrowed account tokens).
    @Test func keychainServicesAreTheMigratedFamilies() {
        #expect([Space.keychainService, KeyStore.defaultService, DestinationService.keychainService,
                 AgtIdentity.keychainService("account-loans")]
            == AgtIdentity.keychainFamilies.map { AgtIdentity.keychainService($0) })
        #expect(Space.keychainService == "app.agentcompanion.espace")
    }
}
