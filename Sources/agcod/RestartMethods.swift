import AgtCore
import AgtLifecycle
import Foundation

/// Restarting open sessions in place (`Transfer.restartSessions`), after a Claude Code update or a new model: the
/// plan, then the run in the background, followed with `sessions.restart_status`.
extension Services {
    static let restartRun = SwitchRun()
    nonisolated(unsafe) static var installedVersion: (String, Date)?
    static let installedLock = NSLock()

    /// `claude --version`, read again after 10 minutes: an update replaces the binary on disk.
    static func installedClaudeVersion() -> String {
        if let v = installedLock.withLock({ installedVersion }), Date().timeIntervalSince(v.1) < 600 { return v.0 }
        let v = ClaudeCLI.version()
        installedLock.withLock { installedVersion = (v, Date()) }
        return v
    }

    static func registerRestartMethods(_ d: Daemon) {
        d.server.register("sessions.restart_plan") { _ in
            let installed = installedClaudeVersion()
            let items = transfer.restartPlan(installed: installed)
            return ["installed": .string(installed), "items": try JSONValue.from(items),
                    "outdated": .int(Int64(items.filter(\.outdated).count))]
        }

        d.server.register("sessions.restart") { p in
            let ids = try (p?["ids"]?.stringArray ?? []).map { try d.resolveSession($0) }
            guard !ids.isEmpty else { throw AgtError.invalid(L("no session chosen")) }
            let model = p?["model"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            if let model, !Transfer.isModelArgument(model) { throw AgtError.invalid(L(format: "invalid model: %@", model)) }
            var busy = false
            restartRun.set { s in
                busy = s["running"]?.boolValue == true
                guard !busy else { return }
                s = ["running": true, "total": .int(Int64(ids.count)), "items": .array([])]
            }
            guard !busy else { throw AgtError.refused(L("a restart is already in progress")) }
            let localOK = p?["local_ok"]?.boolValue ?? false
            DispatchQueue.global(qos: .utility).async {
                transfer.restartSessions(ids, model: model, localOK: localOK) { item in
                    restartRun.set { s in
                        s["items"] = .array((s["items"]?.arrayValue ?? []) + [(try? JSONValue.from(item)) ?? .null])
                    }
                    d.server.notifyChanged(["restart"])
                }
                restartRun.set { $0["running"] = false }
                d.server.notifyChanged(["restart", "sessions"])
            }
            return ["started": .int(Int64(ids.count))]
        }

        d.server.register("sessions.restart_status") { _ in restartRun.snapshot }
    }
}
