@testable import AgtCore
import Foundation
import Testing

/// The kit files of a team were named in French (`etat.json`, `publie.json`): the first read moves them
/// to their English name, so an install made by an earlier version is still known.
@Suite struct KitFilesMigrationTests {
    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func installer(_ dir: URL) -> KitInstaller {
        KitInstaller(team: "e_essai", teamName: "Essai", dir: dir,
                     tools: KitTools(claude: nil, npx: nil, home: dir) { _, _, _, _ in (0, "") })
    }

    @Test func theInstallStateIsMovedToStateJSON() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var old = KitInstallState()
        old.version = 3; old.digest = "abc"; old.skills = ["s1": "gitlab.com/equipe/skills"]
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("etat.json"))

        let inst = installer(dir)
        #expect(inst.stateURL.lastPathComponent == "state.json")
        let state = inst.loadState()
        #expect(state == old)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("etat.json").path))
        #expect(FileManager.default.fileExists(atPath: inst.stateURL.path))

        var next = state; next.version = 4
        try inst.saveState(next)
        #expect(inst.loadState().version == 4)
    }

    @Test func savingFirstDoesNotLeaveTheOldFileBehind() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try JSONEncoder().encode(KitInstallState()).write(to: dir.appendingPathComponent("etat.json"))
        var s = KitInstallState(); s.version = 2
        try installer(dir).saveState(s)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("etat.json").path))
        #expect(installer(dir).loadState().version == 2)
    }

    @Test func thePublishedKitIsMovedToPublishedJSON() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"version":2}"#.utf8).write(to: dir.appendingPathComponent("publie.json"))

        let url = KitInstaller.publishedURL(in: dir)
        #expect(url.lastPathComponent == "published.json")
        #expect(try String(contentsOf: url, encoding: .utf8) == #"{"version":2}"#)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("publie.json").path))
    }

    @Test func aNewerFileIsNeverReplacedByTheOldOne() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("ancien".utf8).write(to: dir.appendingPathComponent("publie.json"))
        try Data("nouveau".utf8).write(to: dir.appendingPathComponent("published.json"))
        let url = KitInstaller.publishedURL(in: dir)
        #expect(try String(contentsOf: url, encoding: .utf8) == "nouveau")
    }
}
