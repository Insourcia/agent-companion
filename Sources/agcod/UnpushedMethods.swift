import AgtCore
import Foundation
import GRDB

/// `git.unpushed`: what sessions of the last 14 days left on this Mac only (`Unpushed`). The scan runs git in every
/// repository and asks each remote for its branches: its result is kept 5 minutes, `refresh` forces a new one.
extension Services {
    static let unpushedQueue = DispatchQueue(label: "agcod.unpushed")
    nonisolated(unsafe) static var unpushedLast: Unpushed.Report?
    static let unpushedLife: Int64 = 300_000

    static func registerUnpushedMethods(_ d: Daemon) {
        d.server.register("git.unpushed") { p in
            let refresh = p?["refresh"]?.boolValue == true
            // One scan at a time: a second request waits for it and reads its result.
            let report = try unpushedQueue.sync { () throws -> Unpushed.Report in
                if !refresh, let last = unpushedLast, nowMs() - last.scannedAt < unpushedLife { return last }
                let since = nowMs() - Int64(Unpushed.days) * 86_400_000
                let (activity, live) = try d.db.read { db in
                    (try Unpushed.activity(db, since: since), Set(try String.fetchAll(db, sql: "SELECT session_id FROM live_processes WHERE session_id IS NOT NULL")))
                }
                let t0 = Date()
                let r = Unpushed.scan(activity, live: live)
                AgtLog.shared.info("travail non poussé : \(r.repos.count) dépôts, \(r.commits) commits, \(r.files) fichiers (\(Int(Date().timeIntervalSince(t0) * 1000)) ms)")
                unpushedLast = r
                return r
            }
            return try JSONValue.from(report)
        }
    }
}
