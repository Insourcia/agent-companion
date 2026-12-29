import AgtCore
@testable import AgtLLM
import Foundation
import GRDB
import Testing

/// Simulated provider (tests only, §14): returns a response or throws a failure, and counts its calls.
final class FakeProvider: LLMProvider, @unchecked Sendable {
    let handler: (LLMRequest) throws -> String
    var calls: [LLMRequest] = []
    init(_ handler: @escaping (LLMRequest) throws -> String) { self.handler = handler }
    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        calls.append(req)
        return LLMResponse(text: try handler(req), tokensIn: 100, tokensOut: 20, costUSD: link.provider == "openrouter" ? 0.0004 : nil, model: link.model)
    }
}

/// Synthetic database: a session of `n` alternating messages, never taken from a real transcript.
final class LLMSandbox {
    let paths: AgtPaths
    let pool: DatabasePool
    let engine: LLMEngine
    var providers: [ProviderKind: FakeProvider] = [:]
    let sid = "aaaaaaaa-1111-2222-3333-444444444444"

    init(messages n: Int = 6, lastAt: Int64 = nowMs() - 3_600_000) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agco-llm-\(UUID().uuidString)")
        paths = AgtPaths(supportDir: tmp)
        pool = try AgtDatabase.openWriter(paths: paths)
        engine = LLMEngine(db: pool, paths: paths, keys: KeyStore(service: "agco-tests-inexistant"))
        engine.isConfigured = { _, _ in true }
        engine.providerFactory = { [unowned self] kind, _ in
            self.providers[kind] ?? FakeProvider { _ in throw LLMFailure(.configuration, "pas de fournisseur simulé pour \(kind.rawValue)") }
        }
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/prof-essai', 'essai')")
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, '/tmp/projet-essai')")
            try db.execute(sql: "INSERT INTO sessions(id, project_id, started_at, last_message_at, message_count) VALUES(?, 1, ?, ?, ?)",
                           arguments: [sid, lastAt - Int64(n) * 60_000, lastAt, n])
        }
        try addMessages(n, from: 0, lastAt: lastAt)
    }

    func addMessages(_ n: Int, from start: Int, lastAt: Int64) throws {
        try pool.write { db in
            for i in start..<(start + n) {
                let type = i % 2 == 0 ? "user" : "assistant"
                try db.execute(sql: "INSERT INTO messages(uuid, session_id, type, ts, text) VALUES(?, ?, ?, ?, ?)",
                               arguments: ["m\(i)", sid, type, lastAt - Int64(start + n - 1 - i) * 1_000, "\(type == "user" ? "question" : "réponse") numéro \(i) sur le flamant"])
            }
            try db.execute(sql: "UPDATE sessions SET message_count=?, last_message_at=? WHERE id=?", arguments: [start + n, lastAt, sid])
        }
    }

    static let journalJSON = #"{"titre":"Migration du flamant","resume":"On migre.","journal":"- 10:00 — début","points_ouverts":["écrire les tests","pousser la branche"],"etiquettes":["swift"]}"#

    func runs() throws -> [Row] { try pool.read { try Row.fetchAll($0, sql: "SELECT * FROM llm_runs ORDER BY id") } }

    /// Waits until the tasks queued by the background pass are finished: a fixed wait is not enough
    /// when the whole suite runs in parallel.
    func waitIdle(timeout: TimeInterval = 10) {
        let end = Date().addingTimeInterval(timeout)
        while !engine.queuedSessions.isEmpty, Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    }
    func text(_ f: String) throws -> Row? { try pool.read { try Row.fetchOne($0, sql: "SELECT * FROM text_fields WHERE session_id=? AND field=?", arguments: [sid, f]) } }
    func points() throws -> [Row] { try pool.read { try Row.fetchAll($0, sql: "SELECT * FROM open_points WHERE session_id=? ORDER BY id", arguments: [sid]) } }
}

