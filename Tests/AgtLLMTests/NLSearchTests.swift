import AgtCore
@testable import AgtLLM
import Foundation
import GRDB
import Testing

/// Recherche par le modèle : échos écartés, deux phases, replis sans modèle. Sessions synthétiques uniquement.
@Suite struct NLSearchTests {
    static let target = "bbbbbbbb-0000-0000-0000-000000000001"
    static let echo = "cccccccc-0000-0000-0000-000000000002"
    static let other = "dddddddd-0000-0000-0000-000000000003"

    /// Une session et ses documents indexés (prompts et réponses), comme les écrit l'ingestion.
    static func addSession(_ s: LLMSandbox, id: String, title: String, docs: [(kind: String, ts: Int64, body: String)]) throws {
        try s.pool.write { db in
            try db.execute(sql: "INSERT INTO sessions(id, project_id, started_at, last_message_at, message_count) VALUES(?, 1, ?, ?, ?)",
                           arguments: [id, docs.first?.ts, docs.last?.ts, docs.count])
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value) VALUES(?, 'titre', ?)", arguments: [id, title])
            for (i, d) in docs.enumerated() {
                let uuid = "\(id.prefix(8))-m\(i)"
                try db.execute(sql: "INSERT INTO messages(uuid, session_id, type, ts, text) VALUES(?, ?, ?, ?, ?)",
                               arguments: [uuid, id, d.kind == "prompt" ? "user" : "assistant", d.ts, d.body])
                try db.execute(sql: "INSERT INTO search_docs(session_id, message_uuid, kind, ts, body) VALUES(?, ?, ?, ?, ?)",
                               arguments: [id, uuid, d.kind, d.ts, d.body])
                try db.execute(sql: "INSERT INTO search_fts(rowid, body) VALUES(?, ?)", arguments: [db.lastInsertedRowID, d.body])
            }
        }
    }

    /// Trois sessions : celle qu'on cherche, l'écho d'une recherche précédente sur le même sujet, une sans rapport.
    static func sandbox() throws -> LLMSandbox {
        let s = try LLMSandbox()
        let t: Int64 = 1_790_000_000_000
        try addSession(s, id: target, title: "Réglages audio", docs: [
            ("prompt", t, "Aide-moi à configurer Reaper pour enregistrer la guitare"),
            ("reponse", t + 1_000, "Dans Reaper, ouvre Préférences › Audio et choisis l'interface."),
        ])
        try addSession(s, id: echo, title: "Restauration de session", docs: [
            ("prompt", t + 10_000, "Tu peux retrouver la session où je configurais Reaper ?"),
            ("reponse", t + 11_000, "C'est la session « Réglages audio » : on y configurait Reaper."),
            ("prompt", t + 20_000, "Merci. Autre chose : corrige le test du flamant."),
        ])
        try addSession(s, id: other, title: "Flamant", docs: [
            ("prompt", t + 30_000, "Le test du flamant échoue"),
        ])
        return s
    }

    static let queriesJSON = #"{"requetes": ["reaper", "configur audio"], "depuis": null, "jusqu_a": null, "projet": null}"#

    @Test func aSearchRequestIsRecognizedButNotADebuggingPrompt() {
        #expect(SearchEcho.isSearchRequest("Maintenant, est-ce que tu pourrais me retrouver une session où j'avais bossé sur la copro ?"))
        #expect(SearchEcho.isSearchRequest("Je cherche la conversation dans laquelle je développais le pipeline agent autonome."))
        #expect(SearchEcho.isSearchRequest("Tu peux chercher la session qui a fait ça ?"))
        #expect(SearchEcho.isSearchRequest("<command-name>/conversation-search-perso</command-name> reaper"))
        #expect(!SearchEcho.isSearchRequest("Trouve pourquoi la session ne se réveille pas après la mise en veille."))
        #expect(!SearchEcho.isSearchRequest("Configure Reaper pour la guitare."))
    }

    @Test func theEchoWindowStopsAtTheNextOrdinaryPrompt() throws {
        let s = try Self.sandbox()
        let w = try s.pool.read { try SearchEcho.windows($0, sessions: [Self.echo, Self.target]) }
        #expect(w[Self.target] == nil)
        let ranges = try #require(w[Self.echo])
        #expect(ranges.count == 1)
        #expect(ranges[0].contains(1_790_000_011_000))
        #expect(!ranges[0].contains(1_790_000_020_000))
    }

    @Test func twoPhasesFindTheSessionAndDropTheEcho() throws {
        let s = try Self.sandbox()
        s.providers[.openrouter] = FakeProvider { req in
            if req.user.contains("SESSIONS CANDIDATES") {
                #expect(req.user.contains("[1]"))
                #expect(!req.user.contains(Self.echo))
                return #"{"sessions": [{"id": "\#(Self.target)", "raison": "On y configure Reaper pour la guitare.", "extrait": 1}, {"id": "inventee-1234"}]}"#
            }
            #expect(req.user.contains("QUESTION\nla session où je réglais reaper"))
            return Self.queriesJSON
        }
        let r = try s.engine.searchNL("la session où je réglais reaper")
        #expect(r.queries == ["reaper", "configur audio"])
        #expect(r.ranked)
        #expect(r.results.map(\.session.id) == [Self.target])
        #expect(r.results[0].reason == "On y configure Reaper pour la guitare.")
        #expect(r.results[0].excerpt != nil)
        #expect(r.echoesDropped == 3)  // « reaper » : la demande et la réponse ; « configur audio » : la réponse
        #expect(!r.others.contains { $0.session.id == Self.echo })
        #expect(r.runs.count == 2)
        let stored = try s.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM analysis_results WHERE kind='recherche'") }
        #expect(stored == 1)
        let ok = try s.runs().filter { ($0["task_type"] as String) == "recherche" && ($0["status"] as String) == "ok" }
        #expect(ok.count == 2)
    }

    @Test func aStoppedSearchCallsNoFallbackAndNoSecondPhase() throws {
        let s = try Self.sandbox()
        var o = NLSearchOptions()
        let cancel = LLMCancel()
        o.cancel = cancel
        nonisolated(unsafe) var calls = 0
        // Arrêt pendant l'appel de la phase 1 : le fournisseur voit son processus tué et échoue.
        let stopped = FakeProvider { req in
            calls += 1
            #expect(req.cancel === cancel)
            cancel.cancel()
            throw LLMFailure(.reseau, "processus tué")
        }
        s.providers[.openrouter] = stopped
        s.providers[.claudeCLI] = stopped
        #expect(throws: LLMFailure.self) { try s.engine.searchNL("la session où je réglais reaper", options: o) }
        #expect(calls == 1)
        let runs = try s.runs().filter { ($0["task_type"] as String) == "recherche" }
        #expect(runs.count == 1)
        #expect(runs.allSatisfy { ($0["failure_reason"] as String?) == LLMCancel.reason })
    }

    @Test func withoutAModelTheWordsOfTheQuestionAreSearched() throws {
        let s = try Self.sandbox()
        let r = try s.engine.searchNL("je cherche la session où je configurais mon setup reaper")
        #expect(r.queries == ["configurais", "setup", "reaper"])
        #expect(!r.ranked)
        #expect(r.results.first?.session.id == Self.target)
        #expect(r.results.first?.reason == nil)
        #expect(r.notes.count == 2)
    }

    @Test func theCallingSessionIsExcluded() throws {
        let s = try Self.sandbox()
        s.providers[.openrouter] = FakeProvider { req in
            req.user.contains("SESSIONS CANDIDATES") ? #"{"sessions": []}"# : Self.queriesJSON
        }
        var o = NLSearchOptions()
        o.exclude = [Self.target]
        let r = try s.engine.searchNL("reaper", options: o)
        #expect(r.candidateCount == 0)
        #expect(r.results.isEmpty)
    }

    @Test func aPeriodWithNothingInItIsWidened() throws {
        let s = try Self.sandbox()
        s.providers[.openrouter] = FakeProvider { req in
            req.user.contains("SESSIONS CANDIDATES") ? #"{"sessions": []}"#
                : #"{"requetes": ["reaper"], "depuis": "2030-01-01", "jusqu_a": null, "projet": null}"#
        }
        let r = try s.engine.searchNL("reaper l'an prochain")
        #expect(r.since == nil)
        #expect(r.candidateCount == 1)
        #expect(r.notes.contains { $0.contains("toute la base") })
        #expect(r.results.isEmpty)
        #expect(r.others.map(\.session.id) == [Self.target])
    }
}
