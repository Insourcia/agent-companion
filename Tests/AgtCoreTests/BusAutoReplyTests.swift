@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Réponses automatiques du bus : garde-fous, réglage par session, plafond du jour, brouillon en attente.
struct BusAutoReplyTests {
    func db() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        return q
    }

    @Test func onlyRequestsAddressedToMeGetAnAutomaticReply() {
        #expect(BusAutoReply.refusal(kind: "demande", text: "Tu as les chiffres ?", recipient: "nina", me: "nina") == nil)
        #expect(BusAutoReply.refusal(kind: "info", text: "Déploiement fini", recipient: "all", me: "nina") != nil)
        #expect(BusAutoReply.refusal(kind: "fichier", text: "fichier déposé x.csv", recipient: "nina", me: "nina") != nil)
        #expect(BusAutoReply.refusal(kind: "demande", text: "  ", recipient: "nina", me: "nina") != nil)
    }

    @Test func anAutomaticReplyIsNeverAnsweredAutomatically() {
        let sent = BusAutoReply.header(session: "Benchmarks TPC-H") + "\n\nLes chiffres sont dans le README."
        #expect(BusAutoReply.isAutomatic(sent))
        #expect(BusAutoReply.refusal(kind: "demande", text: sent, recipient: "nina", me: "nina") != nil)
        #expect(!BusAutoReply.isAutomatic("Merci pour la réponse automatique"))
    }

    @Test func theModeIsPerSessionAndOffByDefault() throws {
        let q = try db()
        try q.write { db in
            #expect(try BusAutoReply.mode(db, session: "a") == .off)
            try BusAutoReply.setMode(db, session: "a", .draft)
            try BusAutoReply.setMode(db, session: "b", .direct)
            #expect(try BusAutoReply.mode(db, session: "a") == .draft)
            #expect(try BusAutoReply.mode(db, session: "b") == .direct)
            try BusAutoReply.setMode(db, session: "a", .off)
            #expect(try BusAutoReply.modes(db) == ["b": .direct])
        }
    }

    @Test func theDailyCapCountsTodayOnlyForThatSender() throws {
        let q = try db()
        let now = nowMs()
        let yesterday = BusAutoReply.dayStart(now) - 3_600_000
        try q.write { db in
            #expect(try BusAutoReply.dailyCap(db) == BusAutoReply.defaultDailyUSD)
            for (sender, cost, at) in [("victor", 0.4, now), ("victor", 0.3, now), ("victor", 5.0, yesterday), ("lea", 1.0, now)] {
                try db.execute(sql: """
                    INSERT INTO bus_autoreplies(bus_id, thread, sender, session_id, mode, msg_seq, status, cost_usd, created_at)
                    VALUES('acme', 't1', ?, 's', 'draft', 1, 'brouillon', ?, ?)
                    """, arguments: [sender, cost, at])
            }
            #expect(abs(try BusAutoReply.spentToday(db, sender: "victor", now: now) - 0.7) < 1e-9)
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, '100')", arguments: [BusAutoReply.capKey])
            #expect(try BusAutoReply.dailyCap(db) == BusAutoReply.capRange.upperBound)
        }
    }

    @Test func aPendingDraftDisappearsOnceUsedDismissedOrSuperseded() throws {
        let q = try db()
        try q.write { db in
            func add(_ status: String, _ at: Int64, draft: String? = "Brouillon") throws {
                try db.execute(sql: """
                    INSERT INTO bus_autoreplies(bus_id, thread, sender, session_id, mode, msg_seq, status, draft, created_at)
                    VALUES('b', 't', 'victor', 's1', 'draft', ?, ?, ?, ?)
                    """, arguments: [at, status, draft, at])
            }
            #expect(try BusAutoReply.pendingDraft(db, bus: "b", thread: "t") == nil)
            try add(BusAutoReply.Status.draft, 1)
            #expect(try BusAutoReply.pendingDraft(db, bus: "b", thread: "t")?.text == "Brouillon")
            try add(BusAutoReply.Status.skipped, 2, draft: nil)   // un refus du garde-fou ne masque pas le brouillon
            #expect(try BusAutoReply.pendingDraft(db, bus: "b", thread: "t") != nil)
            try add(BusAutoReply.Status.sent, 3)
            #expect(try BusAutoReply.pendingDraft(db, bus: "b", thread: "t") == nil)
            #expect(try BusAutoReply.recentOnThread(db, bus: "b", thread: "t", now: 4) == 2)
        }
    }
}
