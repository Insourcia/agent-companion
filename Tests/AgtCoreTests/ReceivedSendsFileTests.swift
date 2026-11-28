@testable import AgtCore
import Foundation
import Testing

@Suite struct ReceivedSendsFileTests {
    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-recus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func theFrenchFileIsConvertedOnceToEnglishKeys() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = nowMs()
        let old = #"{"s1":{"type":"session","commande":"claude --resume s1","session":"s1","le":\#(now)},"f1":{"type":"fichier","chemin":"/tmp/a.txt","le":\#(now)}}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("envois-recus.json"))

        let all = ReceivedSendsFile.load(in: dir)
        #expect(all["s1"]?["command"]?.stringValue == "claude --resume s1")
        #expect(all["s1"]?["at"]?.intValue == now)
        #expect(all["f1"]?["path"]?.stringValue == "/tmp/a.txt")
        #expect(all["f1"]?["type"]?.stringValue == "fichier")
        #expect(all["s1"]?["commande"] == nil && all["f1"]?["le"] == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("envois-recus.json").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(ReceivedSendsFile.name).path))

        ReceivedSendsFile.record("s2", ["type": "session", "command": "claude --resume s2"], in: dir, now: now + 1)
        let again = ReceivedSendsFile.load(in: dir)
        #expect(Set(again.keys) == ["s1", "f1", "s2"])
        #expect(again["s2"]?["at"]?.intValue == now + 1)
    }

    @Test func entriesOlderThanThirtyDaysAreDropped() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = nowMs()
        ReceivedSendsFile.record("old", ["type": "fichier", "path": "/tmp/x"], in: dir, now: now - 31 * 86_400_000)
        ReceivedSendsFile.record("new", ["type": "fichier", "path": "/tmp/y"], in: dir, now: now)
        #expect(Set(ReceivedSendsFile.load(in: dir).keys) == ["new"])
    }
}
