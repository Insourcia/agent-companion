import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Relevé direct allumé par défaut (écart 86). Valeurs inventées.
@Suite struct QuotaDirectTests {
    func pool() throws -> DatabasePool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-direct-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { try $0.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/p/.claude-2', 'claude-2')") }
        return p
    }

    @Test func aNewInstallStartsWithTheDirectReading() throws {
        let db = try pool()
        #expect(QuotaDirect.resolve(db) == true)
        #expect(try db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='quota.direct.enabled'") } == "true",
                "la valeur est écrite : elle ne bascule plus seule")
    }

    @Test func anExplicitChoiceWins() throws {
        let db = try pool()
        QuotaDirect.set(db, false)
        #expect(QuotaDirect.resolve(db) == false, "le choix de l'utilisateur l'emporte")
    }

    @Test func offMeansNoKeychainAndNoNetwork() throws {
        let db = try pool()
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/p/.claude-2", label: "claude-2", accountUUID: nil)] }
        svc.directEnabled = { false }
        nonisolated(unsafe) var touched = false
        svc.tokenReader = { _ in touched = true; return .found(.init(access: "t", expiresAt: nil)) }
        svc.fetcher = { _ in touched = true; return .success([]) }
        let r = svc.refresh(force: true)
        #expect(!touched, "ni trousseau ni endpoint")
        #expect((r[1] ?? nil) == nil, "pas d'erreur affichée : la statusline prend le relais")
    }
}
