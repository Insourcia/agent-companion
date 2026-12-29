@testable import AgtCore
import Foundation
import GRDB
import Testing

/// "Demander à cette session…" (ask this session): output of `claude -p --output-format json` captured on 23/11 on a resume.
struct SessionAskTests {
    // Shortened: on resume, modelUsage also carries the totals of the original session (key without "[1m]").
    let output = #"""
    {"type":"result","is_error":false,"result":"J'ai participé à deux salles de test.","total_cost_usd":1.18,
     "usage":{"input_tokens":2,"cache_creation_input_tokens":41158,"cache_read_input_tokens":840,"output_tokens":141,
              "cache_creation":{"ephemeral_1h_input_tokens":41158,"ephemeral_5m_input_tokens":0}},
     "modelUsage":{"claude-opus-5-5":{"cacheCreationInputTokens":82359,"costUSD":0.85},
                   "claude-opus-5-5[1m]":{"cacheCreationInputTokens":41158,"costUSD":0.33}}}
    """#

    @Test func theAnswerKeepsOnlyTheUsageOfTheCallItself() throws {
        let a = try #require(SessionAsk.parse(Data(output.utf8)))
        #expect(!a.isError)
        #expect(a.text == "J'ai participé à deux salles de test.")
        #expect(a.usage.cacheWrite1h == 41158 && a.usage.cacheWrite5m == 0)
        #expect(a.usage.context == 42000)
        #expect(a.model == "claude-opus-5-5")
    }

    @Test func anErrorOrAnEmptyAnswerIsAFailure() throws {
        let a = try #require(SessionAsk.parse(Data(#"{"is_error":true,"subtype":"error_max_budget_usd","result":""}"#.utf8)))
        #expect(a.isError && a.text == "error_max_budget_usd")
        #expect(SessionAsk.parse(Data("pas du JSON".utf8)) == nil)
    }

    @Test func aNewForkCopiesTheSessionAndALaterQuestionResumesTheFork() {
        let first = SessionAsk.arguments(sessionID: "orig", forkID: "f1", newFork: true, prompt: "Q ?", model: "claude-opus-5-5", maxUSD: 2)
        #expect(first.last == "Q ?")
        #expect(first[first.count - 2] == "--")
        #expect(first.firstIndex(of: "--tools")! < first.firstIndex(of: "--resume")!)
        #expect(first[first.firstIndex(of: "--resume")! + 1] == "orig")
        #expect(first[first.firstIndex(of: "--session-id")! + 1] == "f1")
        #expect(first.contains("--fork-session"))
        #expect(first[first.firstIndex(of: "--max-budget-usd")! + 1] == "2.00")
        let next = SessionAsk.arguments(sessionID: "orig", forkID: "f1", newFork: false, prompt: "Q2 ?", model: nil, maxUSD: 2)
        #expect(next[next.firstIndex(of: "--resume")! + 1] == "f1")
        #expect(!next.contains("--fork-session") && !next.contains("orig"))
    }

    @Test func onlyTheFirstQuestionOfAForkCarriesTheIntroduction() {
        #expect(SessionAsk.prompt(question: " Q1 ", firstInFork: true).hasPrefix("Question posée depuis Agent Companion"))
        #expect(SessionAsk.prompt(question: " Q2 ", firstInFork: false) == "Q2")
    }

    @Test func aForkIsReusedWhileItsCacheLivesThenSwept() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let t0: Int64 = 10_000_000
        let f = try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c2", now: t0) }
        #expect(f.new)
        let again = try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c2", now: t0 + 50 * 60_000) }
        #expect(again.id == f.id && !again.new)
        // More than 55 minutes after last use: fresh copy.
        let later = try q.write { try SessionAsk.fork($0, sessionID: "s1", configDir: "/c2", now: t0 + 106 * 60_000) }
        #expect(later.new && later.id != f.id)
        // More than 65 minutes without use: to clean up; a copy already cleaned up (0) does not come back.
        #expect(try q.read { try SessionAsk.expiredForks($0, now: t0 + 116 * 60_000) }.map(\.id) == [f.id])
        try q.write { try $0.execute(sql: "UPDATE ask_forks SET last_used_at=0 WHERE fork_id=?", arguments: [f.id]) }
        #expect(try q.read { try SessionAsk.expiredForks($0, now: t0 + 116 * 60_000) }.isEmpty)
    }

    @Test func aQuestionIsRecordedAsAnAppTaskWithItsAnswer() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let a = try #require(SessionAsk.parse(Data(output.utf8)))
        try q.write { try SessionAsk.record($0, sessionID: "s1", question: "Q ?", answer: a, failure: nil, costUSD: 0.33, startedAt: 1, finishedAt: 6) }
        let found = try q.read { try Queries.analyses($0, session: "s1", kind: "question") }
        #expect(found.first?.markdown == "J'ai participé à deux salles de test.")
        #expect(found.first?.costUSD == 0.33)
        try q.write { try SessionAsk.record($0, sessionID: "s1", question: "Q ?", answer: nil, failure: "délai", costUSD: nil, startedAt: 1, finishedAt: 2) }
        #expect(try q.read { try Queries.analyses($0, session: "s1", kind: "question") }.count == 1)
    }

    @Test func theBusDraftQuestionCarriesTheRecentThreadAndAsksForTheMessageOnly() {
        let thread = (1...10).map { (sender: "victor@data#ab", text: "message \($0)") }
        let q = SessionAsk.busDraftQuestion(thread: thread, me: "nina", remote: "victor")
        #expect(q.hasPrefix("victor m'écrit par le bus d'équipe (moi : nina)."))
        #expect(!q.contains("message 2\n") && q.contains("[victor@data#ab] message 10"))
        #expect(q.contains("uniquement le texte du message"))
    }
}

