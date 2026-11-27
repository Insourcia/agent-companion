import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Effort et réflexion de chaque réponse (schéma v21), pour le conseil d'effort repris d'Agent Burn Custom :
/// relevés à l'ingestion, et complétés après coup pour les réponses déjà indexées. Valeurs inventées.
@Suite struct EffortTests {
    static func assistant(_ uuid: String, _ sid: String, effort: String?, perTurn: String? = nil, thinking: Int?,
                          ts: String = "2026-11-01T10:00:05.000Z") -> String {
        var usage: [String: Any] = ["input_tokens": 3, "output_tokens": 400, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 1_000]
        if let thinking { usage["output_tokens_details"] = ["thinking_tokens": thinking] }
        var o: [String: Any] = ["type": "assistant", "uuid": uuid, "sessionId": sid, "timestamp": ts, "cwd": "/tmp/projet-essai",
                                "message": ["id": "msg_\(uuid)", "role": "assistant", "model": "claude-opus-5-5",
                                            "content": [["type": "text", "text": "ok"]], "usage": usage]]
        if let effort { o["effort"] = effort }
        if let perTurn { o["perTurnEffort"] = perTurn }
        return Fx.line(o)
    }

    @Test func ingestionStoresTheTurnEffortAndItsThinking() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "bonjour"),
                                Self.assistant("a1", S1, effort: "medium", perTurn: "xhigh", thinking: 219),
                                Self.assistant("a2", S1, effort: "low", thinking: nil),
                                Self.assistant("a3", S1, effort: nil, thinking: nil)])
        try sb.scan()
        // Comme Agent Burn : `perTurnEffort`, l'effort du tour, passe avant `effort`.
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a1' AND effort='xhigh' AND thinking_tokens=219") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a2' AND effort='low' AND thinking_tokens IS NULL") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a3' AND effort IS NULL AND thinking_tokens IS NULL") == 1,
                "un Claude Code qui ne note pas l'effort")
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='u1' AND effort IS NULL") == 1)
    }

    @Test func backfillRereadsOnlyTranscriptsWithRecentRowsWithoutEffort() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "bonjour"),
                                Self.assistant("a1", S1, effort: "high", thinking: 50),
                                Self.assistant("a2", S1, effort: "max", thinking: 70),
                                Self.assistant("a3", S1, effort: "low", thinking: 5, ts: "2026-09-01T10:00:05.000Z")])
        try sb.write("p1", S2, [Fx.user("v1", S2, "salut"),
                                Self.assistant("b1", S2, effort: "high", thinking: 9, ts: "2026-09-01T10:00:05.000Z")])
        try sb.scan()
        // Comme une base indexée avant v21 : a1, a3 et b1 sans effort ; a2 garde le sien.
        try sb.pool.write { try $0.execute(sql: "UPDATE messages SET effort=NULL, thinking_tokens=NULL WHERE uuid IN ('a1', 'a3', 'b1')") }
        try sb.pool.write { try $0.execute(sql: "UPDATE messages SET effort='medium' WHERE uuid='a2'") }
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-02T00:00:00Z"))

        #expect(try sb.ingester.backfillEffort(days: 30, now: now) == 2, "a1, et a3 lu dans le même transcript")
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a1' AND effort='high' AND thinking_tokens=50") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a3' AND effort='low' AND thinking_tokens=5") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a2' AND effort='medium' AND thinking_tokens=70") == 1,
                "un effort déjà là n'est pas réécrit")
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='b1' AND effort IS NULL") == 1,
                "un transcript sans réponse des 30 derniers jours n'est pas relu")
        #expect(try sb.ingester.backfillEffort(days: 30, now: now) == 0)
    }
}
