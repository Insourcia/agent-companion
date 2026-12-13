@testable import AgtCore
import Foundation
import Testing

@Suite struct UserHelpSkillInstallTests {
    let fm = FileManager.default

    func tempDir() throws -> URL {
        let d = fm.temporaryDirectory.appendingPathComponent("help-skill-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func write(_ s: String, _ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: url)
    }

    func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    @Test func installUpdateAndRemove() throws {
        let base = try tempDir()
        let src = base.appendingPathComponent("src")
        try write("v1", src.appendingPathComponent("SKILL.md"))
        try write("topic", src.appendingPathComponent("references/a.md"))
        let profile = base.appendingPathComponent(".claude").path
        try fm.createDirectory(atPath: profile, withIntermediateDirectories: true)
        let dest = UserHelpSkill.target(configDir: profile)

        #expect(try UserHelpSkill.install(from: src, configDir: profile) == .installed)
        #expect(read(dest.appendingPathComponent("SKILL.md")) == "v1")
        #expect(read(dest.appendingPathComponent("references/a.md")) == "topic")
        #expect(UserHelpSkill.installedDigest(configDir: profile) == (try UserHelpSkill.digest(src)))
        #expect(try UserHelpSkill.install(from: src, configDir: profile) == .current)

        // A changed file, same version number: the copy is replaced, and a file dropped from the bundle goes with it.
        try write("v2", src.appendingPathComponent("SKILL.md"))
        try fm.removeItem(at: src.appendingPathComponent("references/a.md"))
        #expect(try UserHelpSkill.install(from: src, configDir: profile) == .updated)
        #expect(read(dest.appendingPathComponent("SKILL.md")) == "v2")
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("references/a.md").path))
        #expect(try fm.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path) == [UserHelpSkill.name])

        #expect(try UserHelpSkill.remove(configDir: profile) == .removed)
        #expect(!fm.fileExists(atPath: dest.path))
        #expect(try UserHelpSkill.remove(configDir: profile) == .absent)
    }

    @Test func userFolderOfTheSameNameIsLeftAlone() throws {
        let base = try tempDir()
        let src = base.appendingPathComponent("src")
        try write("ours", src.appendingPathComponent("SKILL.md"))
        let profile = base.appendingPathComponent(".claude").path
        let dest = UserHelpSkill.target(configDir: profile)
        try write("theirs", dest.appendingPathComponent("SKILL.md"))

        #expect(try UserHelpSkill.install(from: src, configDir: profile) == .userOwned)
        #expect(try UserHelpSkill.remove(configDir: profile) == .userOwned)
        #expect(read(dest.appendingPathComponent("SKILL.md")) == "theirs")
    }

    @Test func profilesSharingTheirSkillsFolderHaveOneTarget() throws {
        let base = try tempDir()
        let shared = base.appendingPathComponent("shared-skills")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        for p in [".claude-1", ".claude-2"] {
            let dir = base.appendingPathComponent(p)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: dir.appendingPathComponent("skills"), withDestinationURL: shared)
        }
        let a = UserHelpSkill.realTarget(configDir: base.appendingPathComponent(".claude-1").path)
        let b = UserHelpSkill.realTarget(configDir: base.appendingPathComponent(".claude-2").path)
        #expect(a == b)
        #expect(a == shared.resolvingSymlinksInPath().appendingPathComponent(UserHelpSkill.name).path)
    }

    @Test func bundledSourceRequiresSkillFile() throws {
        let app = try tempDir().appendingPathComponent("Agent Companion.app")
        #expect(UserHelpSkill.source(appBundle: app.path) == nil)
        #expect(UserHelpSkill.source(appBundle: nil) == nil)
        try write("x", app.appendingPathComponent("Contents/Resources/skills/agent-companion/SKILL.md"))
        #expect(UserHelpSkill.source(appBundle: app.path) != nil)
    }
}
