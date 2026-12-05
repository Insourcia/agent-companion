import AgtCore
import AgtLifecycle
import AgtLive
import Foundation

/// Processes left running by closed sessions: list, stop, settings, history (`LeftoverCleaner`).
extension Services {
    nonisolated(unsafe) static var leftovers: LeftoverCleaner!

    static func startLeftovers(_ d: Daemon) {
        let c = LeftoverCleaner(lifecycle: lifecycle)
        c.onChange = { d.server.notifyChanged($0) }
        c.start()
        leftovers = c
        let s = d.server

        func settingsJSON(_ st: LeftoverCleaner.Settings) throws -> JSONValue { try JSONValue.from(st) }

        /// `fresh`: a new scan first (the command line); the app reads the last scan.
        s.register("leftovers.list") { p in
            let groups = c.list(fresh: p?["fresh"]?.boolValue ?? false)
            let count = groups.reduce(0) { $0 + $1.processes.count }
            return ["groups": try JSONValue.from(groups), "count": .int(Int64(count)),
                    "memory_bytes": .int(groups.reduce(0) { $0 + $1.memory_bytes }),
                    "settings": try settingsJSON(c.settings())]
        }
        /// `pid`, `session` (id, prefix or `unknown`) or `all: true`.
        s.register("leftovers.kill") { p in
            let target: LeftoverCleaner.Target
            if let pid = p?["pid"]?.intValue {
                target = .pid(Int32(truncatingIfNeeded: pid))
            } else if let sid = p?["session"]?.stringValue {
                target = .session(sid)
            } else if p?["all"]?.boolValue == true {
                target = .all
            } else {
                throw AgtError.invalid(L("pid, session or all expected"))
            }
            return try JSONValue.from(try c.stop(target, reason: .manual))
        }
        /// Without parameters, reads the settings; `auto_clean`, `delay_minutes`, `protected` (whole list),
        /// `protect` and `unprotect` (words) change them.
        s.register("leftovers.settings") { p in
            let change = ["auto_clean", "delay_minutes", "protected", "protect", "unprotect"].contains { p?[$0] != nil }
            guard change else { return try settingsJSON(c.settings()) }
            func words(_ k: String) -> [String] { p?[k]?.stringValue.map { [$0] } ?? p?[k]?.stringArray ?? [] }
            return try settingsJSON(try c.update(autoClean: p?["auto_clean"]?.boolValue, delayMinutes: p?["delay_minutes"]?.doubleValue,
                                                 protected: p?["protected"]?.arrayValue.map { _ in p?["protected"]?.stringArray ?? [] },
                                                 protect: words("protect"), unprotect: words("unprotect")))
        }
        s.register("leftovers.history") { p in
            .array(try c.history(days: Int(p?["days"]?.intValue ?? 14)).map { try JSONValue.from($0) })
        }
    }
}
