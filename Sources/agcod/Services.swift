import AgtCore
import AgtIngest
import AgtLifecycle
import AgtLive
import Foundation
import GRDB

typealias GRDBPool = DatabasePool
nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []

/// Starts the daemon services, milestone by milestone.
enum Services {
    nonisolated(unsafe) static var ingest: IngestService!

    /// A fixed set of profiles (`AGT_PROFILES`, tests and benchmark) leaves opencode out, as does `AGT_OPENCODE=0`.
    /// `AGT_OPENCODE=1` keeps it with a fixed set.
    static var readsOpenCode: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["AGT_OPENCODE"].map { $0 != "0" } ?? (env["AGT_PROFILES"] == nil)
    }

    static func start(_ d: Daemon) {
        let source = ClaudeCodeSource()
        let ingester = Ingester(db: d.db, source: source, paths: d.paths)
        ingester.onChange = { d.server.notifyChanged($0) }
        let openCode = readsOpenCode ? OpenCodeIngester(ingester: ingester) : nil
        let svc = IngestService(ingester: ingester, openCode: openCode)
        ingest = svc
        d.ingestStatus = { svc.currentStatus() }
        startEvents(d)
        let interval = Double(ProcessInfo.processInfo.environment["AGT_SCAN_INTERVAL"] ?? "") ?? 60
        svc.start(scanInterval: interval)
        startLifecycle(d, ingest: svc)
        startSessionMonitor(d)
        startLLM(d)
        startMerge(d)
        startBus(d)
        startQuota(d)
        startDest(d)
        registerToolsMethods(d)
        registerProfileMethods(d)
        registerAskMethods(d)
        registerHookMethods(d)
        registerPermissionMethods(d)
        registerAwakeMethods(d)
        registerRoomInboxMethods(d)
        registerHelpSkillMethods(d)
        registerOpenItemsMethods(d)
        registerCheckoutMethods(d)
        startUsagePing(d)
        startMCPBridge(d)
        startToolbelt(d)
        wireEventSources(d)
        startPeer(d)

        d.server.register("daemon.reindex") { p in
            let sid = try p?["session"]?.stringValue.map { try d.resolveSession($0) }
            let t0 = Date()
            let c = try svc.reindex(sessionID: sid)
            d.server.notifyChanged(["sessions", "messages", "search_docs"])
            return ["files": .int(Int64(c.files)), "inserted": .int(Int64(c.inserted)), "errors": .int(Int64(c.errors)),
                    "elapsed_ms": .int(Int64(Date().timeIntervalSince(t0) * 1000))]
        }
        d.server.register("daemon.scan") { _ in
            let sem = DispatchSemaphore(value: 0)
            var st = IngestStatus()
            svc.scanNow { st = $0; sem.signal() }
            sem.wait()
            return try JSONValue.from(st)
        }
        d.server.register("profiles.set") { p in
            guard let id = p?["id"]?.intValue else { throw AgtError.invalid(L("id expected")) }
            try d.db.write { db in
                if let e = p?["enabled"]?.boolValue {
                    try db.execute(sql: "UPDATE profiles SET enabled=? WHERE id=?", arguments: [e ? 1 : 0, id])
                }
                if let l = p?["label"]?.stringValue {
                    try db.execute(sql: "UPDATE profiles SET label=? WHERE id=?", arguments: [l, id])
                }
            }
            d.server.notifyChanged(["profiles"])
            svc.scanNow { _ in }
            if p?["enabled"]?.boolValue == true { helpSkillQueue.async { syncHelpSkill(d) } }
            return ["ok": true]
        }
    }
}

extension Daemon {
    /// Full identifier, or unique prefix.
    func resolveSession(_ s: String) throws -> String {
        let ids = try db.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM sessions WHERE id LIKE ? || '%' AND deleted_at IS NULL LIMIT 2", arguments: [s])
        }
        if ids.count == 1 { return ids[0] }
        if ids.isEmpty { throw AgtError.notFound(L(format: "unknown session %@", s)) }
        throw AgtError.invalid(L(format: "ambiguous prefix %@", s))
    }
}
