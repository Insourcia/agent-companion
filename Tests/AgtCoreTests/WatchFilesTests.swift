@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Is a session at rest within reach (`WatchFiles`), and since when has nothing happened in it (`HookState.lastEvent`)?
@Suite struct WatchFilesTests {
    @Test func onlyALiveWatchForTheSameSessionCounts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ claude: Int, _ text: String) throws { try text.write(to: dir.appendingPathComponent("\(claude)"), atomically: true, encoding: .utf8) }
        try write(100, "\(getpid()) s1")
        #expect(WatchFiles.isListening(session: "s1", pid: 100, in: dir))
        // Another session of the same process (after /clear), another process, no file.
        #expect(!WatchFiles.isListening(session: "s2", pid: 100, in: dir))
        #expect(!WatchFiles.isListening(session: "s1", pid: 101, in: dir))
        // Killed: its file stays behind.
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run(); gone.waitUntilExit()
        try write(102, "\(gone.processIdentifier) s1")
        #expect(!WatchFiles.isListening(session: "s1", pid: 102, in: dir))
        try write(103, "garbage")
        #expect(!WatchFiles.isListening(session: "s1", pid: 103, in: dir))
    }

    @Test func lastEventIsTheLastHookOfTheSession() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            #expect(try HookState.lastEvent(db, session: "s1") == nil)
            var h = HookState(sessionID: "s1"); h.updatedAt = 4200
            try h.save(db)
            #expect(try HookState.lastEvent(db, session: "s1") == 4200)
        }
    }
}
