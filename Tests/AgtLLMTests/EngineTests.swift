import AgtCore
@testable import AgtLLM
import Foundation
import GRDB
import Testing

/// Fournisseur simulé (tests seulement, §14) : rend une réponse ou lève un échec, et compte ses appels.
final class FakeProvider: LLMProvider, @unchecked Sendable {
    let handler: (LLMRequest) throws -> String
    var calls: [LLMRequest] = []
    init(_ handler: @escaping (LLMRequest) throws -> String) { self.handler = handler }
    func complete(_ req: LLMRequest, link: ChainLink) throws -> LLMResponse {
        calls.append(req)
        return LLMResponse(text: try handler(req), tokensIn: 100, tokensOut: 20, costUSD: link.provider == "openrouter" ? 0.0004 : nil, model: link.model)
    }
}

/// Base synthétique : une session de `n` messages alternés, jamais tirée d'un vrai transcript.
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

    /// Attend que les tâches mises en file par la passe de fond soient finies : une attente fixe ne suffit pas
    /// quand toute la suite tourne en parallèle.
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
        s.providers[.openrouter] = FakeProvider { _ in throw LLMFailure(.cle, "OpenRouter : clé refusée (401)") }
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manuel"))
        #expect(out.ok)
        let runs = try s.runs()
        #expect(runs.count == 2)
        #expect(runs[0]["status"] as String == "echec")
        #expect((runs[0]["failure_reason"] as String).contains("401"))
        #expect(runs[1]["status"] as String == "ok")
        #expect(runs[1]["fallback_of"] as Int64? == runs[0]["id"] as Int64)
        #expect(runs[1]["provider"] as String == "claude-p")
        #expect(runs[1]["prompt_version"] as String == "journal-1")
        #expect(runs[1]["input_messages"] as Int? == 6)
        #expect(try s.text("titre")?["generated_value"] as String? == "Migration du flamant")
        #expect(try s.points().count == 2)
    }

    @Test func endOfChainFailsAndRetryStartsOver() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in throw LLMFailure(.reseau, "réseau coupé") }
        s.providers[.claudeCLI] = FakeProvider { _ in throw LLMFailure(.quota, "quota essai épuisé") }
        let out = try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manuel"))
        #expect(!out.ok)
        #expect(out.failure?.contains("quota essai épuisé, puis réseau coupé") == true)
        #expect(try s.runs().allSatisfy { ($0["status"] as String) == "echec" })
        s.providers[.claudeCLI] = FakeProvider { _ in "## 1. Résumé\nFait." }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        let job = try JSONDecoder().decode(LLMJob.self, from: Data((try s.runs()[0]["job"] as String).utf8))
        _ = try s.engine.submit(LLMJob(type: job.type, sessions: job.sessions, trigger: "relance")) { ok = $0.ok; sem.signal() }
        sem.wait()
        #expect(ok)
        #expect(try s.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM analysis_results WHERE kind='retrospective'") } == 1)
    }

    @Test func userLayerSurvivesRegeneration() throws {
        let s = try LLMSandbox()
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manuel"))
        let machine = try s.points()
        try s.pool.write { db in
            try TwoLayer.edit(db, session: s.sid, field: "titre", value: "Mon titre")
            try TwoLayer.addPoint(db, session: s.sid, text: "rappeler Paul")
            try TwoLayer.setDone(db, session: s.sid, point: machine[0]["id"], done: true)
        }
        s.providers[.openrouter] = FakeProvider { _ in #"{"titre":"Nouveau titre","resume":"r","journal":"- j","points_ouverts":["déployer"],"etiquettes":[]}"# }
        _ = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manuel"))
        let t = try #require(try s.text("titre"))
        #expect(t["user_value"] as String? == "Mon titre")
        #expect(t["generated_value"] as String? == "Nouveau titre")
        let pts = try s.points().map { ($0["text"] as String, $0["origin"] as String, ($0["done"] as Int) == 1) }
        #expect(pts.contains { $0 == ("écrire les tests", "machine", true) })   // machine coché : gardé
        #expect(!pts.contains { $0.0 == "pousser la branche" })               // machine non coché : remplacé
        #expect(pts.contains { $0 == ("rappeler Paul", "utilisateur", false) }) // utilisateur : jamais touché
        #expect(pts.contains { $0 == ("déployer", "machine", false) })
        try s.pool.write { try TwoLayer.revert($0, session: s.sid, field: "titre") }
        #expect(try s.text("titre")?["user_value"] as String? == nil)
    }

    @Test func policySkipsDisallowedProvider() throws {
        let s = try LLMSandbox()
        try s.pool.write { try $0.execute(sql: #"INSERT INTO project_policies(project_id, allowed_providers) VALUES(1, '["claude-p"]')"#) }
        let or = FakeProvider { _ in LLMSandbox.journalJSON }
        s.providers[.openrouter] = or
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manuel"))
        #expect(out.ok)
        #expect(or.calls.isEmpty)
        #expect(try s.runs().count == 1)
    }

    @Test func providerOrderAndOffSwitchApplyToEveryTask() throws {
        let s = try LLMSandbox()
        // Ordre choisi : claude -p d'abord, OpenRouter coupé. Les titres passent sur haiku, les analyses sur sonnet.
        try s.engine.setProviderPrefs(ProviderPrefs(order: ["claude-p", "openrouter"], off: ["openrouter"]))
        #expect(s.engine.route(.journal).chain.map(\.provider) == ["claude-p", "anthropic"])
        #expect(s.engine.route(.journal).chain.first?.model == "haiku")
        #expect(s.engine.route(.retrospective).chain.first?.model == "sonnet")
        #expect(s.engine.route(.retrospective).chain.last?.model == "claude-sonnet-5-5")
        // Une chaîne écrite à la main garde son ordre, sans le fournisseur coupé.
        try s.engine.setRoute(Route(taskType: .titre, chain: [ChainLink(provider: "openrouter", model: "x"), ChainLink(provider: "anthropic", model: "claude-haiku-5-5"),
                                                              ChainLink(provider: "claude-p", model: "haiku")]))
        #expect(s.engine.route(.titre).chain.map(\.provider) == ["anthropic", "claude-p"])

        let or = FakeProvider { _ in LLMSandbox.journalJSON }
        s.providers[.openrouter] = or
        s.providers[.claudeCLI] = FakeProvider { _ in LLMSandbox.journalJSON }
        let out = try s.engine.run(LLMJob(type: .journal, sessions: [s.sid], trigger: "manuel"))
        #expect(out.ok)
        #expect(or.calls.isEmpty)
        #expect(s.engine.providersStatus()["order"] == ["claude-p", "openrouter", "anthropic", "openai"])
    }

    @Test func backgroundTriggersOnNewMessagesOrIdleOnly() throws {
        let s = try LLMSandbox(messages: 6, lastAt: nowMs() - 60_000)
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        #expect(s.engine.backgroundTick().isEmpty)                    // désactivé par défaut
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.enabled', 'true'), ('llm.background.since', '0')")
        }
        #expect(s.engine.backgroundTick().isEmpty)                    // 6 messages, actif il y a 1 min : ni N ni X
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).count == 1)   // 15 min d'inactivité
        s.waitIdle()
        #expect(try s.runs().last?["status"] as String? == "ok")
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).isEmpty)       // rien de nouveau
        try s.addMessages(21, from: 6, lastAt: nowMs())
        #expect(s.engine.backgroundTick().count == 1)                 // 21 nouveaux messages ≥ N
        s.waitIdle()
        let req = try #require(s.providers[.openrouter]?.calls.last)
        #expect(req.user.contains("JOURNAL PRÉCÉDENT"))              // incrémental
        #expect(!req.user.contains("numéro 2 sur"))                   // anciens messages non renvoyés
        #expect(req.user.contains("numéro 26 sur"))
    }

    /// Un journal coupé par l'arrêt du démon est refait à la passe suivante, sans attendre un nouveau message.
    @Test func backgroundRedoesAJournalInterruptedByADaemonStop() throws {
        let s = try LLMSandbox(messages: 6, lastAt: nowMs() - 60_000)
        s.providers[.openrouter] = FakeProvider { _ in LLMSandbox.journalJSON }
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.enabled', 'true'), ('llm.background.since', '0')")
        }
        #expect(s.engine.backgroundTick(now: nowMs() + 20 * 60_000).count == 1)
        s.waitIdle()
        try s.pool.write { db in try db.execute(sql: "UPDATE llm_runs SET status='en_cours', finished_at=NULL") }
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
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manuel")).ok)
        #expect(!(fake.calls.last?.user.contains("RÉTROSPECTIVE PRÉCÉDENTE") ?? true))
        try s.addMessages(4, from: 6, lastAt: nowMs())
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manuel")).ok)
        let req = try #require(fake.calls.last)
        #expect(req.user.contains("RÉTROSPECTIVE PRÉCÉDENTE\n## 1. Résumé\nPremière rétrospective."))
        #expect(req.user.contains("depuis la rétrospective précédente"))
        #expect(!req.user.contains("numéro 2 sur") && req.user.contains("numéro 8 sur"))
        // --full : relecture complète, sans la précédente.
        #expect(try s.engine.run(LLMJob(type: .retrospective, sessions: [s.sid], trigger: "manuel", params: ["full": .bool(true)])).ok)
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

    /// Rien de ce qui est privé ou injecté par Claude Code ne part vers le modèle, ni les secrets.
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
        let out = try s.engine.run(LLMJob(type: .doublons, sessions: [s.sid, other], trigger: "manuel"))
        #expect(out.ok)
        let groups = out.output?["groupes"]?.arrayValue ?? []
        #expect(groups.count == 1)
        #expect(groups.first?["pivot"]?.stringValue == s.sid)
        #expect(groups.first?["sessions"]?.stringArray == [s.sid, other])
    }

    @Test func promptsCarryTheirVersion() {
        for t in TaskType.allCases {
            let p = Prompts.prompt(t)
            #expect(p.version.hasPrefix(t.rawValue + "-"))
            #expect(!p.text.contains("<!--"))
        }
    }
}
