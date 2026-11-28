import AgtCore
import AgtLive
import Darwin
import Foundation

/// `daemon.diagnostic`: text report to attach to a bug report (roadmap B7). See `Diagnostic`.
extension Services {
    static func registerDiagnostic(_ d: Daemon) {
        d.server.register("daemon.diagnostic") { _ in
            .object(["text": .string(try diagnosticText(d))])
        }
        d.server.register("daemon.metrics") { _ in try JSONValue.from(d.server.metrics.snapshot()) }
    }

    static func diagnosticText(_ d: Daemon) throws -> String {
        var out = [L("# Agent Companion diagnostic"), "",
                   L(format: "Generated on %@. No transcript. Paths are shortened to ~; e-mail addresses and anything shaped like a token or a password are masked by pattern, with no guarantee. Still readable: project, profile, team and server names. Read it over before sending it.",
                            ISO8601DateFormatter().string(from: Date())), ""]
        let st = try d.status()
        var u = utsname(); uname(&u)
        let arch = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        out += ["## Versions",
                L(format: "- daemon %@ · protocol %@ · schema %@", "\(st.daemon_version)", "\(st.protocol_version)", "\(st.schema_version)"),
                "- macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(arch)",
                L(format: "- signature: %@", st.signed_identity ?? L("unsigned")),
                L(format: "- daemon running for %lld s", Int(st.uptime_s)), ""]
        if let lc = lifecycle {
            out.append("## Terminal")
            out.append(L(format: "- setting: %@ · new tabs: %@", d.setting("terminal.app", as: String.self) ?? "auto", "\(lc.preferred().name)"))
            for k in TerminalKind.allCases {
                let drv = lc.driver(k)
                let state = k.isInstalled ? (drv.isRunning ? L("launched") : L("closed")) : L("not installed")
                out.append(L(format: "- %@: %@ · permission: %@", "\(k.name)", state, drv.permission(ask: false).rawValue))
            }
            out.append("")
        }
        out += StreamMetrics.diagnosticLines(d.server.metrics.snapshot()) + [""]
        out += try d.db.read { try Diagnostic.database($0) }
        for (name, url) in [(L("daemon"), d.paths.daemonLog), ("app", d.paths.logsDir.appendingPathComponent("app.log"))] {
            out += ["", L(format: "## Log (%@, last 80 lines)", name)]
            out += Diagnostic.tail(url, lines: 80)
        }
        return out.joined(separator: "\n") + "\n"
    }
}
