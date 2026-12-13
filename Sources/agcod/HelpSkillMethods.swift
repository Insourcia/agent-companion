import AgtCore
import Foundation
import GRDB

/// The `agent-companion` help skill (`UserHelpSkill`) in the followed Claude Code profiles: copied at startup (so an
/// update brings the new text), when a profile is added or followed again, and removed from every profile when the
/// setting is turned off.
extension Services {
    static let helpSkillQueue = DispatchQueue(label: "agcod.help-skill", qos: .utility)

    struct HelpSkillResult: Codable, Sendable {
        var config_dir: String
        var outcome: UserHelpSkill.Outcome?
        var error: String?
    }

    static func helpSkillEnabled(_ d: Daemon) -> Bool { d.setting(UserHelpSkill.settingKey, as: Bool.self) ?? true }

    /// Installs or removes the skill in the Claude Code profiles, one copy per real `skills/` folder (profiles can
    /// share theirs through a link). Followed profiles only when installing; every profile when removing.
    @discardableResult
    static func syncHelpSkill(_ d: Daemon) -> [HelpSkillResult] {
        let enabled = helpSkillEnabled(d)
        let source = UserHelpSkill.source(appBundle: d.app?.path)
        if enabled && source == nil {
            AgtLog.shared.info("skill d'aide : pas de copie dans le paquet (exécutable hors .app), rien à installer")
            return []
        }
        let dirs = (try? d.db.read { db in
            try String.fetchAll(db, sql: "SELECT config_dir FROM profiles WHERE agent='claude-code'" + (enabled ? " AND enabled=1" : "")
                                + " ORDER BY id")
        }) ?? []
        var seen = Set<String>()
        var results: [HelpSkillResult] = []
        for dir in dirs where FileManager.default.fileExists(atPath: dir) {
            guard seen.insert(UserHelpSkill.realTarget(configDir: dir)).inserted else { continue }
            do {
                let o = try enabled ? UserHelpSkill.install(from: source!, configDir: dir) : UserHelpSkill.remove(configDir: dir)
                results.append(HelpSkillResult(config_dir: dir, outcome: o))
                if o != .current && o != .absent { AgtLog.shared.info("skill d'aide : \(o.rawValue) dans \(dir)") }
            } catch {
                results.append(HelpSkillResult(config_dir: dir, error: "\(error)"))
                AgtLog.shared.error("skill d'aide : \(dir) : \(error)")
            }
        }
        return results
    }

    static func registerHelpSkillMethods(_ d: Daemon) {
        helpSkillQueue.async { syncHelpSkill(d) }

        d.server.register("help_skill.status") { _ in
            let dirs = try d.db.read { db in
                try String.fetchAll(db, sql: "SELECT config_dir FROM profiles WHERE agent='claude-code' AND enabled=1 ORDER BY id")
            }
            let installed = dirs.filter { UserHelpSkill.installedDigest(configDir: $0) != nil }
            return ["enabled": .bool(helpSkillEnabled(d)),
                    "bundled": .bool(UserHelpSkill.source(appBundle: d.app?.path) != nil),
                    "installed_in": .array(installed.map { .string($0) })]
        }

        d.server.register("help_skill.set") { p in
            guard let on = p?["enabled"]?.boolValue else { throw AgtError.invalid(L("enabled expected")) }
            try d.db.write { db in
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [UserHelpSkill.settingKey, on ? "true" : "false"])
            }
            d.server.notifyChanged(["settings"])
            let results = helpSkillQueue.sync { syncHelpSkill(d) }
            return ["enabled": .bool(on), "results": try JSONValue.from(results)]
        }
    }
}
