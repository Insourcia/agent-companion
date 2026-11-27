import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Ventilation du cache (schéma v7) : remplie à l'ingestion, et complétée après coup pour les réponses déjà indexées.
@Suite struct CacheSplitTests {
    static func assistant(_ uuid: String, _ sid: String, write: Int, write1h: Int, read: Int) -> String {
        Fx.line(["type": "assistant", "uuid": uuid, "sessionId": sid, "timestamp": "2026-11-01T10:00:05.000Z", "cwd": "/tmp/projet-essai",
                 "message": ["id": "msg_\(uuid)", "role": "assistant", "model": "claude-opus-5-5", "content": [["type": "text", "text": "ok"]],
                             "usage": ["input_tokens": 3, "output_tokens": 40, "cache_creation_input_tokens": write, "cache_read_input_tokens": read,
                                       "cache_creation": ["ephemeral_1h_input_tokens": write1h, "ephemeral_5m_input_tokens": write - write1h]]]])
    }

    @Test func ingestionStoresTheCacheSplitBesideTheTotal() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "bonjour"), Self.assistant("a1", S1, write: 1_000, write1h: 800, read: 50_000)])
        try sb.scan()
        let r = try #require(try sb.pool.read { try Row.fetchOne($0, sql: "SELECT tokens_in, cache_write, cache_write_1h, cache_read FROM messages WHERE uuid='a1'") })
        #expect(r["tokens_in"] as Int64? == 51_003)
        #expect(r["cache_write"] as Int64? == 1_000 && r["cache_write_1h"] as Int64? == 800 && r["cache_read"] as Int64? == 50_000)
    }

    @Test func backfillCompletesOnlyRowsIndexedBeforeTheSplit() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "bonjour"), Self.assistant("a1", S1, write: 1_000, write1h: 0, read: 7),
                                Self.assistant("a2", S1, write: 20, write1h: 20, read: 9)])
        try sb.scan()
        // Comme une base indexée avant v7 : a1 a perdu sa ventilation ; a2 garde la sienne.
        try sb.pool.write { try $0.execute(sql: "UPDATE messages SET cache_write=NULL, cache_write_1h=NULL, cache_read=NULL WHERE uuid='a1'") }
        try sb.pool.write { try $0.execute(sql: "UPDATE messages SET cache_read=99 WHERE uuid='a2'") }
        #expect(try sb.ingester.backfillCacheSplit() == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a1' AND cache_write=1000 AND cache_write_1h=0 AND cache_read=7") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='a2' AND cache_read=99") == 1, "une ventilation déjà là n'est pas réécrite")
        #expect(try sb.count("SELECT count(*) FROM messages WHERE uuid='u1' AND cache_read IS NULL") == 1, "un message sans usage reste sans ventilation")
        #expect(try sb.ingester.backfillCacheSplit() == 0)
    }
}
