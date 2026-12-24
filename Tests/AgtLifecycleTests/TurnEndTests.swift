import AgtCore
@testable import AgtLifecycle
@testable import AgtLive
import Foundation
import Testing

/// A session whose turn is over keeps the `shell` status while a command it started runs in the background
/// (2026-12-24: a move waited for it with no way out of the sheet).
@Suite(.serialized) struct TurnEndTests {
    let sid = "ffffffff-6666-4666-8666-666666666666"

    /// A `sleep` process standing for Claude Code, with its registry file in profile p1.
    final class FakeSession {
        let sb: LSandbox
        let process = Process()
        let sid: String

        init(_ sid: String) throws {
            sb = try LSandbox()
            self.sid = sid
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            try process.run()
            try FileManager.default.createDirectory(at: sb.root.appendingPathComponent("p1/sessions"), withIntermediateDirectories: true)
        }
        deinit { process.terminate() }

        func live(_ status: String) throws -> LiveSession {
            let pid = process.processIdentifier
            let o: [String: Any] = ["pid": Int(pid), "sessionId": sid, "status": status, "statusUpdatedAt": nowMs()]
            let data = try JSONSerialization.data(withJSONObject: o)
            let dir = sb.root.appendingPathComponent("p1").path
            try data.write(to: URL(fileURLWithPath: "\(dir)/sessions/\(pid).json"), options: .atomic)
            let start = try #require(Processes.info(pid: pid)?.startSec)
            return LiveSession(entry: try JSONDecoder().decode(RegistryEntry.self, from: data), profileID: 1, configDir: dir,
                               startSec: start, tty: nil, memory: 0, childrenMemory: 0, cpuMs: 0, children: [])
        }
    }

    @Test func aBackgroundCommandHoldsOnlyASessionNobodyWasWarnedAbout() throws {
        let s = try FakeSession(sid)
        let l = try s.live("shell")
        #expect(s.sb.transfer.blockedAfterTurn(l, warned: true) == nil)
        #expect(s.sb.transfer.blockedAfterTurn(l, warned: false) != nil)
        #expect(Transfer.turnIsOver("shell") && Transfer.turnIsOver("idle") && !Transfer.turnIsOver("busy") && !Transfer.turnIsOver("waiting"))
        #expect(Transfer.backgroundCaution(l, []) != nil)
    }

    @Test func theWaitSettlesOnceTheTurnLeavesACommandRunning() throws {
        let s = try FakeSession(sid)
        let busy = try s.live("busy")
        let started = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { _ = try? s.live("shell") }
        #expect(s.sb.lifecycle.waitForTurnEnd(busy, requestedAt: nowMs(), settleOnBackground: true) == .background)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func stoppingItNeedsTheWarning() throws {
        let s = try FakeSession(sid)
        try s.sb.write("p1", sid, [s.sb.line("u-1", nil, sid, "hello")])
        try s.sb.ingester.fullScan()
        let l = try s.live("shell")
        #expect(throws: AgtError.self) { try s.sb.lifecycle.halt(l, note: nil, reason: .manual, requireIdle: true) }
        #expect(s.process.isRunning)
        _ = try s.sb.lifecycle.halt(l, note: nil, reason: .manual, requireIdle: true, allowBackground: true)
        s.process.waitUntilExit()
        #expect(!s.process.isRunning)
    }
}
