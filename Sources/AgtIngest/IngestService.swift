import AgtCore
import CoreServices
import Foundation
import GRDB

/// Ingestion triggers (spec §4.4): FSEvents coalesced over 500 ms, full scan every 60 s.
public final class IngestService: @unchecked Sendable {
    public let ingester: Ingester
    let queue = DispatchQueue(label: "agcod.ingest", qos: .utility)
    let lock = NSLock()
    var status = IngestStatus()
    var pendingPaths = Set<String>()
    var flushScheduled = false
    var stream: FSEventStreamRef?
    var timer: DispatchSourceTimer?
    var watched: [String] = []
    /// Called after a pass that changed profiles or sessions.
    public var onProfilesChanged: (() -> Void)?
    /// Called at the end of each pass, with the identifiers of the sessions touched (for the follow-up tasks).
    public var onSessionsTouched: ((Set<String>) -> Void)?

    /// opencode sessions, read from its database (nil disables the source).
    let openCode: OpenCodeIngester?
    var openCodeTimer: DispatchSourceTimer?
    var openCodeStamp: Date?

    public init(ingester: Ingester, openCode: OpenCodeIngester? = nil) {
        self.ingester = ingester
        self.openCode = openCode
    }

    public func currentStatus() -> IngestStatus {
        lock.lock(); var s = status; lock.unlock()
        s.ignored_types = ingester.ignoredTypeCounts()
        s.ingest_errors = (try? ingester.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM ingest_errors") ?? 0 }) ?? 0
        return s
    }

    public func start(scanInterval: TimeInterval = 60) {
        queue.async {
            do {
                try self.ingester.syncProfiles()
                try Imports.runOnce(db: self.ingester.db)
            } catch {
                AgtLog.shared.error("profils/imports : \(error)")
            }
            self.scan()
            self.restartWatching()
            self.startOpenCode()
            self.backfillCacheSplit()
            self.backfillEffort()
            self.backfillLinks()
            self.backfillTaskOps()
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + scanInterval, repeating: scanInterval, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            _ = try? self.ingester.syncProfiles()
            self.scan()
            self.restartWatching()
        }
        t.resume()
        timer = t
    }

    /// Full scan; called on the ingestion queue.
    func scan() {
        if openCodeTimer != nil { scanOpenCode(force: true) }
        let t0 = DispatchTime.now()
        setStatus { $0.running = true; $0.files_done = 0 }
        do {
            let c = try ingester.fullScan { done, total in
                self.setStatus { $0.files_done = done; $0.files_total = total }
            }
            let ms = Int64((DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000)
            setStatus { $0.running = false; $0.last_full_scan_ms = ms; $0.last_scan_at = nowMs() }
            if c.created + c.appended + c.rewritten + c.disappeared > 0 {
                AgtLog.shared.info("balayage : \(c.files) fichiers, \(c.created) nouveaux, \(c.appended) ajouts, \(c.rewritten) réécrits, \(c.disappeared) disparus, \(c.inserted) messages, \(c.errors) erreurs, \(ms) ms")
            }
        } catch {
            setStatus { $0.running = false }
            AgtLog.shared.error("balayage : \(error)")
        }
    }

    /// Once after the upgrade to schema v7: cache breakdown of the responses already indexed.
    /// The `ingest.cache_split` setting records that it is done: a response whose line has disappeared from the
    /// transcript would stay without a breakdown, and must not cause the files to be reread at every startup.
    func backfillCacheSplit() {
        let db = ingester.db
        if (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='ingest.cache_split'") }) != nil { return }
        let t0 = Date()
        do {
            let n = try ingester.backfillCacheSplit()
            try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('ingest.cache_split', 'true') ON CONFLICT(key) DO UPDATE SET value=excluded.value") }
            AgtLog.shared.info("ventilation du cache : \(n) réponses complétées en \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            if n > 0 { ingester.onChange?(["messages"]) }
        } catch {
            AgtLog.shared.error("ventilation du cache : \(error)")
        }
    }

    /// Once after the upgrade to schema v21: effort and thinking of the already indexed responses of the last 30 days.
    /// The `ingest.effort` setting records that it is done, for the same reason as `ingest.cache_split`: a
    /// response from a Claude Code version that did not record the effort will stay without it.
    func backfillEffort() {
        let db = ingester.db
        if (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='ingest.effort'") }) != nil { return }
        let t0 = Date()
        do {
            let n = try ingester.backfillEffort()
            try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('ingest.effort', 'true') ON CONFLICT(key) DO UPDATE SET value=excluded.value") }
            AgtLog.shared.info("effort des réponses : \(n) complétées en \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            if n > 0 { ingester.onChange?(["messages"]) }
        } catch {
            AgtLog.shared.error("effort des réponses : \(error)")
        }
    }

    /// Once after the upgrade to schema v22 (`ingest.liens_v22`): links of subagents and resumes already indexed.
    func backfillLinks() {
        let db = ingester.db
        if (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='ingest.liens_v22'") }) != nil { return }
        let t0 = Date()
        do {
            let n = try ingester.backfillLinks()
            try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('ingest.liens_v22', 'true') ON CONFLICT(key) DO UPDATE SET value=excluded.value") }
            AgtLog.shared.info("liens des sous-agents : \(n.links), reprises : \(n.continuations), en \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            if n.links + n.continuations > 0 { ingester.onChange?(["sessions", "messages"]) }
        } catch {
            AgtLog.shared.error("liens des sous-agents : \(error)")
        }
    }

    /// Once after the upgrade to schema v23 (`ingest.taches_v23`): task lists of the sessions already indexed.
    func backfillTaskOps() {
        let db = ingester.db
        if (try? db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='ingest.taches_v23'") }) != nil { return }
        let t0 = Date()
        do {
            let n = try ingester.backfillTaskOps()
            try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('ingest.taches_v23', 'true') ON CONFLICT(key) DO UPDATE SET value=excluded.value") }
            AgtLog.shared.info("listes de tâches : \(n) mutations relues en \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            if n > 0 { ingester.onChange?(["messages"]) }
        } catch {
            AgtLog.shared.error("listes de tâches : \(error)")
        }
    }

    // MARK: opencode

    /// opencode writes to one SQLite database: its modification date is checked every 3 s (a stat, no read),
    /// and the database is read only when it changed. The 60 s full scan also covers a missed change.
    func startOpenCode() {
        guard let openCode else { return }
        do { try openCode.syncProfile() } catch { AgtLog.shared.error("opencode : profil : \(error)") }
        scanOpenCode(force: true)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: 3, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.scanOpenCode(force: false) }
        t.resume()
        openCodeTimer = t
    }

    func scanOpenCode(force: Bool) {
        guard let openCode else { return }
        if openCodeStamp == nil, openCode.isInstalled { _ = try? openCode.syncProfile() }
        let stamp = openCode.changeStamp()
        guard force || stamp != openCodeStamp else { return }
        openCodeStamp = stamp
        do {
            let (c, touched) = try openCode.scan()
            if c.inserted > 0 { AgtLog.shared.info("opencode : \(c.created) nouvelles, \(c.appended) ajouts, \(c.inserted) messages") }
            if !touched.isEmpty {
                onProfilesChanged?()
                onSessionsTouched?(touched)
            }
        } catch {
            AgtLog.shared.error("opencode : \(error)")
        }
    }

    public func scanNow(completion: @escaping (IngestStatus) -> Void) {
        queue.async { self.scan(); completion(self.currentStatus()) }
    }

    public func reindex(sessionID: String?) throws -> IngestCounters {
        try queue.sync {
            setStatus { $0.running = true }
            defer { setStatus { $0.running = false } }
            return try ingester.reindex(sessionID: sessionID)
        }
    }

    func setStatus(_ f: (inout IngestStatus) -> Void) {
        lock.lock(); f(&status); lock.unlock()
    }

    // MARK: FSEvents

    func restartWatching() {
        let dirs: [String] = ((try? ingester.db.read { try ProfileRow.fetchAll($0) }) ?? [])
            .filter { $0.enabled && $0.agent == ingester.source.agent }
            .flatMap { ingester.source.watchedDirectories(configDir: $0.configDir) }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard dirs != watched else { return }
        if let s = stream {
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil
        }
        watched = dirs
        guard !dirs.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<IngestService>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self)
            var list: [String] = []
            for i in 0..<count { if let p = arr[i] as? String { list.append(p) } }
            me.enqueue(list)
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, cb, &ctx, dirs as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                          0.2, flags) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    /// Events are coalesced over 500 ms before processing.
    func enqueue(_ list: [String]) {
        var any = false
        for p in list where p.hasSuffix(".jsonl") || p.hasSuffix(".json") {
            pendingPaths.insert(p); any = true
        }
        guard any, !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + 0.5) { self.flushPending() }
    }

    /// `sessions/*.json` paths of the registry: forwarded to the live state.
    public var onRegistryChange: (() -> Void)?

    func flushPending() {
        let paths = pendingPaths
        pendingPaths.removeAll()
        flushScheduled = false
        var registry = false
        var touched = Set<String>()
        for p in paths.sorted() {
            if p.hasSuffix(".json") {
                if p.contains("/sessions/") && !p.hasSuffix(".key") { registry = true }
                continue
            }
            do {
                let c = try ingester.ingest(path: p)
                if c.inserted > 0 || c.disappeared > 0, let t = ingester.source.describe(path: p, configDir: "") { touched.insert(t.sessionID) }
            } catch {
                AgtLog.shared.error("ingestion d'un fichier : \(error)")
            }
        }
        if registry { onRegistryChange?() }
        if !touched.isEmpty { onSessionsTouched?(touched) }
    }
}