@Suite struct EngineTests {
    @Test func fallbackChainRecordsEachAttempt() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in throw LLMFailure(.key, "OpenRouter : clé refusée (401)") }
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        #expect(out.ok)
        let runs = try s.runs()
        #expect(runs.count == 2)
        #expect(runs[0]["status"] as String == "failed")
        #expect((runs[0]["failure_reason"] as String).contains("401"))
        #expect(runs[1]["status"] as String == "ok")
        #expect(runs[1]["fallback_of"] as Int64? == runs[0]["id"] as Int64)
        #expect(runs[1]["provider"] as String == "claude-p")
        #expect(runs[1]["prompt_version"] as String == "journal-3")
        #expect(runs[1]["input_messages"] as Int? == 6)
        #expect(try s.text("title")?["generated_value"] as String? == "Migration du flamant")
        #expect(try s.points().count == 2)
    }

    @Test func endOfChainFailsAndRetryStartsOver() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in throw LLMFailure(.network, "réseau coupé") }
        s.providers[.claudeCLI] = FakeProvider { _ in throw LLMFailure(.quota, "quota essai épuisé") }
        let out = try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manual"))
        #expect(!out.ok)
        #expect(out.failure?.contains("quota essai épuisé, then réseau coupé") == true)
        #expect(try s.runs().allSatisfy { ($0["status"] as String) == "failed" })
        s.providers[.claudeCLI] = FakeProvider { _ in "## 1. Résumé\nFait." }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        let job = try JSONDecoder().decode(LLMJob.self, from: Data((try s.runs()[0]["job"] as String).utf8))
        _ = try s.engine.submit(LLMJob(type: job.type, sessions: job.sessions, trigger: "retry")) { ok = $0.ok; sem.signal() }
        sem.wait()
        #expect(ok)
        #expect(try s.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM analysis_results WHERE kind='retrospective'") } == 1)
    }

    @Test func journalChecksItemsItReportsDone() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let first = try s.points()
        let doneID: Int64 = first[0]["id"]
        let p = FakeProvider { _ in #"{"titre":"t","resume":"r","journal":"- j","points_faits":[\#(doneID), 99999],"points_ouverts":["pousser la branche"],"etiquettes":[]}"# }
        s.providers[.openrouter] = p
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        #expect(p.calls.first?.user.contains("[\(doneID)] écrire les tests") == true)
        let after = try s.points()
        #expect(after.map { $0["text"] as String } == ["écrire les tests", "pousser la branche"])
        #expect(after[0]["done"] as Bool == true)
        #expect(after[1]["done"] as Bool == false)
    }

    /// A session working through its items (`/open-items`) refers to them by number while the journal rewrites the list.
    @Test func itemReturnedWordForWordKeepsItsNumber() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let before = try s.points()
        let tests: Int64 = before[0]["id"], push: Int64 = before[1]["id"]
        // Same item in other letter case, one reworded, one new and given twice.
        s.providers[.openrouter] = FakeProvider { _ in
            #"{"titre":"t","resume":"r","journal":"- j","points_ouverts":["déployer","Pousser la branche","écrire les tests du flamant","déployer"],"etiquettes":[]}"#
        }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let after = try s.points()
        #expect(after.map { $0["text"] as String } == ["pousser la branche", "déployer", "écrire les tests du flamant"])
        #expect(after[0]["id"] as Int64 == push)
        #expect(!after.contains { ($0["id"] as Int64) == tests })
        // The number of the reworded item is gone for good: checking it fails rather than hitting another item.
        #expect(throws: (any Error).self) { try s.pool.write { try TwoLayer.setDone($0, session: s.sid, point: tests, done: true) } }
        // Nor is the number of a dropped last item handed to the next one.
        let last: Int64 = try #require(after.last)["id"]
        for list in [#""déployer""#, #""déployer","prévenir Paul""#] {
            s.providers[.openrouter] = FakeProvider { _ in #"{"titre":"t","resume":"r","journal":"- j","points_ouverts":["pousser la branche",\#(list)],"etiquettes":[]}"# }
            _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        }
        let paul = try #require(try s.points().first { ($0["text"] as String) == "prévenir Paul" })
        #expect(paul["id"] as Int64 > last)
        // Checked while a run that still lists it was in flight: it stays checked and does not come back.
        try s.pool.write { try TwoLayer.setDone($0, session: s.sid, point: push, done: true) }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        #expect(try s.points().filter { ($0["text"] as String).lowercased() == "pousser la branche" }.map { $0["done"] as Int } == [1])
    }

    /// Items are sent with their number in brackets, and some models copy it: "[20418] Review the MR".
    @Test func aNumberCopiedInFrontOfAnItemIsRemoved() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let push: Int64 = try s.points()[1]["id"]
        s.providers[.openrouter] = FakeProvider { _ in
            #"{"titre":"t","resume":"r","journal":"- j","points_ouverts":["[\#(push)] pousser la branche","- [\#(push)] [12] déployer","[ ] [WIP] relire","[3] "],"etiquettes":[]}"#
        }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let after = try s.points()
        #expect(after.map { $0["text"] as String } == ["pousser la branche", "déployer", "[WIP] relire"])
        #expect(after[0]["id"] as Int64 == push)
    }

    @Test func userLayerSurvivesRegeneration() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let machine = try s.points()
        try s.pool.write { db in
            try TwoLayer.edit(db, session: s.sid, field: "title", value: "Mon titre")
            try TwoLayer.addPoint(db, session: s.sid, text: "rappeler Paul")
            try TwoLayer.setDone(db, session: s.sid, point: machine[0]["id"], done: true)
        }
        s.providers[.openrouter] = FakeProvider { _ in #"{"titre":"Nouveau titre","resume":"r","journal":"- j","points_ouverts":["déployer"],"etiquettes":[]}"# }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        let t = try #require(try s.text("title"))
        #expect(t["user_value"] as String? == "Mon titre")
        #expect(t["generated_value"] as String? == "Nouveau titre")
        let pts = try s.points().map { ($0["text"] as String, $0["origin"] as String, ($0["done"] as Int) == 1) }
        #expect(pts.contains { $0 == ("écrire les tests", "machine", true) })   // machine, checked: kept
        #expect(!pts.contains { $0.0 == "pousser la branche" })               // machine, unchecked: replaced
        #expect(pts.contains { $0 == ("rappeler Paul", "user", false) }) // user: never touched
        #expect(pts.contains { $0 == ("déployer", "machine", false) })
        try s.pool.write { try TwoLayer.revert($0, session: s.sid, field: "title") }
        #expect(try s.text("title")?["user_value"] as String? == nil)
    }

    @Test func policySkipsDisallowedProvider() throws {
        let s = try LLMSandbox()
        try s.pool.write { try $0.execute(sql: #"INSERT INTO project_policies(project_id, allowed_providers) VALUES(1, '["claude-p"]')"#) }
        let or = FakeProvider { _ in LLMSandbox.journalJSON }
        s.providers[.openrouter] = or
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        #expect(out.ok)
        #expect(or.calls.isEmpty)
        #expect(try s.runs().count == 1)
    }

    @Test func providerOrderAndOffSwitchApplyToEveryTask() throws {
        let s = try LLMSandbox()
        // Chosen order: claude -p first, OpenRouter off. Titles go to haiku, analyses to sonnet.
        try s.engine.setProviderPrefs(ProviderPrefs(order: ["claude-p", "openrouter"], off: ["openrouter"]))
        #expect(s.engine.route(.journal).chain.map(\.provider) == ["claude-p", "anthropic"])
        #expect(s.engine.route(.journal).chain.first?.model == "haiku")
        #expect(s.engine.route(.retrospective).chain.first?.model == "sonnet")
        #expect(s.engine.route(.retrospective).chain.last?.model == "claude-sonnet-5-5")
        // A hand-written chain keeps its order, without the disabled provider.
        try s.engine.setRoute(Route(taskType: .title, chain: [ChainLink(provider: "openrouter", model: "x"), ChainLink(provider: "anthropic", model: "claude-haiku-5-5"),
                                                              ChainLink(provider: "claude-p", model: "haiku")]))
        #expect(s.engine.route(.title).chain.map(\.provider) == ["anthropic", "claude-p"])

        let or = FakeProvider { _ in LLMSandbox.journalJSON }
        s.providers[.openrouter] = or
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manual"))
        #expect(out.ok)
        #expect(or.calls.isEmpty)
        #expect(s.engine.providersStatus()["order"] == ["claude-p", "openrouter", "anthropic", "openai"])
    }

    @Test func backgroundTriggersOnNewMessagesOrIdleOnly() throws {
        let s = try LLMSandbox(messages: 6, lastAt: nowMs() - 60_000)
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        #expect(s.engine.backgroundTick().isEmpty)                    // disabled by default
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.enabled', 'true'), ('llm.background.since', '0')")
        }
        #expect(s.engine.backgroundTick().isEmpty)                    // 6 messages, active 1 min ago: neither N nor X
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).count == 1)   // 15 min of inactivity
        s.waitIdle()
        #expect(try s.runs().last?["status"] as String? == "ok")
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).isEmpty)       // nothing new
        try s.addMessages(21, from: 6, lastAt: nowMs())
        #expect(s.engine.backgroundTick().count == 1)                 // 21 nouveaux messages ≥ N
        s.waitIdle()
        let req = try #require(s.providers[.openrouter]?.calls.last)
        #expect(req.user.contains("JOURNAL PRÉCÉDENT"))              // incremental
        #expect(!req.user.contains("numéro 2 sur"))                   // old messages not sent again
        #expect(req.user.contains("numéro 26 sur"))
    }

    /// A journal cut short by the daemon stopping is redone on the next pass, without waiting for a new message.
    @Test func backgroundRedoesAJournalInterruptedByADaemonStop() throws {
        let s = try LLMSandbox(messages: 6, lastAt: nowMs() - 60_000)
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.enabled', 'true'), ('llm.background.since', '0')")
        }
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).count == 1)
        s.waitIdle()
        try s.pool.write { db in try db.execute(sql: "UPDATE llm_runs SET status='in_progress', finished_at=NULL") }
        s.engine.markInterrupted()
        #expect(try s.runs().last?["failure_reason"] as String? == LLMEngine.interruptedReason)
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).count == 1)
        s.waitIdle()
        #expect(try s.runs().last?["status"] as String? == "ok")
    }

    @Test func repeatedRetrospectiveSendsThePreviousOneAndOnlyTheNewMessages() throws {
        let s = try LLMSandbox(messages: 6, lastAt: nowMs() - 60_000)
        let fake = FakeProvider { _ in "## 1. Résumé\nPremière rétrospective." }
        s.providers[.openrouter] = fake
        s.providers[.claudeCLI] = fake
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manual")).ok)
        #expect(!(fake.calls.last?.user.contains("RÉTROSPECTIVE PRÉCÉDENTE") ?? true))
        try s.addMessages(4, from: 6, lastAt: nowMs())
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manual")).ok)
        let req = try #require(fake.calls.last)
        #expect(req.user.contains("RÉTROSPECTIVE PRÉCÉDENTE\n## 1. Résumé\nPremière rétrospective."))
        #expect(req.user.contains("depuis la rétrospective précédente"))
        #expect(!req.user.contains("numéro 2 sur") && req.user.contains("numéro 8 sur"))
        // --full: complete reread, without the previous one.
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manual", params: ["full": .bool(true)])).ok)
        let all = try #require(fake.calls.last)
        #expect(!all.user.contains("RÉTROSPECTIVE PRÉCÉDENTE") && all.user.contains("numéro 2 sur"))
    }

    @Test func transcriptIsTruncatedAtTheStart() throws {
        let s = try LLMSandbox(messages: 40)
        let t = try s.pool.read { try TaskContext.transcript($0, session: s.sid, maxChars: 600) }
        #expect(t.truncated)
        #expect(t.text.hasPrefix("[… début de la session tronqué …]"))
        #expect(t.text.contains("numéro 39"))
        #expect(!t.text.contains("numéro 0 "))
        #expect(t.text.utf8.count < 700)
    }

    /// Nothing private or injected by Claude Code goes to the model, and no secrets either.
    @Test func transcriptSentToTheModelIsCleaned() throws {
        let s = try LLMSandbox(messages: 0)
        try s.pool.write { db in
            for (i, (type, text)) in [("user", "corrige ça <private>mon client Durand</private>\n<system-reminder>\nrègles internes\n</system-reminder>"),
                                      ("assistant", "<system-reminder>contexte</system-reminder>"),
                                      ("assistant", "fait, avec la clé glpat-abcdefghijklmnopqrstuvwx")].enumerated() {
                try db.execute(sql: "INSERT INTO messages(uuid, session_id, type, ts, text) VALUES(?, ?, ?, ?, ?)",
                               arguments: ["m\(i)", s.sid, type, 1_000 + i, text])
            }
        }
        let t = try s.pool.read { try TaskContext.transcript($0, session: s.sid, maxChars: 10_000) }
        #expect(t.text.contains("corrige ça"))
        #expect(!t.text.contains("Durand") && !t.text.contains("règles internes") && !t.text.contains("contexte"))
        #expect(!t.text.contains("glpat-") && t.text.contains("<secret>"))
        #expect(t.text.components(separatedBy: "\n").filter { $0.hasPrefix("[") }.count == 2, "un message vidé par le nettoyage n'apparaît pas")
    }

    @Test func dedupDropsUnknownIDs() throws {
        let s = try LLMSandbox()
        let other = "bbbbbbbb-1111-2222-3333-444444444444"
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO sessions(id, project_id, started_at, last_message_at, message_count) VALUES(?, 1, ?, ?, 2)", arguments: [other, nowMs() - 7_200_000, nowMs() - 3_600_000])
        }
        s.providers[.claudeCLI] = FakeProvider { _ in
            #"```json{"groupes":[{"sujet":"flamant","type":"paralleles","pivot":"aaaaaaaa","sessions":["aaaaaaaa","bbbbbbbb-1111-2222-3333-444444444444","inventee"],"raison":"même sujet"},{"sujet":"seul","type":"utilitaire","pivot":"x","sessions":["x"]}]}```"#
        }
        let out = try s.engine.run(LLMJob(type: .duplicates, sessions: [s.sid, other], trigger: "manual"))
        #expect(out.ok)
        let groups = out.output?["groupes"]?.arrayValue ?? []
        #expect(groups.count == 1)
        #expect(groups.first?["pivot"]?.stringValue == s.sid)
        #expect(groups.first?["sessions"]?.stringArray == [s.sid, other])
    }

    @Test func promptsCarryTheirVersion() {
        // Version headers keep the French type names they had (`llm_runs.prompt_version` records them).
        let versionName: [TaskType: String] = [.title: "titre", .report: "rapport", .cleanup: "nettoyage", .duplicates: "doublons", .search: "recherche"]
        for t in TaskType.allCases {
            let p = Prompts.prompt(t)
            #expect(p.version.hasPrefix((versionName[t] ?? t.rawValue) + "-"))
            #expect(!p.text.contains("<!--"))
        }
    }
}
