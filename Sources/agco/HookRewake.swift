import AgtCore
import AgtLive
import ArgumentParser
import Darwin
import Foundation

/// `agco hook rewake`: watch for an idle session, installed by `agco hook install` as an `asyncRewake` hook on
/// SessionStart and Stop. Claude Code leaves it running without displaying anything. As soon as the daemon has a
/// message for the session (a thread it holds, a room), it writes it to stderr and exits with code 2: Claude Code
/// then wakes the model with that text, and the terminal shows only one line of it (`HookInstaller.rewakeSummary`).
///
/// One watch per Claude Code process, not per session identifier: after `/clear`, a compaction or a resume,
/// the same process carries a new identifier, and Claude Code no longer relays the output of the old one's watch
/// (seen on the old bus on 2026-11-25). The new watch takes over, the old one notices and steps aside.
/// Nothing is acknowledged before being written: a message seen by a replaced watch stays in the queue.
///
/// Why a process, when the old bus banned the background watcher (reaped when the machine runs low on
/// memory): this one is restarted at the end of every turn by Stop, and if it dies, the worst case is delivery
/// on the next turn by UserPromptSubmit, as without a watch.
struct HookRewakeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rewake",
        abstract: L("Watch for an idle session (asyncRewake hook on SessionStart and Stop): wakes it up when a message is waiting for it."),
        shouldDisplay: false)
    func run() throws { HookRewake.run() }
}

enum HookRewake {
    /// Seconds between two polls: one call to the daemon over a local socket, without a model turn.
    static let interval: TimeInterval = 5
    /// Stops on its own under the hook timeout (`HookInstaller.rewakeTimeout`, 12 h).
    static let maxAge: TimeInterval = 11.5 * 3600

    static func run() -> Never {
        let input = FileHandle.standardInput.readData(upToCount: 1 << 20)
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let sid = o["session_id"] as? String, !sid.isEmpty else { exit(0) }
        let owner = claudePID()
        let transcript = (o["transcript_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let dir = AgtPaths().supportDir.appendingPathComponent("rewake", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Watches killed by a signal (terminal closed): their file remains. That of a vanished process is removed here.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            if let pid = pid_t(name), !Processes.isAlive(pid) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
        let file = dir.appendingPathComponent("\(owner)")
        let me = "\(getpid()) \(sid)"
        // Stop fires at the end of every turn: one live watch for the same session is enough.
        if let cur = holder(file), cur.sid == sid, Processes.isAlive(cur.pid) { exit(0) }
        guard (try? me.write(to: file, atomically: true, encoding: .utf8)) != nil else { exit(0) }

        var params: [String: JSONValue] = ["session": .string(sid), "wake": .bool(true)]
        if let cwd = o["cwd"] as? String, !cwd.isEmpty { params["cwd"] = .string(cwd) }
        let client = AgtClient()
        let start = Date()
        func mine() -> Bool { (try? String(contentsOf: file, encoding: .utf8)) == me }
        func leave(_ code: Int32) -> Never {
            if mine() { try? FileManager.default.removeItem(at: file) }
            exit(code)
        }
        while true {
            guard mine() else { exit(0) }                       // replaced by the watch of a new identifier
            guard Processes.isAlive(owner), Date().timeIntervalSince(start) < maxAge else { leave(0) }
            // Daemon stopped or restarted (update): retry quietly, delivery on the next turn still stands.
            if let r = try? client.call("rooms.inbox.take", .object(params), timeout: 10),
               let out = r["output"]?.stringValue, !out.isEmpty {
                guard mine() else { exit(0) }                   // replaced during the poll: nothing is acknowledged
                // Where the transcript ends before Claude Code sees the output: the daemon reads from there to check the
                // messages reached the model, and puts them back in the queue otherwise (`WakeDelivery`).
                let offset = transcript.flatMap { WakeDelivery.size(path: $0) }
                FileHandle.standardError.write(Data((out + "\n").utf8))
                try? FileHandle.standardError.synchronize()
                if let ids = r["ids"], ids.arrayValue?.isEmpty == false {
                    var ack: [String: JSONValue] = ["ids": ids, "wake": true]
                    if let transcript, let offset, let marker = out.split(separator: "\n").first.map(String.init) {
                        ack["wake_check"] = ["session": .string(sid), "transcript": .string(transcript),
                                             "offset": .int(Int64(offset)), "marker": .string(marker)]
                    }
                    _ = try? client.call("rooms.inbox.ack", .object(ack), timeout: 10)
                }
                leave(2)
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    /// Watch registered for this process: "<pid> <session>".
    static func holder(_ file: URL) -> (pid: pid_t, sid: String)? {
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
        return (pid, parts[1])
    }

    /// The Claude Code process that launched the hook: the first ancestor named `claude`, otherwise the direct parent.
    static func claudePID() -> pid_t {
        var pid = getppid()
        for _ in 0..<4 {
            guard let p = Processes.info(pid: pid) else { break }
            if p.comm.hasPrefix("claude") { return pid }
            guard p.ppid > 1 else { break }
            pid = p.ppid
        }
        return getppid()
    }
}
