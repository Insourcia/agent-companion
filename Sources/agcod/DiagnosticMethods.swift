import AgtCore
import AgtLive
import Darwin
import Foundation

/// `daemon.diagnostic` : rapport texte à joindre à un signalement (feuille de route B7). Voir `Diagnostic`.
extension Services {
    static func registerDiagnostic(_ d: Daemon) {
        d.server.register("daemon.diagnostic") { _ in
            .object(["text": .string(try diagnosticText(d))])
        }
        d.server.register("daemon.metrics") { _ in try JSONValue.from(d.server.metrics.snapshot()) }
    }

    static func diagnosticText(_ d: Daemon) throws -> String {
        var out = ["# Diagnostic Agent Companion", "",
                   "Généré le \(ISO8601DateFormatter().string(from: Date())). Aucun transcript. Les chemins sont ramenés à ~ ; les e-mails et ce qui a la forme d'un jeton ou d'un mot de passe sont masqués par motifs, sans garantie. Restent lisibles : noms de projets, de profils, d'équipes et de serveurs. Relis-le avant de l'envoyer.", ""]
        let st = try d.status()
        var u = utsname(); uname(&u)
        let arch = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        out += ["## Versions",
                "- démon \(st.daemon_version) · protocole \(st.protocol_version) · schéma \(st.schema_version)",
                "- macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(arch)",
                "- signature : \(st.signed_identity ?? "non signé")",
                "- démon en marche depuis \(Int(st.uptime_s)) s", ""]
        if let lc = lifecycle {
            out.append("## Terminal")
            out.append("- réglage : \(d.setting("terminal.app", as: String.self) ?? "auto") · nouveaux onglets : \(lc.preferred().name)")
            for k in TerminalKind.allCases {
                let drv = lc.driver(k)
                out.append("- \(k.name) : \(k.isInstalled ? (drv.isRunning ? "lancé" : "fermé") : "absent") · autorisation : \(drv.permission(ask: false).rawValue)")
            }
            out.append("")
        }
        out += StreamMetrics.diagnosticLines(d.server.metrics.snapshot()) + [""]
        out += try d.db.read { try Diagnostic.database($0) }
        for (name, url) in [("démon", d.paths.daemonLog), ("app", d.paths.logsDir.appendingPathComponent("app.log"))] {
            out += ["", "## Journal (\(name), 80 dernières lignes)"]
            out += Diagnostic.tail(url, lines: 80)
        }
        return out.joined(separator: "\n") + "\n"
    }
}
