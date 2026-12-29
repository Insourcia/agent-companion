import AgtCore
import AgtLifecycle
import AgtTools
import Foundation

/// Moving the recent sessions of a profile to another (`Transfer.switchSessions`): the plan, then the run in the
/// background (a busy session can take up to 15 min to finish its turn), followed with `sessions.switch_status`.
extension Services {
    final class SwitchRun: @unchecked Sendable {
        private let lock = NSLock()
        private var state: [String: JSONValue] = ["running": false]
        func set(_ f: (inout [String: JSONValue]) -> Void) { lock.withLock { f(&state) } }
        var snapshot: JSONValue { lock.withLock { .object(state) } }
    }
    static let switchRun = SwitchRun()

    static func registerSwitchMethods(_ d: Daemon) {
        func profiles(_ p: JSONValue?) throws -> (ProfileRow, ProfileRow) {
            guard let f = p?["from"]?.stringValue, let t = p?["to"]?.stringValue else { throw AgtError.invalid(L("from and to expected")) }
            let from = try transfer.profile(f), to = try transfer.profile(t)
            guard from.id != to.id else { throw AgtError.invalid(L("the source and target profiles are the same")) }
            return (from, to)
        }

        d.server.register("sessions.switch_plan") { p in
            let (from, to) = try profiles(p)
            let items = try transfer.switchPlan(from: from, sinceHours: p?["since_hours"]?.doubleValue ?? 24)
            let hooks = HookInstaller.missing(configDir: to.configDir).filter { !HookInstaller.missing(configDir: from.configDir).contains($0) }
            return ["from": .string(from.displayLabel), "to": .string(to.displayLabel), "items": try JSONValue.from(items),
                    "missing_hooks": .array(hooks.map { .string($0) }),
                    "missing_mcp": .array(ProfileSetup.missingMCP(from: from.configDir, to: to.configDir).map { .string($0) })]
        }

        d.server.register("sessions.switch") { p in
            let (from, to) = try profiles(p)
            let ids = try (p?["ids"]?.stringArray ?? []).map { try d.resolveSession($0) }
            guard !ids.isEmpty else { throw AgtError.invalid(L("no session chosen")) }
            var busy = false
            switchRun.set { s in
                busy = s["running"]?.boolValue == true
                guard !busy else { return }
                s = ["running": true, "from": .string(from.displayLabel), "to": .string(to.displayLabel),
                     "total": .int(Int64(ids.count)), "items": .array([])]
            }
            guard !busy else { throw AgtError.refused(L("a move is already in progress")) }
            let localOK = p?["local_ok"]?.boolValue ?? false
            _ = try? d.db.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO settings(key, value) VALUES(?, ?)", arguments: [UsagePing.switchUsedKey, "\(nowMs())"])
            }
            DispatchQueue.global(qos: .utility).async {
                transfer.switchSessions(ids, from: from, to: to, localOK: localOK) { item in
                    switchRun.set { s in
                        let done = (s["items"]?.arrayValue ?? []) + [(try? JSONValue.from(item)) ?? .null]
                        s["items"] = .array(done)
                    }
                    d.server.notifyChanged(["switch"])
                }
                switchRun.set { $0["running"] = false }
                d.server.notifyChanged(["switch", "sessions"])
            }
            return ["started": .int(Int64(ids.count))]
        }

        d.server.register("sessions.switch_status") { _ in switchRun.snapshot }
    }
}
