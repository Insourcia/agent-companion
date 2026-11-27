import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Installation neuve : l'hibernation observe tant que l'utilisateur n'a pas choisi dans l'assistant de démarrage.
@Suite struct HibernationFreshInstallTests {
    func mode(_ box: LSandbox) throws -> String? {
        try box.pool.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='hibernation.mode'") }
    }

    @Test func aBaseWithoutTheSettingStillActs() throws {
        let box = try LSandbox()
        let s = Hibernation(lifecycle: box.lifecycle).settings()
        #expect(s.enabled && s.mode == "act", "une installation d'avant ce réglage garde son comportement")
    }

    @Test func aFreshInstallObserves() throws {
        let box = try LSandbox()
        Hibernation.seedFreshInstall(box.pool)
        let s = Hibernation(lifecycle: box.lifecycle).settings()
        #expect(s.enabled, "les passes tournent, pour que le bilan se remplisse")
        #expect(s.mode == "observe")
        #expect(try mode(box) == "\"observe\"", "même forme que settings.set, que l'app relit en JSON")
    }

    @Test func theSeedNeverOverridesAChoice() throws {
        let box = try LSandbox()
        try box.pool.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('hibernation.mode', '\"act\"')") }
        Hibernation.seedFreshInstall(box.pool)
        #expect(Hibernation(lifecycle: box.lifecycle).settings().mode == "act")
    }
}
