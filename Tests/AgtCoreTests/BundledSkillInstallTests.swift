@testable import AgtCore
import Foundation
import Testing

@Suite struct BundledSkillInstallTests {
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
        let dest = BundledSkill.help.target(configDir: profile)

        #expect(try BundledSkill.help.install(from: src, configDir: profile) == .installed)
        #expect(read(dest.appendingPathComponent("SKILL.md")) == "v1")
        #expect(read(dest.appendingPathComponent("references/a.md")) == "topic")
        #expect(BundledSkill.help.installedDigest(configDir: profile) == (try BundledSkill.digest(src)))
        #expect(try BundledSkill.help.install(from: src, configDir: profile) == .current)

        // A changed file, same version number: the copy is replaced, and a file dropped from the bundle goes with it.
        try write("v2", src.appendingPathComponent("SKILL.md"))
        try fm.removeItem(at: src.appendingPathComponent("references/a.md"))
        #expect(try BundledSkill.help.install(from: src, configDir: profile) == .updated)
        #expect(read(dest.appendingPathComponent("SKILL.md")) == "v2")
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("references/a.md").path))
        #expect(try fm.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path) == [BundledSkill.help.name])

        #expect(try BundledSkill.help.remove(configDir: profile) == .removed)
        #expect(!fm.fileExists(atPath: dest.path))
        #expect(try BundledSkill.help.remove(configDir: profile) == .absent)
    }

    @Test func userFolderOfTheSameNameIsLeftAlone() throws {
        let base = try tempDir()
        let src = base.appendingPathComponent("src")
        try write("ours", src.appendingPathComponent("SKILL.md"))
        let profile = base.appendingPathComponent(".claude").path
        let dest = BundledSkill.help.target(configDir: profile)
        try write("theirs", dest.appendingPathComponent("SKILL.md"))

        #expect(try BundledSkill.help.install(from: src, configDir: profile) == .userOwned)
        #expect(try BundledSkill.help.remove(configDir: profile) == .userOwned)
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
        let a = BundledSkill.help.realTarget(configDir: base.appendingPathComponent(".claude-1").path)
        let b = BundledSkill.help.realTarget(configDir: base.appendingPathComponent(".claude-2").path)
        #expect(a == b)
        #expect(a == shared.resolvingSymlinksInPath().appendingPathComponent(BundledSkill.help.name).path)
    }

    @Test func bundledSourceRequiresSkillFile() throws {
        let app = try tempDir().appendingPathComponent("Agent Companion.app")
        #expect(BundledSkill.help.source(appBundle: app.path) == nil)
        #expect(BundledSkill.help.source(appBundle: nil) == nil)
        try write("x", app.appendingPathComponent("Contents/Resources/skills/agent-companion/SKILL.md"))
        #expect(BundledSkill.help.source(appBundle: app.path) != nil)
    }

    @Test func eachSkillHasItsOwnFolder() throws {
        let base = try tempDir()
        let profile = base.appendingPathComponent(".claude").path
        for skill in BundledSkill.all {
            let src = base.appendingPathComponent("bundle/\(skill.name)")
            try write(skill.name, src.appendingPathComponent("SKILL.md"))
            #expect(try skill.install(from: src, configDir: profile) == .installed)
        }
        #expect(try BundledSkill.openItems.remove(configDir: profile) == .removed)
        #expect(read(BundledSkill.help.target(configDir: profile).appendingPathComponent("SKILL.md")) == "agent-companion")
        #expect(!fm.fileExists(atPath: BundledSkill.openItems.target(configDir: profile).path))
    }
}
