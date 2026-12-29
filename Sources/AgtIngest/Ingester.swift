import AgtCore
import Foundation
import GRDB

/// A message ready to be written.
struct ParsedMessage {
    var uuid: String
    var parentUuid: String?
    var type: String
    var role: String?
    var ts: Int64?
    var model: String?
    var tokensIn: Int64?
    var tokensOut: Int64?
    var cacheWrite: Int64? = nil
    var cacheWrite1h: Int64? = nil
    var cacheRead: Int64? = nil
    /// Turn effort and thinking share of the output (schema v21), on the line that carries the usage.
    var effort: String? = nil
    var thinkingTokens: Int64? = nil
    var text: String?
    var isMeta: Bool
    var toolResultLen: Int
    var toolError: Bool
    var toolCalls: [(id: String?, name: String, summary: String)]
    var files: [(path: String, op: String)]
    var byteOffset: Int64
    var version: String?
    /// Subagent of an `isSidechain` line of the main transcript (otherwise the file's).
    var subagentID: String? = nil
    var subagentType: String? = nil
    /// `Task` / `Agent` calls of this message, and the subagents announced in its tool results.
    var agentCalls: [AgentCall] = []
    var launched: [(agentID: String, toolUseID: String)] = []
    /// Task list mutations carried by this message.
    var taskOps: [TaskOp] = []
}

/// Session information collected along the lines.
struct SessionFacts {
    var cwd: String?
    var gitBranch: String?
    var version: String?
    var aiTitle: String?
    var customTitle: String?
    var costUSD: Double?
    var costTokensIn: Int64?
    var costTokensOut: Int64?
}

public struct IngestCounters: Sendable {
    public var files = 0, unchanged = 0, appended = 0, rewritten = 0, created = 0, disappeared = 0
    public var lines = 0, inserted = 0, duplicates = 0, errors = 0, bytesRead: Int64 = 0
    public init() {}
}

/// Transcript ingestion (spec §4): a single writer, batches of ~2,000 lines, resume from the cursor.
public final class Ingester: @unchecked Sendable {
    public let db: DatabasePool
    public let source: AgentSource
    public let paths: AgtPaths
    /// Lines per transaction: ~2,000 in steady state (§4.2); 25,000 for the first ingestion
    /// of a copy, otherwise WAL checkpoints dominate (measured: 170 s instead of < 30 s).
    let batchLines = 2000
    let bulkBatchLines = Int(ProcessInfo.processInfo.environment["AGT_BULK_LINES"] ?? "") ?? 25000
    let maxTextBytes = 100_000
    let summaryBytes = 500
    let lock = NSLock()
    var ignoredTypes: [String: Int] = [:]
    var excludedPaths = Set<String>()
    let excludedCwd: String
    /// Called after each batch written (tables touched), for `db.changed` events.
    public var onChange: (([String]) -> Void)?

    public init(db: DatabasePool, source: AgentSource, paths: AgtPaths) {
        self.db = db
        self.source = source
        self.paths = paths
        self.excludedCwd = paths.llmRunsDir.normalizedPath
    }

