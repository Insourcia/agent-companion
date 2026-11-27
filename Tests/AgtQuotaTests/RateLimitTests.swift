import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Refus 429 de l'endpoint d'usage : l'attente demandée par Anthropic est tenue en entier (Agent Burn, c329f9c).
/// Valeurs inventées.
@Suite struct RateLimitTests {
    func service() throws -> QuotaService {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-429-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try db.write { db in
            try db.execute(sql: """
                INSERT INTO profiles(id, config_dir, label, account_uuid) VALUES(1, '/p/.claude', 'claude', 'A'), (2, '/p/.claude-1', 'claude-1', 'A'),
                  (3, '/p/.claude-2', 'claude-2', 'B')
                """)
        }
        let svc = QuotaService(db: db)
        svc.profiles = {
            [.init(id: 1, configDir: "/p/.claude", label: "claude", accountUUID: "A"),
             .init(id: 2, configDir: "/p/.claude-1", label: "claude-1", accountUUID: "A"),
             .init(id: 3, configDir: "/p/.claude-2", label: "claude-2", accountUUID: "B")]
        }
        svc.tokenReader = { .found(.init(access: $0, expiresAt: nil)) }
        return svc
    }

    static let week = [QuotaWindow(window: "seven_day", utilization: 30, resetsAt: nil)]

    @Test func retryAfterReadsSecondsOrAnHTTPDate() {
        #expect(UsageEndpoint.retryAfterSeconds("1149") == 1149)
        #expect(UsageEndpoint.retryAfterSeconds(" 30\r") == 30)
        #expect(UsageEndpoint.retryAfterSeconds("") == nil)
        #expect(UsageEndpoint.retryAfterSeconds("%header{retry-after}") == nil, "curl trop ancien : variable laissée telle quelle")
        // Wed, 21 Oct 2015 07:28:00 GMT = 1 445 412 480 s.
        let now = Date(timeIntervalSince1970: 1_445_412_400)
        #expect(UsageEndpoint.retryAfterSeconds("Wed, 21 Oct 2015 07:28:00 GMT", now: now) == 80)
    }

    @Test func theWaitIsTheOneAskedFor() {
        #expect(UsageEndpoint.backoffMs(retryAfter: 1149) == 1_149_000, "19 min demandées : 19 min, pas 15")
        #expect(UsageEndpoint.backoffMs(retryAfter: nil) == 15 * 60_000)
        #expect(UsageEndpoint.backoffMs(retryAfter: 1) == 60_000)
        #expect(UsageEndpoint.backoffMs(retryAfter: 86_400) == 2 * 3_600_000)
    }

    @Test func aRequestedWaitHoldsWhenForcedAndWhenATwinReadingIsBorrowed() throws {
        let svc = try service()
        nonisolated(unsafe) var sent: [String] = []
        svc.fetcher = { tok in
            sent.append(tok)
            return tok == "/p/.claude" ? .failure(.http(429, "rate limited", retryAfter: 1149)) : .success(Self.week)
        }
        _ = svc.refresh(force: true)
        let wait = svc.state(1).backoffUntil - nowMs()
        #expect(wait > 1_140_000 && wait <= 1_149_000)
        #expect(svc.state(1).sharedFrom == "claude-1", "le profil jumeau prête son relevé")

        sent = []
        _ = svc.refresh(force: true)
        #expect(sent == ["/p/.claude-1", "/p/.claude-2"], "même forcé, le profil en attente n'appelle pas l'endpoint")
        #expect(svc.state(1).backoffUntil - nowMs() > 1_100_000, "le relevé prêté ne remet pas l'attente à zéro")
    }

    @Test func aGuessedWaitGivesWayToAForcedRefreshOnly() throws {
        let svc = try service()
        nonisolated(unsafe) var sent: [String] = []
        svc.fetcher = { tok in
            sent.append(tok)
            return tok == "/p/.claude-2" ? .failure(.http(429, "", retryAfter: nil)) : .success(Self.week)
        }
        let first = svc.refresh(force: false)
        #expect((first[3] ?? nil)?.contains("nouvel essai vers") == true)
        sent = []
        _ = svc.refresh(force: false)
        #expect(!sent.contains("/p/.claude-2"), "sans en-tête, 15 min d'attente au fil des tours")
        _ = svc.refresh(force: true)
        #expect(sent.contains("/p/.claude-2"), "un relevé demandé à la main passe une attente estimée")
    }
}