    public func ignoredTypeCounts() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return ignoredTypes
    }

    // MARK: Profils

    /// Registers the discovered profiles. On first launch (no known profile), those with a
    /// transcript less than 90 days old are enabled; after that a new profile arrives disabled (§4.1).
    /// Reads a folder's account; replaceable in tests.
    public var accountReader: (String) -> ClaudeAccount? = { ClaudeAccount.read(configDir: $0) }

    /// Records the Claude account of each profile. On the first read, quota samples without an account are
    /// attached to it; an account change (a `/login` to another account) is logged, and subsequent samples
    /// carry the new account. An unreadable account file changes nothing.
    /// Each account seen is also recorded in `profile_accounts` (`AccountSwitch.record`).
    static func syncAccounts(_ db: Database, read: (String) -> ClaudeAccount?, at: Int64 = nowMs()) throws {
        for p in try ProfileRow.fetchAll(db) where p.agent == "claude-code" {
            guard let a = read(p.configDir) else { continue }
            try AccountSwitch.record(db, profileID: p.id, account: a, at: at)
            if p.accountUUID == a.uuid && p.accountEmail == a.email { continue }
            try db.execute(sql: "UPDATE profiles SET account_uuid=?, account_email=? WHERE id=?", arguments: [a.uuid, a.email, p.id])
            if let old = p.accountUUID, old != a.uuid {
                AgtLog.shared.info("profil \(p.displayLabel) : compte changé (\(old.prefix(8)) → \(a.uuid.prefix(8))), noté dans profile_accounts")
            } else if p.accountUUID == nil {
                try db.execute(sql: "UPDATE quota_readings SET account_uuid=? WHERE profile_id=? AND account_uuid IS NULL", arguments: [a.uuid, p.id])
            }
        }
    }

    @discardableResult
    public func syncProfiles() throws -> [ProfileRow] {
        let candidates = source.discoverProfiles()
        let horizon = Date().addingTimeInterval(-90 * 86400)
        return try db.write { db in
            let known = try Int.fetchOne(db, sql: "SELECT count(*) FROM profiles") ?? 0
            for c in candidates {
                let enabled = known == 0 ? ((c.lastTranscriptAt ?? .distantPast) > horizon) : false
                try db.execute(sql: """
                    INSERT INTO profiles(agent, config_dir, label, enabled, discovered_at) VALUES(?, ?, ?, ?, ?)
                    ON CONFLICT(config_dir) DO NOTHING
                    """, arguments: [source.agent, c.configDir, c.label, enabled ? 1 : 0, nowMs()])
            }
            try Self.syncAccounts(db, read: accountReader)
            return try ProfileRow.fetchAll(db)
        }
    }

    // MARK: Balayage

    /// Full scan of the active profiles. Returns the counters.
    public func fullScan(progress: ((Int, Int) -> Void)? = nil) throws -> IngestCounters {
        let profiles = try db.read { try ProfileRow.fetchAll($0).filter { $0.enabled && $0.agent == source.agent } }
        var files: [(TranscriptFile, ProfileRow)] = []
        for p in profiles {
            for t in source.transcripts(configDir: p.configDir) { files.append((t, p)) }
        }
        // The longest copy of a session goes first: the others only find its uuids again.
        files.sort { $0.0.size != $1.0.size ? $0.0.size > $1.0.size : $0.0.path < $1.0.path }
        var c = IngestCounters()
        var plans: [FilePlan] = []
        for (t, p) in files {
            if let plan = try plan(file: t, profile: p, counters: &c) { plans.append(plan) }
        }
        // No automatic checkpoint during the scan: a single one at the end of the pass (measured: 86 s → 33 s
        // on 3.6 GB, the checkpoints kept rewriting the same pages).
        if !plans.isEmpty {
            try db.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_autocheckpoint=0") }
            do {
                try run(plans: plans, counters: &c) { done in progress?(files.count - plans.count + done, files.count) }
            } catch {
                try? endBulk(truncate: false)
                throw error
            }
            try endBulk(truncate: c.created > 0 || c.rewritten > 0)
        }
        progress?(files.count, files.count)
        // Transcripts disparus.
        let present = Set(files.map(\.0.path))
        let enabledIDs = profiles.map(\.id)
        let gone: [(Int64, String)] = try db.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, transcript_path, profile_id FROM session_copies WHERE state IS NOT 'gone'
                """)
            return rows.compactMap { r in
                let pid: Int64 = r["profile_id"]
                let path: String = r["transcript_path"]
                return enabledIDs.contains(pid) && !present.contains(path) ? (r["id"], path) : nil
            }
        }
        for (id, path) in gone {
            if !FileManager.default.fileExists(atPath: path) {
                try markDisappeared(copyID: id)
                c.disappeared += 1
            } else if source.describe(path: path, configDir: "") == nil {
                // Indexed by an earlier version that took it for a copy (remote control snapshot): forgotten.
                try forgetCopy(copyID: id)
            }
        }
        return c
    }

    /// Removes a copy that is not one: its messages stay, attached to no copy.
    func forgetCopy(copyID: Int64) throws {
        try db.write { db in
            let sid = try String.fetchOne(db, sql: "SELECT session_id FROM session_copies WHERE id=?", arguments: [copyID])
            try db.execute(sql: "DELETE FROM session_copies WHERE id=?", arguments: [copyID])
            if let sid { try Self.updateCopyStates(db, sessionID: sid) }
        }
        onChange?(["session_copies"])
    }

    func endBulk(truncate: Bool) throws {
        try db.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint=8000")
            _ = try? db.checkpoint(truncate ? .truncate : .passive)
        }
    }

    /// Handles a single path reported by FSEvents.
    public func ingest(path: String) throws -> IngestCounters {
        var c = IngestCounters()
        let profiles = try db.read { try ProfileRow.fetchAll($0).filter { $0.enabled && $0.agent == source.agent } }
        guard let p = profiles.first(where: { path.hasPrefix(source.projectsDirPrefix($0.configDir)) }),
              var t = source.describe(path: path, configDir: p.configDir) else { return c }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path), let size = attrs[.size] as? Int64 {
            t.size = size
            try ingest(file: t, profile: p, counters: &c)
        } else if let id = try db.read({ try Int64.fetchOne($0, sql: "SELECT id FROM session_copies WHERE transcript_path=?", arguments: [path]) }) {
            try markDisappeared(copyID: id)
            c.disappeared += 1
        }
        return c
    }

    func markDisappeared(copyID: Int64) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE session_copies SET state='gone' WHERE id=?", arguments: [copyID])
            if let sid = try String.fetchOne(db, sql: "SELECT session_id FROM session_copies WHERE id=?", arguments: [copyID]) {
                try Self.updateCopyStates(db, sessionID: sid)
            }
        }
        onChange?(["session_copies"])
    }

    // MARK: One file

    struct FilePlan {
        var file: TranscriptFile
        var profile: ProfileRow
        var size: Int64
        var headHash: String
        var start: Int64
        var rewrite: Bool
        var copyID: Int64?
        var subagent: SubagentMeta?
        var subagentType: String? { subagent?.type }
    }

    struct ParsedBatch {
        var plan: FilePlan
        var messages: [ParsedMessage] = []
        var facts = SessionFacts()
        var errors: [(Int64, String)] = []
        var endOffset: Int64 = 0
        var lines = 0
        var bytes: Int64 = 0
        var final = false
        var excluded = false
        /// Subagent links collected in this batch.
        var links: [SubagentLink] = []
        /// Sessions in which this one was resumed (`continued-in`): they copy its history.
        var continuedIn: [String] = []
        /// `summary` titles (old formats), only one per `leafUuid`: the last one read.
        var summaries: [String: String] = [:]
    }

    /// Decides how to handle a copy (§4.2); nil if it has not changed.
    func plan(file t: TranscriptFile, profile: ProfileRow, counters c: inout IngestCounters) throws -> FilePlan? {
        c.files += 1
        if excludedPaths.contains(t.path) { c.unchanged += 1; return nil }
        // Copies from "Demander à cette session…": recorded before they are created, never ingested.
        if try db.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_forks WHERE fork_id=?)", arguments: [t.sessionID]) }) == true {
            c.unchanged += 1; return nil
        }
        let fd = open(t.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let size = Int64(st.st_size)
        // Hash of the first 64 KB, stored as "length:hash": a file shorter than 64 KB that grows
        // keeps the same prefix, hence the same hash over the stored length.
        let headHash = Self.headHash(fd: fd, length: 65536)
        let existing = try db.read { db in
            try Row.fetchOne(db, sql: "SELECT id, byte_cursor, head_hash, state FROM session_copies WHERE transcript_path=?",
                             arguments: [t.path])
        }
        var p = FilePlan(file: t, profile: profile, size: size, headHash: headHash, start: 0, rewrite: false, copyID: nil,
                         subagent: t.subagentID.flatMap { readSubagentMeta(transcript: t.path, agentID: $0) })
        if let e = existing {
            let id: Int64 = e["id"], cursor: Int64 = e["byte_cursor"], hh: String? = e["head_hash"], state: String? = e["state"]
            p.copyID = id
            let sameHead = Self.sameHead(stored: hh, fd: fd, size: size)
            if sameHead && size == cursor && hh == headHash {
                c.unchanged += 1
                if state == "gone" {   // fichier revenu
                    try db.write { db in
                        try db.execute(sql: "UPDATE session_copies SET state='identical' WHERE id=?", arguments: [id])
                        try Self.updateCopyStates(db, sessionID: t.sessionID)
                    }
                }
                return nil
            }
            if sameHead && size > cursor {
                p.start = cursor; c.appended += 1
            } else {
                p.rewrite = true; c.rewritten += 1
            }
        } else {
            c.created += 1
        }
        return p
    }

    /// Reads and decodes a copy from its cursor, without touching the database. `emit` receives the batches in order.
    func parse(_ plan: FilePlan, decoder: JSONDecoder, emit: (ParsedBatch) -> Void) {
        let fd = open(plan.file.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        lseek(fd, off_t(plan.start), SEEK_SET)
        let limit = plan.start == 0 ? bulkBatchLines : batchLines
        var batch = ParsedBatch(plan: plan)
        var facts = SessionFacts()
        var offset = plan.start
        var seenRequestIDs = Set<String>()
        var lineCount = 0
        var excluded = false
        var sidechains = SidechainLinker()
        var lineLinked = false
        var agentCallIDs = Set<String>()
        let isSubagentFile = plan.file.subagentID != nil
        let reader = LineReader(fd: fd)
        reader.forEachLine { raw, consumed in
            let lineOffset = offset
            offset += Int64(consumed)
            batch.bytes += Int64(consumed)
            if raw.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return true }
            batch.lines += 1
            lineCount += 1
            let data = Data(bytes: raw.baseAddress!, count: raw.count)
            guard let ev = try? decoder.decode(Event.self, from: data) else {
                batch.errors.append((lineOffset, "ligne JSON illisible"))
                return true
            }
            let hadCwd = facts.cwd != nil
            self.absorb(ev, into: &facts)
            // `claude -p` sessions of the LLM engine and throwaway sessions of the merge test (subfolders):
            // never ingested (§7.4).
            if !hadCwd, let cwd = facts.cwd.map(normalizeCwd), cwd == self.excludedCwd || cwd.hasPrefix(self.excludedCwd + "/") {
                excluded = true
                return false
            }
            switch ev.type {
            case "summary":
                if let leaf = ev.leafUuid, let text = ev.summary, !text.isEmpty { batch.summaries[leaf] = text }
            case "continued-in":
                if !isSubagentFile, let next = ev.continuedInSessionId, !batch.continuedIn.contains(next) { batch.continuedIn.append(next) }
            default:
                break
            }
            if var m = self.extract(ev, offset: lineOffset, seenRequestIDs: &seenRequestIDs, agentCallIDs: agentCallIDs) {
                if isSubagentFile {
                    // Link carried by the line (SDK formats), when there is no `.meta.json`.
                    if !lineLinked, let p = ev.parentToolUseId, !p.isEmpty, let aid = plan.file.subagentID {
                        batch.links.append(SubagentLink(subagentID: aid, toolUseID: p, description: nil, explicit: true))
                        lineLinked = true
                    }
                } else if ev.isSidechain == true {
                    let root: String? = { if case .string(let s)? = ev.message?.content, m.type == "user" { return s }; return nil }()
                    let r = sidechains.resolve(uuid: m.uuid, parentUuid: m.parentUuid, parentToolUseID: ev.parentToolUseId, rootPrompt: root)
                    m.subagentID = r.key
                    m.subagentType = r.type
                    if let l = r.link { batch.links.append(l) }
                } else {
                    for c in m.agentCalls { sidechains.noteCall(c); agentCallIDs.insert(c.toolUseID) }
                    for (aid, tu) in m.launched {
                        let c = sidechains.calls[tu]
                        batch.links.append(SubagentLink(subagentID: aid, toolUseID: tu, description: c?.description, explicit: false))
                    }
                }
                batch.messages.append(m)
            }
            if lineCount % limit == 0 {
                batch.facts = facts
                batch.endOffset = offset
                emit(batch)
                batch = ParsedBatch(plan: plan)
            }
            return true
        }
        batch.facts = facts
        batch.endOffset = offset
        batch.final = true
        batch.excluded = excluded
        emit(batch)
    }

    /// Runs plans: several files decoded in parallel, a single writer that groups the available batches
    /// into one transaction.
    func run(plans: [FilePlan], counters c: inout IngestCounters, progress: ((Int) -> Void)? = nil) throws {
        let buffer = BatchBuffer(capacity: 8)
        let workers = min(plans.count, max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        let next = Counter()
        let finished = Counter()
        let stopped = DispatchSemaphore(value: 0)
        if workers == 0 { buffer.close() }
        // Our own threads, not a GCD queue: the caller blocks here, and many blocked callers
        // (Swift's cooperative pool, daemon requests) would exhaust GCD's threads before the
        // readers start. The last reader to finish closes the buffer.
        for w in 0..<workers {
            let t = Thread {
                let decoder = JSONDecoder()
                while let i = next.take(below: plans.count), !buffer.isCancelled {
                    self.parse(plans[i], decoder: decoder) { buffer.put($0) }
                }
                if finished.take(below: workers) == workers - 1 { buffer.close() }
                stopped.signal()
            }
            t.name = "agco.ingest.parse.\(w)"
            t.qualityOfService = .utility
            t.start()
        }
        var state: [String: (copyID: Int64?, first: Bool)] = [:]
        var done = 0
        do {
            while let batches = buffer.takeAll(maxMessages: 30000) {
                try db.write { db in
                    for b in batches {
                        var s = state[b.plan.file.path] ?? (b.plan.copyID, true)
                        if b.excluded {
                            excludedPaths.insert(b.plan.file.path)
                            continue
                        }
                        s.copyID = try apply(db, batch: b, copyID: s.copyID, firstBatch: s.first, counters: &c)
                        s.first = false
                        state[b.plan.file.path] = s
                    }
                }
                done += batches.filter(\.final).count
                progress?(done)
                onChange?(["sessions", "messages", "session_copies"])
            }
        } catch {
            buffer.cancel()
            for _ in 0..<workers { stopped.wait() }
            throw error
        }
    }


    /// Writes a batch (on the writer's connection). Returns the copy's identifier.
    func apply(_ db: Database, batch b: ParsedBatch, copyID: Int64?, firstBatch: Bool, counters c: inout IngestCounters) throws -> Int64 {
        let t = b.plan.file
        let cid = try ensureCopy(db, file: t, profile: b.plan.profile, copyID: copyID, facts: b.facts)
        if firstBatch && b.plan.rewrite {
            try db.execute(sql: "DELETE FROM copy_uuids WHERE copy_id=?", arguments: [cid])
            try db.execute(sql: "UPDATE session_copies SET uuid_count=0 WHERE id=?", arguments: [cid])
        }
        let (ins, dup, newUuids) = try write(db, messages: b.messages, sessionID: t.sessionID, copyID: cid,
                                             subagentID: t.subagentID, subagentType: b.plan.subagentType, reread: b.plan.rewrite)
        c.inserted += ins; c.duplicates += dup; c.lines += b.lines; c.bytesRead += b.bytes; c.errors += b.errors.count
        for (off, reason) in b.errors {
            try db.execute(sql: "INSERT INTO ingest_errors(copy_id, byte_offset, reason, cc_version, at) VALUES(?,?,?,?,?)",
                           arguments: [cid, off, reason, b.facts.version, nowMs()])
        }
        try applyFacts(db, sessionID: t.sessionID, facts: b.facts, isSubagent: t.isSubagent)
        if firstBatch, let aid = t.subagentID, let meta = b.plan.subagent, meta.toolUseID != nil || meta.description != nil {
            try Self.writeLink(db, sessionID: t.sessionID, SubagentLink(subagentID: aid, toolUseID: meta.toolUseID, description: meta.description, explicit: meta.toolUseID != nil))
        }
        for l in b.links { try Self.writeLink(db, sessionID: t.sessionID, l) }
        for (leaf, text) in b.summaries {
            // The title goes to the session that carries the leaf, not necessarily the file's (resume).
            try db.execute(sql: """
                UPDATE sessions SET cc_ai_title=COALESCE(cc_ai_title, ?) WHERE id=(SELECT session_id FROM messages WHERE uuid=?)
                """, arguments: [text, leaf])
        }
        if !b.continuedIn.isEmpty {
            try Self.reclaimContinued(db, sessionID: t.sessionID, copyID: cid, continuations: b.continuedIn)
        }
        try db.execute(sql: """
            UPDATE session_copies SET byte_cursor=?, size=?, head_hash=?, uuid_count=uuid_count+?, cc_version=COALESCE(?, cc_version),
              last_ingested_at=? WHERE id=?
            """, arguments: [b.endOffset, b.plan.size, b.plan.headHash, newUuids, b.facts.version, nowMs(), cid])
        if b.final {
            try Self.updateAggregates(db, sessionID: t.sessionID)
            try Self.updateCopyStates(db, sessionID: t.sessionID)
        }
        return cid
    }

    /// Sequential ingestion of a single file (FSEvents, reindexing of a session).
    func ingest(file t: TranscriptFile, profile: ProfileRow, counters c: inout IngestCounters) throws {
        guard let p = try plan(file: t, profile: profile, counters: &c) else { return }
        try run(plans: [p], counters: &c)
    }

    func readSubagentMeta(transcript: String, agentID: String) -> SubagentMeta? {
        let meta = (transcript as NSString).deletingLastPathComponent + "/agent-\(agentID).meta.json"
        guard let d = FileManager.default.contents(atPath: meta),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        let description = (o["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return SubagentMeta(type: o["agentType"] as? String, toolUseID: o["toolUseId"] as? String, description: description)
    }

    static func writeTaskOps(_ st: Statement, uuid: String, _ ops: [TaskOp]) throws {
        var seq = 0
        for op in ops {
            for r in op.rows {
                try st.execute(arguments: [uuid, seq, r.kind, r.taskID, r.subject, r.status, r.activeForm])
                seq += 1
            }
        }
    }

    /// Records a subagent link. An explicit link replaces an inferred one; an inferred link only fills gaps.
    static func writeLink(_ db: Database, sessionID: String, _ l: SubagentLink) throws {
        try db.execute(sql: """
            INSERT INTO subagent_links(session_id, subagent_id, tool_use_id, description, explicit) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(session_id, subagent_id) DO UPDATE SET
              tool_use_id=CASE WHEN excluded.explicit=1 OR subagent_links.explicit=0 AND subagent_links.tool_use_id IS NULL
                               THEN COALESCE(excluded.tool_use_id, subagent_links.tool_use_id) ELSE subagent_links.tool_use_id END,
              description=CASE WHEN excluded.explicit=1 THEN COALESCE(excluded.description, subagent_links.description)
                               ELSE COALESCE(subagent_links.description, excluded.description) END,
              explicit=max(subagent_links.explicit, excluded.explicit)
            """, arguments: [sessionID, l.subagentID, l.toolUseID, l.description, l.explicit ? 1 : 0])
    }

    /// Resume of a session (`claude --resume`, `continued-in` line): the new session copies the history
    /// with the same uuids. Each message is written only once (`uuid` key); it belongs to the session that
    /// wrote it first. If the copy was read before the original (the scan handles the largest file
    /// first), the original takes back here the messages of its own transcript that the copy had taken.
    /// The old file keeps being tracked like the others: what it receives after the resume belongs to it.
    static func reclaimContinued(_ db: Database, sessionID: String, copyID: Int64, continuations: [String]) throws {
        for next in continuations where next != sessionID {
            try db.execute(sql: """
                UPDATE messages SET session_id=?1 WHERE session_id=?2 AND uuid IN (SELECT uuid FROM copy_uuids WHERE copy_id=?3)
                """, arguments: [sessionID, next, copyID])
            guard db.changesCount > 0 else { continue }
            try db.execute(sql: """
                UPDATE search_docs SET session_id=?1 WHERE session_id=?2 AND message_uuid IN (SELECT uuid FROM copy_uuids WHERE copy_id=?3)
                """, arguments: [sessionID, next, copyID])
            try db.execute(sql: "UPDATE sessions SET first_prompt=NULL WHERE id IN (?, ?)", arguments: [sessionID, next])
            try rebuildFilesTouched(db, sessionID: sessionID)
            try rebuildFilesTouched(db, sessionID: next)
            try updateAggregates(db, sessionID: next)
            AgtLog.shared.info("reprise \(next.prefix(8)) : \(sessionID.prefix(8)) reprend les messages de son transcript")
        }
    }

    /// Files touched by a session, recomputed from its tool calls (same rule as `fileTouched`).
    static func rebuildFilesTouched(_ db: Database, sessionID: String) throws {
        try db.execute(sql: "DELETE FROM files_touched WHERE session_id=?", arguments: [sessionID])
        try db.execute(sql: """
            INSERT INTO files_touched(session_id, path, op, first_at, last_at, count)
            SELECT ?1, t.summary,
              CASE t.tool WHEN 'Read' THEN 'read' WHEN 'Write' THEN 'write' ELSE 'edit' END AS op,
              min(m.ts), max(m.ts), count(*)
            FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid
            WHERE m.session_id=?1 AND t.tool IN ('Read','Edit','MultiEdit','Write','NotebookEdit') AND t.summary != ''
            GROUP BY t.summary, op
            """, arguments: [sessionID])
    }

    /// Is the stored prefix ("length:hash") still the beginning of the file?
    static func sameHead(stored: String?, fd: Int32, size: Int64) -> Bool {
        guard let stored, let colon = stored.firstIndex(of: ":"), let len = Int(stored[..<colon]) else { return false }
        guard size >= Int64(len) else { return false }
        return headHash(fd: fd, length: len) == stored
    }

    static func headHash(fd: Int32, length n: Int) -> String {
        var head = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = head.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, n - got, off_t(got)) }
            if r <= 0 { break }
            got += r
        }
        return "\(got):" + head.withUnsafeBytes { fnv1aHex(UnsafeRawBufferPointer(rebasing: $0[0..<got])) }
    }

    // MARK: Extraction

    func absorb(_ ev: Event, into f: inout SessionFacts) {
        switch ev.type {
        case "user", "assistant", "system":
            if f.cwd == nil, let cwd = ev.cwd, !cwd.isEmpty { f.cwd = cwd }
            if let b = ev.gitBranch, !b.isEmpty { f.gitBranch = b }
            if let v = ev.version, !v.isEmpty { f.version = v }
        case "ai-title":
            if let t = ev.aiTitle, !t.isEmpty { f.aiTitle = t }
        case "custom-title":
            if let t = ev.customTitle, !t.isEmpty { f.customTitle = t }
        case "cost-state":
            if let cost = ev.totalCostUSD { f.costUSD = cost }
            if let mu = ev.modelUsage {
                f.costTokensIn = mu.values.reduce(0) { $0 + ($1.inputTokens ?? 0) + ($1.cacheReadInputTokens ?? 0) + ($1.cacheCreationInputTokens ?? 0) }
                f.costTokensOut = mu.values.reduce(0) { $0 + ($1.outputTokens ?? 0) }
            }
        case let t?:
            if !knownEventTypes.contains(t) {
                lock.lock(); ignoredTypes[t, default: 0] += 1; lock.unlock()
            }
        case nil:
            break
        }
    }

    /// `agentCallIDs`: `Task` / `Agent` calls already seen in this pass, whose result may announce a subagent.
    func extract(_ ev: Event, offset: Int64, seenRequestIDs: inout Set<String>, agentCallIDs: Set<String> = []) -> ParsedMessage? {
        guard let type = ev.type, type == "user" || type == "assistant" || type == "system", let uuid = ev.uuid else { return nil }
        var m = ParsedMessage(uuid: uuid, parentUuid: ev.parentUuid, type: type, role: nil, ts: parseTimestamp(ev.timestamp),
                              model: nil, tokensIn: nil, tokensOut: nil, text: nil,
                              isMeta: ev.isMeta == true || ev.isCompactSummary == true,
                              toolResultLen: 0, toolError: false, toolCalls: [], files: [], byteOffset: offset, version: ev.version)
        if type == "system" {
            m.role = ev.subtype ?? "system"
            m.isMeta = true
            if let c = ev.content, !c.isEmpty { m.text = truncateUTF8(c, maxTextBytes) }
            return m
        }
        let msg = ev.message
        m.role = msg?.role ?? type
        if type == "assistant" {
            m.model = msg?.model
            // A response is split into several lines (one per block) that carry the same usage.
            if let u = msg?.usage {
                let key = msg?.id ?? uuid
                if !seenRequestIDs.contains(key) {
                    seenRequestIDs.insert(key)
                    m.tokensIn = u.totalIn
                    m.tokensOut = u.output_tokens
                    m.cacheWrite = u.cache_creation_input_tokens ?? 0
                    m.cacheWrite1h = u.cache_write_1h ?? 0
                    m.cacheRead = u.cache_read_input_tokens ?? 0
                    m.effort = ev.effort
                    m.thinkingTokens = u.thinking_tokens
                }
            }
        }
        var parts: [String] = []
        switch msg?.content {
        case .string(let s)?:
            parts.append(s)
        case .blocks(let blocks)?:
            for b in blocks {
                switch b.type {
                case "text":
                    if let t = b.text, !t.isEmpty { parts.append(t) }
                case "tool_use":
                    let name = b.name ?? "?"
                    let summary = truncateUTF8(Self.toolSummary(name: name, input: b.input), summaryBytes)
                    m.toolCalls.append((b.id, name, summary))
                    if name == "Task" || name == "Agent", let id = b.id {
                        m.agentCalls.append(AgentCall(toolUseID: id, prompt: b.input?.prompt, description: b.input?.description, type: b.input?.subagent_type))
                    }
                    if let op = Self.taskOp(name: name, input: b.input) { m.taskOps.append(op) }
                    if let f = Self.fileTouched(name: name, input: b.input) { m.files.append(f) }
                case "tool_result":
                    let out = b.content?.text ?? ""
                    m.toolResultLen += out.utf8.count
                    if b.is_error == true { m.toolError = true }
                    if let tu = b.tool_use_id, agentCallIDs.contains(tu), let aid = launchedAgentID(out) {
                        m.launched.append((aid, tu))
                    }
                    if b.is_error != true, let c = Self.createdTask(out) { m.taskOps.append(.create(id: c.id, subject: c.subject, activeForm: nil)) }
                default:
                    break
                }
            }
        default:
            break
        }
        if !parts.isEmpty { m.text = truncateUTF8(parts.joined(separator: "\n"), maxTextBytes) }
        return m
    }

    static func toolSummary(name: String, input: ToolInput?) -> String {
        guard let i = input else { return name }
        switch name {
        case "Bash": return i.command ?? i.description ?? ""
        case "Read", "Edit", "Write", "MultiEdit": return i.file_path ?? ""
        case "NotebookEdit": return i.notebook_path ?? ""
        case "Glob", "Grep": return [i.pattern, i.path].compactMap { $0 }.joined(separator: " ")
        case "WebFetch": return i.url ?? ""
        case "WebSearch": return i.query ?? ""
        case "Task", "Agent": return [i.subagent_type, i.description].compactMap { $0 }.joined(separator: " · ")
        case "Skill": return i.skill ?? ""
        default:
            return i.command ?? i.file_path ?? i.path ?? i.url ?? i.query ?? i.description ?? i.pattern ?? ""
        }
    }

    /// Task list mutation from a `TaskUpdate` or `TodoWrite` call (`TaskCreate` is read from its result).
    static func taskOp(name: String, input i: ToolInput?) -> TaskOp? {
        switch name {
        case "TaskUpdate":
            guard let id = i?.taskId, !id.isEmpty else { return nil }
            return .update(id: id, status: i?.status, subject: i?.subject, activeForm: i?.activeForm)
        case "TodoWrite":
            guard let todos = i?.todos else { return nil }
            return .todos(todos.enumerated().compactMap { n, t in
                guard let c = t.content, !c.isEmpty else { return nil }
                return TaskItem(id: "todo-\(n + 1)", subject: c, status: t.status.flatMap(TaskItem.Status.init(rawValue:)) ?? .pending,
                                activeForm: t.activeForm)
            })
        default:
            return nil
        }
    }

    /// Result of a `TaskCreate`: "Task #3 created successfully: <subject>".
    static func createdTask(_ out: String) -> (id: String, subject: String)? {
        guard out.hasPrefix("Task #"), let r = out.range(of: " created successfully") else { return nil }
        let id = out[out.index(out.startIndex, offsetBy: 6)..<r.lowerBound]
        guard !id.isEmpty, !id.contains(where: \.isWhitespace) else { return nil }
        var subject = out[r.upperBound...]
        if subject.hasPrefix(":") { subject = subject.dropFirst() }
        let line = subject.prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
        return (String(id), line)
    }

    static func fileTouched(name: String, input: ToolInput?) -> (path: String, op: String)? {
        switch name {
        case "Read": return input?.file_path.map { ($0, "read") }
        case "Edit", "MultiEdit": return input?.file_path.map { ($0, "edit") }
        case "Write": return input?.file_path.map { ($0, "write") }
        case "NotebookEdit": return input?.notebook_path.map { ($0, "edit") }
        default: return nil
        }
    }

    // MARK: Writing

    func ensureCopy(_ db: Database, file t: TranscriptFile, profile: ProfileRow, copyID: Int64?, facts: SessionFacts) throws -> Int64 {
        var projectID: Int64?
        if let cwd = facts.cwd {
            let n = normalizeCwd(cwd)
            try db.execute(sql: "INSERT INTO projects(cwd) VALUES(?) ON CONFLICT(cwd) DO NOTHING", arguments: [n])
            projectID = try Int64.fetchOne(db, sql: "SELECT id FROM projects WHERE cwd=?", arguments: [n])
        }
        try db.execute(sql: "INSERT INTO sessions(id, project_id) VALUES(?, ?) ON CONFLICT(id) DO NOTHING",
                       arguments: [t.sessionID, projectID])
        if let projectID, !t.isSubagent {
            try db.execute(sql: "UPDATE sessions SET project_id=? WHERE id=? AND project_id IS NULL", arguments: [projectID, t.sessionID])
        }
        if !t.isSubagent, FileManager.default.fileExists(atPath: t.path) { try Self.relist(db, sessionID: t.sessionID) }
        if let copyID {
            // Gone, then read again: it is back. `updateCopyStates` leaves the gone ones out, so it would stay so.
            try db.execute(sql: "UPDATE session_copies SET state='identical' WHERE id=? AND state='gone'", arguments: [copyID])
            return copyID
        }
        try db.execute(sql: """
            INSERT INTO session_copies(session_id, profile_id, transcript_path, is_subagent, subagent_id, state)
            VALUES(?, ?, ?, ?, ?, 'identical')
            ON CONFLICT(transcript_path) DO NOTHING
            """, arguments: [t.sessionID, profile.id, t.path, t.isSubagent ? 1 : 0, t.subagentID])
        return try Int64.fetchOne(db, sql: "SELECT id FROM session_copies WHERE transcript_path=?", arguments: [t.path])!
    }

    /// A deleted session that has something to read again, its transcript taken out of the Trash for instance, is listed again.
    static func relist(_ db: Database, sessionID: String) throws {
        try db.execute(sql: "UPDATE sessions SET deleted_at=NULL WHERE id=? AND deleted_at IS NOT NULL", arguments: [sessionID])
        if db.changesCount > 0 { AgtLog.shared.info("session \(sessionID.prefix(8)) supprimée, de nouveau lue : remise dans les listes") }
    }

    func write(_ db: Database, messages: [ParsedMessage], sessionID: String, copyID: Int64,
               subagentID: String?, subagentType: String?, reread: Bool = false) throws -> (Int, Int, Int) {
        let insMsg = try db.cachedStatement(sql: """
            INSERT INTO messages(uuid, session_id, parent_uuid, type, role, ts, model, tokens_in, tokens_out,
              subagent_id, subagent_type, text, copy_id, byte_offset, cc_version, is_meta, tool_result_len, tool_error,
              cache_write, cache_write_1h, cache_read, effort, thinking_tokens)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(uuid) DO NOTHING
            """)
        // File replaced (merged copies): its messages are known, but no longer at the same place nor always after the same one.
        let move = try db.cachedStatement(sql: "UPDATE messages SET byte_offset=?, parent_uuid=? WHERE uuid=? AND copy_id=?")
        let insUuid = try db.cachedStatement(sql: "INSERT INTO copy_uuids(copy_id, uuid) VALUES(?, ?) ON CONFLICT DO NOTHING")
        let insDoc = try db.cachedStatement(sql: "INSERT INTO search_docs(session_id, message_uuid, kind, ts, body) VALUES(?,?,?,?,?)")
        let insFts = try db.cachedStatement(sql: "INSERT INTO search_fts(rowid, body) VALUES(?, ?)")
        let insTool = try db.cachedStatement(sql: "INSERT INTO tool_calls(message_uuid, tool_use_id, tool, summary) VALUES(?,?,?,?)")
        let insTask = try db.cachedStatement(sql: """
            INSERT INTO task_ops(message_uuid, seq, kind, task_id, subject, status, active_form) VALUES(?,?,?,?,?,?,?)
            ON CONFLICT DO NOTHING
            """)
        let upFile = try db.cachedStatement(sql: """
            INSERT INTO files_touched(session_id, path, op, first_at, last_at, count) VALUES(?,?,?,?,?,1)
            ON CONFLICT(session_id, path, op) DO UPDATE SET count=count+1,
              first_at=min(COALESCE(first_at, excluded.first_at), excluded.first_at),
              last_at=max(COALESCE(last_at, excluded.last_at), excluded.last_at)
            """)
        var inserted = 0, dup = 0, newUuids = 0
        for m in messages {
            let sub = m.subagentID ?? subagentID
            let indexed = sub == nil
            try insUuid.execute(arguments: [copyID, m.uuid])
            newUuids += db.changesCount
            try insMsg.execute(arguments: [m.uuid, sessionID, m.parentUuid, m.type, m.role, m.ts, m.model, m.tokensIn, m.tokensOut,
                                           sub, m.subagentID != nil ? m.subagentType : subagentType, m.text, copyID, m.byteOffset, m.version,
                                           m.isMeta ? 1 : 0, m.toolResultLen, m.toolError ? 1 : 0,
                                           m.cacheWrite, m.cacheWrite1h, m.cacheRead, m.effort, m.thinkingTokens])
            guard db.changesCount > 0 else {
                if reread { try move.execute(arguments: [m.byteOffset, m.parentUuid, m.uuid, copyID]) }
                dup += 1; continue
            }
            inserted += 1
            for tc in m.toolCalls {
                try insTool.execute(arguments: [m.uuid, tc.id, tc.name, tc.summary])
            }
            for f in m.files {
                try upFile.execute(arguments: [sessionID, f.path, f.op, m.ts, m.ts])
            }
            try Self.writeTaskOps(insTask, uuid: m.uuid, m.taskOps)
            // Index: prompts, responses, tool calls; not subagents nor injected context (§3.1).
            guard indexed, !m.isMeta else { continue }
            var docs: [(String, String)] = []
            if let t = m.text {
                if m.type == "user" { docs.append(("prompt", t)) }
                if m.type == "assistant" { docs.append(("response", t)) }
            }
            for tc in m.toolCalls where !tc.summary.isEmpty { docs.append(("tool", "\(tc.name) \(tc.summary)")) }
            for (kind, raw) in docs {
                let body = Self.withPathComponents(raw)
                try insDoc.execute(arguments: [sessionID, m.uuid, kind, m.ts, body])
                try insFts.execute(arguments: [db.lastInsertedRowID, body])
            }
        }
        return (inserted, dup, newUuids)
    }

    /// Adds the components of the paths it contains to the indexed text: `/a/b/notion-summarizer.py` stays
    /// searchable as a whole (tokenizer "_-./"), and `notion-summarizer.py` finds it too.
    static func withPathComponents(_ s: String) -> String {
        guard s.contains("/") else { return s }
        var extra: [Substring] = []
        for token in s.split(whereSeparator: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "(" || $0 == ")" || $0 == "`" })
        where token.contains("/") {
            for comp in token.split(separator: "/") where comp.count > 1 { extra.append(comp) }
            if extra.count > 200 { break }
        }
        guard !extra.isEmpty else { return s }
        return s + "\n" + extra.joined(separator: " ")
    }

    func applyFacts(_ db: Database, sessionID: String, facts f: SessionFacts, isSubagent: Bool) throws {
        guard !isSubagent else { return }
        try db.execute(sql: """
            UPDATE sessions SET
              git_branch=COALESCE(?, git_branch), cc_version=COALESCE(?, cc_version), cwd=COALESCE(cwd, ?),
              cc_ai_title=COALESCE(?, cc_ai_title), cc_custom_title=COALESCE(?, cc_custom_title),
              cost_usd=COALESCE(?, cost_usd),
              tokens_in=COALESCE(?, tokens_in), tokens_out=COALESCE(?, tokens_out)
            WHERE id=?
            """, arguments: [f.gitBranch, f.version, f.cwd.map(normalizeCwd), f.aiTitle, f.customTitle, f.costUSD,
                             f.costTokensIn, f.costTokensOut, sessionID])
    }

    /// Recomputes a session's aggregates from its messages (derived from the messages, not from mtimes). The model is
    /// that of the last response: a session that switched from Fable to Opus midway showed Fable, the most
    /// frequent, even though it had been running on Opus for a day.
    public static func updateAggregates(_ db: Database, sessionID: String) throws {
        try db.execute(sql: """
            UPDATE sessions SET
              started_at=(SELECT min(ts) FROM messages WHERE session_id=?1 AND subagent_id IS NULL),
              last_message_at=(SELECT max(ts) FROM messages WHERE session_id=?1),
              message_count=(SELECT count(*) FROM messages WHERE session_id=?1 AND subagent_id IS NULL
                             AND type IN ('user','assistant') AND is_meta=0),
              subagent_count=(SELECT count(DISTINCT subagent_id) FROM messages WHERE session_id=?1 AND subagent_id IS NOT NULL),
              model_main=(SELECT model FROM messages WHERE session_id=?1 AND subagent_id IS NULL AND type='assistant'
                          AND model IS NOT NULL AND model NOT LIKE '<%' ORDER BY ts DESC LIMIT 1),
              first_prompt=COALESCE(first_prompt, (SELECT substr(text, 1, 300) FROM messages WHERE session_id=?1 AND subagent_id IS NULL
                          AND type='user' AND is_meta=0 AND text IS NOT NULL ORDER BY ts LIMIT 1))
            WHERE id=?1
            """, arguments: [sessionID])
        // Without cost-state: sum of usages per response.
        try db.execute(sql: """
            UPDATE sessions SET
              tokens_in=(SELECT COALESCE(sum(tokens_in),0) FROM messages WHERE session_id=?1),
              tokens_out=(SELECT COALESCE(sum(tokens_out),0) FROM messages WHERE session_id=?1)
            WHERE id=?1 AND cost_usd IS NULL
            """, arguments: [sessionID])
    }

    /// States of a session's main copies (§4.3), by comparing their sets of uuids.
    public static func updateCopyStates(_ db: Database, sessionID: String) throws {
        let copies = try Row.fetchAll(db, sql: """
            SELECT id, uuid_count FROM session_copies WHERE session_id=? AND is_subagent=0 AND state IS NOT 'gone'
            ORDER BY uuid_count DESC, id
            """, arguments: [sessionID])
        guard let lead = copies.first else { return }
        let leadID: Int64 = lead["id"]
        let leadCount: Int = lead["uuid_count"]
        try db.execute(sql: "UPDATE session_copies SET state='identical' WHERE id=?", arguments: [leadID])
        for c in copies.dropFirst() {
            let id: Int64 = c["id"]
            let count: Int = c["uuid_count"]
            let extra = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM copy_uuids b WHERE b.copy_id=?1
                AND NOT EXISTS (SELECT 1 FROM copy_uuids a WHERE a.copy_id=?2 AND a.uuid=b.uuid)
                """, arguments: [id, leadID]) ?? 0
            let state = extra > 0 ? "diverged" : (count == leadCount ? "identical" : "behind")
            try db.execute(sql: "UPDATE session_copies SET state=? WHERE id=?", arguments: [state, id])
        }
    }

    // MARK: Reindexing

    /// Empties then rebuilds a session (or all those for which a transcript exists) and the FTS index.
    /// Sessions whose transcripts have all disappeared are kept as they are: the database is the archive.
    /// Cache breakdown (schema v7) of the responses indexed before it: rereads the transcripts still present
    /// and fills only `cache_write`, `cache_write_1h` and `cache_read`. Nothing is erased, search keeps being served.
    /// Returns the number of responses completed.
    @discardableResult
    public func backfillCacheSplit() throws -> Int {
        struct UsageLine: Decodable {
            var uuid: String?
            var message: Inner?
            struct Inner: Decodable { var usage: Usage? }
        }
        let copies = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.id, c.transcript_path FROM session_copies c
                WHERE c.state IS NOT 'gone'
                  AND EXISTS (SELECT 1 FROM messages m WHERE m.copy_id=c.id AND m.tokens_in IS NOT NULL AND m.cache_read IS NULL)
                """)
        }
        let decoder = JSONDecoder()
        let needle = Array(#""cache_read_input_tokens""#.utf8)
        var filled = 0
        for r in copies {
            let path: String = r["transcript_path"]
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var rows: [(String, Int64, Int64, Int64)] = []
            LineReader(fd: fd).forEachLine { raw, _ in
                guard raw.count > needle.count,
                      memmem(raw.baseAddress!, raw.count, needle, needle.count) != nil,
                      let line = try? decoder.decode(UsageLine.self, from: Data(bytes: raw.baseAddress!, count: raw.count)),
                      let uuid = line.uuid, let u = line.message?.usage else { return true }
                rows.append((uuid, u.cache_creation_input_tokens ?? 0, u.cache_write_1h ?? 0, u.cache_read_input_tokens ?? 0))
                return true
            }
            guard !rows.isEmpty else { continue }
            filled += try db.write { db -> Int in
                let up = try db.cachedStatement(sql: """
                    UPDATE messages SET cache_write=?, cache_write_1h=?, cache_read=? WHERE uuid=? AND tokens_in IS NOT NULL AND cache_read IS NULL
                    """)
                var n = 0
                for (uuid, cw, cw1h, cr) in rows {
                    try up.execute(arguments: [cw, cw1h, cr, uuid])
                    n += db.changesCount
                }
                return n
            }
        }
        return filled
    }

    /// Effort and thinking (schema v21) of the responses indexed before it, over the last `days` days, the window
    /// read by usage and advice: rereads the transcripts still present and fills only `effort`
    /// and `thinking_tokens`. Returns the number of responses completed.
    @discardableResult
    public func backfillEffort(days: Int = 30, now: Date = Date()) throws -> Int {
        struct EffortLine: Decodable {
            var uuid: String?
            var perTurnEffort: String?
            var effort: String?
            var message: Inner?
            struct Inner: Decodable { var usage: Usage? }
        }
        let since = Int64((now.timeIntervalSince1970 - Double(days) * 86_400) * 1000)
        let copies = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.id, c.transcript_path FROM session_copies c
                WHERE c.state IS NOT 'gone'
                  AND EXISTS (SELECT 1 FROM messages m WHERE m.copy_id=c.id AND m.ts >= ? AND m.tokens_in IS NOT NULL
                              AND m.effort IS NULL AND m.thinking_tokens IS NULL)
                """, arguments: [since])
        }
        let decoder = JSONDecoder()
        // `"perTurnEffort":"` and `"effort":"` both end this way; thinking can come without effort.
        let needles = [Array(#"ffort":""#.utf8), Array(#""thinking_tokens""#.utf8)]
        var filled = 0
        for r in copies {
            let path: String = r["transcript_path"]
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var rows: [(String, String?, Int64?)] = []
            LineReader(fd: fd).forEachLine { raw, _ in
                guard needles.contains(where: { n in raw.count > n.count && memmem(raw.baseAddress!, raw.count, n, n.count) != nil }),
                      let line = try? decoder.decode(EffortLine.self, from: Data(bytes: raw.baseAddress!, count: raw.count)),
                      let uuid = line.uuid else { return true }
                let effort = line.perTurnEffort ?? line.effort
                let thinking = line.message?.usage?.thinking_tokens
                if effort != nil || thinking != nil { rows.append((uuid, effort, thinking)) }
                return true
            }
            guard !rows.isEmpty else { continue }
            filled += try db.write { db -> Int in
                let up = try db.cachedStatement(sql: """
                    UPDATE messages SET effort=?, thinking_tokens=?
                    WHERE uuid=? AND tokens_in IS NOT NULL AND effort IS NULL AND thinking_tokens IS NULL
                    """)
                var n = 0
                for (uuid, effort, thinking) in rows {
                    try up.execute(arguments: [effort, thinking, uuid])
                    n += db.changesCount
                }
                return n
            }
        }
        return filled
    }

    /// Once after the upgrade to schema v22: links of already indexed subagents (read from their `.meta.json`) and
    /// resumes (`continued-in`) already seen, whose history may have been taken by the copy. Returns the number of links and
    /// resumes handled. Nothing is erased.
    @discardableResult
    public func backfillLinks() throws -> (links: Int, continuations: Int) {
        let copies = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT id, session_id, transcript_path, subagent_id FROM session_copies WHERE state IS NOT 'gone'")
        }
        let decoder = JSONDecoder()
        let needle = Array(#""continued-in""#.utf8)
        var links = 0, continuations = 0
        for r in copies {
            let path: String = r["transcript_path"], sid: String = r["session_id"], cid: Int64 = r["id"]
            if let aid: String = r["subagent_id"] {
                guard let meta = readSubagentMeta(transcript: path, agentID: aid), meta.toolUseID != nil || meta.description != nil else { continue }
                try db.write { try Self.writeLink($0, sessionID: sid, SubagentLink(subagentID: aid, toolUseID: meta.toolUseID, description: meta.description, explicit: meta.toolUseID != nil)) }
                links += 1
                continue
            }
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var next: [String] = []
            LineReader(fd: fd).forEachLine { raw, _ in
                guard raw.count > needle.count, memmem(raw.baseAddress!, raw.count, needle, needle.count) != nil,
                      let ev = try? decoder.decode(Event.self, from: Data(bytes: raw.baseAddress!, count: raw.count)),
                      ev.type == "continued-in", let n = ev.continuedInSessionId, !next.contains(n) else { return true }
                next.append(n)
                return true
            }
            guard !next.isEmpty else { continue }
            try db.write { db in
                try Self.reclaimContinued(db, sessionID: sid, copyID: cid, continuations: next)
                try Self.updateAggregates(db, sessionID: sid)
            }
            continuations += next.count
        }
        return (links, continuations)
    }

    /// Once after the upgrade to schema v23: task list mutations of already indexed messages, read back
    /// from the transcripts still present (only lines that name a task tool are decoded).
    /// Returns the number of mutations added.
    @discardableResult
    public func backfillTaskOps() throws -> Int {
        let paths = try db.read { try String.fetchAll($0, sql: "SELECT transcript_path FROM session_copies WHERE state IS NOT 'gone'") }
        let decoder = JSONDecoder()
        let needles = [#""TaskUpdate""#, #""TodoWrite""#, "Task #"].map { Array($0.utf8) }
        var added = 0
        for path in paths {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var found: [(String, [TaskOp])] = []
            var seen = Set<String>()
            LineReader(fd: fd).forEachLine { raw, _ in
                guard needles.contains(where: { raw.count > $0.count && memmem(raw.baseAddress!, raw.count, $0, $0.count) != nil }),
                      let ev = try? decoder.decode(Event.self, from: Data(bytes: raw.baseAddress!, count: raw.count)),
                      let m = self.extract(ev, offset: 0, seenRequestIDs: &seen), !m.taskOps.isEmpty else { return true }
                found.append((m.uuid, m.taskOps))
                return true
            }
            guard !found.isEmpty else { continue }
            added += try db.write { db -> Int in
                let st = try db.cachedStatement(sql: """
                    INSERT INTO task_ops(message_uuid, seq, kind, task_id, subject, status, active_form)
                    SELECT ?,?,?,?,?,?,? WHERE EXISTS(SELECT 1 FROM messages WHERE uuid=?1) ON CONFLICT DO NOTHING
                    """)
                var n = 0
                for (uuid, ops) in found {
                    var seq = 0
                    for op in ops {
                        for r in op.rows {
                            try st.execute(arguments: [uuid, seq, r.kind, r.taskID, r.subject, r.status, r.activeForm])
                            n += db.changesCount
                            seq += 1
                        }
                    }
                }
                return n
            }
        }
        return added
    }

    public func reindex(sessionID: String?) throws -> IngestCounters {
        try db.write { db in
            let ids: [String]
            if let sessionID {
                let alive = try Int.fetchOne(db, sql: "SELECT count(*) FROM session_copies WHERE session_id=? AND state IS NOT 'gone'",
                                             arguments: [sessionID]) ?? 0
                guard alive > 0 else { throw AgtError.refused(L("no transcript of this session exists any more: reindexing would erase the archive")) }
                ids = [sessionID]
            } else {
                ids = try String.fetchAll(db, sql: "SELECT DISTINCT session_id FROM session_copies WHERE state IS NOT 'gone'")
            }
            for id in ids {
                try db.execute(sql: "INSERT INTO search_fts(search_fts, rowid, body) SELECT 'delete', rowid, body FROM search_docs WHERE session_id=?", arguments: [id])
                try db.execute(sql: "DELETE FROM search_docs WHERE session_id=?", arguments: [id])
                try db.execute(sql: "DELETE FROM tool_calls WHERE message_uuid IN (SELECT uuid FROM messages WHERE session_id=?)", arguments: [id])
                try db.execute(sql: "DELETE FROM task_ops WHERE message_uuid IN (SELECT uuid FROM messages WHERE session_id=?)", arguments: [id])
                try db.execute(sql: "DELETE FROM files_touched WHERE session_id=?", arguments: [id])
                try db.execute(sql: "DELETE FROM subagent_links WHERE session_id=?", arguments: [id])
                try db.execute(sql: "DELETE FROM messages WHERE session_id=?", arguments: [id])
                try db.execute(sql: "DELETE FROM copy_uuids WHERE copy_id IN (SELECT id FROM session_copies WHERE session_id=?)", arguments: [id])
                try db.execute(sql: "UPDATE session_copies SET byte_cursor=0, head_hash=NULL, uuid_count=0 WHERE session_id=?", arguments: [id])
                try db.execute(sql: "UPDATE sessions SET cost_usd=NULL, first_prompt=NULL WHERE id=?", arguments: [id])
            }
            if sessionID == nil {
                try db.execute(sql: "INSERT INTO search_fts(search_fts) VALUES('rebuild')")
            }
        }
        excludedPaths.removeAll()
        if let sessionID {
            var c = IngestCounters()
            let copies = try db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT c.transcript_path, p.* FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                    WHERE c.session_id=? AND c.state IS NOT 'gone'
                    """, arguments: [sessionID])
            }
            for r in copies {
                let path: String = r["transcript_path"]
                let p = try ProfileRow(row: r)
                guard var t = source.describe(path: path, configDir: p.configDir) else { continue }
                t.size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
                try ingest(file: t, profile: p, counters: &c)
            }
            return c
        }
        return try fullScan()
    }
}

extension AgentSource {
    func projectsDirPrefix(_ configDir: String) -> String {
        (self as? ClaudeCodeSource)?.projectsDir(configDir) ?? configDir
    }
}

/// Bounded queue of batches between the decoders and the writer.
final class BatchBuffer: @unchecked Sendable {
    let cond = NSCondition()
    var items: [Ingester.ParsedBatch] = []
    let capacity: Int
    var closed = false
    var isCancelled = false
    init(capacity: Int) { self.capacity = capacity }

    func put(_ b: Ingester.ParsedBatch) {
        cond.lock()
        while items.count >= capacity && !isCancelled { cond.wait() }
        if !isCancelled { items.append(b) }
        cond.broadcast()
        cond.unlock()
    }
    /// Returns all available batches (at least one), up to `maxMessages`; nil when everything is done.
    func takeAll(maxMessages: Int) -> [Ingester.ParsedBatch]? {
        cond.lock(); defer { cond.unlock() }
        while items.isEmpty && !closed { cond.wait() }
        if items.isEmpty { return nil }
        var out: [Ingester.ParsedBatch] = []
        var n = 0
        while let first = items.first, out.isEmpty || n + first.messages.count <= maxMessages {
            out.append(items.removeFirst()); n += first.messages.count
        }
        cond.broadcast()
        return out
    }
    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
    func cancel() { cond.lock(); isCancelled = true; items.removeAll(); cond.broadcast(); cond.unlock() }
}

final class Counter: @unchecked Sendable {
    let lock = NSLock()
    var value = 0
    func take(below n: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard value < n else { return nil }
        value += 1
        return value - 1
    }
}

/// Buffered streaming read (taken from the benchmark): a last line without "\n" is not consumed.
final class LineReader {
    let fd: Int32
    var buf: UnsafeMutablePointer<UInt8>
    var cap: Int
    var start = 0, end = 0
    var eof = false
    init(fd: Int32) {
        self.fd = fd
        cap = 1 << 20
        buf = .allocate(capacity: cap)
    }
    deinit { buf.deallocate() }

    /// Calls `body` for each complete line (without "\n"); `body` returns false to stop.
    /// Returns false if a partial line remains at the end of the file.
    @discardableResult
    func forEachLine(_ body: (UnsafeRawBufferPointer, Int) -> Bool) -> Bool {
        while true {
            if start < end, let p = memchr(buf + start, 0x0A, end - start) {
                let nl = buf.distance(to: p.assumingMemoryBound(to: UInt8.self))
                let keep = autoreleasepool { body(UnsafeRawBufferPointer(start: buf + start, count: nl - start), nl - start + 1) }
                start = nl + 1
                if !keep { return true }
                continue
            }
            if eof { return start == end }
            if start > 0 {
                memmove(buf, buf + start, end - start)
                end -= start; start = 0
            }
            if end == cap {
                let ncap = cap * 2
                let nb = UnsafeMutablePointer<UInt8>.allocate(capacity: ncap)
                nb.update(from: buf, count: end)
                buf.deallocate()
                buf = nb; cap = ncap
            }
            let n = read(fd, buf + end, cap - end)
            if n <= 0 { eof = true } else { end += n }
        }
    }
}
