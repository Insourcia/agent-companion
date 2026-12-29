import AgtCore
import Foundation
import GRDB

/// Merging sessions on the same topic (Duplicates sheet, `agco merge`), ported from `session-dedup/merge.py`.
///
/// Transcripts are chained end to end, from the oldest activity to the most recent, into a
/// new session placed in the pivot's profile and project, then compacted (`claude -p --safe-mode
/// --resume <id> /compact …`) so that the session resumes small. Sources are only read; trashing
/// the sources other than the pivot is a separate step, done only if the chaining is complete.
/// The transcript format is undocumented: `run` refuses until `selftest` has passed on the
/// installed version of Claude Code.
public final class SessionMerge: @unchecked Sendable {
    public typealias Entry = [String: Any]

    /// Bump when the merge logic changes: `run` then asks for a new test.
    public static let selftestRev = 1
    /// Cumulative context beyond which the largest sources are first compacted as copies: the final
    /// compaction must fit in the default model's 1 M window, with room for the prompt and the summary.
    public static let limit = 850_000
    static let chainTypes: Set<String> = ["user", "assistant", "system", "attachment"]
    static let instructionsTemplate = "Cette conversation réunit plusieurs sessions Claude Code sur un même sujet%@, mises bout "
        + "à bout de la plus ancienne à la plus récente. Résume-les comme un seul fil : état actuel, "
        + "décisions prises, ce qui reste à faire, et tous les identifiants utiles (MR, tickets, "
        + "branches, chemins, commandes, ids de session). N'omets aucune des parties."
    static let verifyQuestion = "Sans utiliser d'outil, en 3 à 6 puces : de quoi parle cette conversation, quel est l'état "
        + "actuel, et quelles parties ou sessions la composent ? Cite les identifiants (MR, branches, sessions)."
    static let selftestCodes = ["ALPHA-7", "BRAVO-3", "CHARLIE-5", "DELTA-9", "ECHO-2", "FOXTROT-4"]
    static let selftestQuestion = "Quels mots de code (format MOT-chiffre) apparaissent n'importe où dans ce contexte, y compris dans "
        + "les résumés de conversations précédentes ? Liste-les tous sur une ligne, sans rien inventer."
    static let keepCodes = " Conserve tels quels tous les mots de code (format MOT-chiffre)."

    public let transfer: Transfer
    /// Path of the claude binary set by the user (`llm.claude_path`), otherwise the usual locations.
    public var claudePath: () -> String? = { nil }
    /// Steps of a running merge, for the Duplicates sheet indicator.
    public var onProgress: (String) -> Void = { _ in }
    let fm = FileManager.default

    public init(transfer: Transfer) { self.transfer = transfer }
    var db: DatabasePool { transfer.lifecycle.db }

    // MARK: reading transcripts

    public static func load(_ path: String) -> (lines: [Entry], bad: Int) {
        guard let data = FileManager.default.contents(atPath: path) else { return ([], 0) }
        var lines: [Entry] = [], bad = 0
        for raw in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if raw.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { continue }
            if let o = try? JSONSerialization.jsonObject(with: Data(raw)) as? Entry { lines.append(o) } else { bad += 1 }
        }
        return (lines, bad)
    }

    static func uuidOf(_ o: Entry) -> String? { (o["uuid"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    static func isBoundary(_ o: Entry) -> Bool { (o["subtype"] as? String) == "compact_boundary" }

    /// The conversation as `--resume` loads it: from the last entry of the chain up through the parents, never
    /// above the file's last compaction boundary. Claude Code starts reading there whatever the
    /// parent links, so a boundary left in the middle cuts off everything before it.
    public static func activeChain(_ lines: [Entry]) -> [Entry] {
        let start = lines.lastIndex(where: isBoundary) ?? 0
        var byUUID: [String: Entry] = [:]
        for o in lines[start...] { if let u = uuidOf(o) { byUUID[u] = o } }
        let leaf = lines.last { o in
            uuidOf(o) != nil && (o["isSidechain"] as? Bool) != true && chainTypes.contains((o["type"] as? String) ?? "")
        }.flatMap(uuidOf)
        var chain: [Entry] = [], u = leaf
        while let cur = u, let o = byUUID[cur], chain.count <= byUUID.count {
            chain.append(o)
            u = o["parentUuid"] as? String
        }
        return chain.reversed()
    }

    /// Text of the messages `--resume` would load from this transcript.
    public static func loadedText(_ path: String) -> String {
        activeChain(load(path).lines).map { o -> String in
            let content = (o["message"] as? Entry)?["content"]
            if let s = content as? String { return s }
            if let blocks = content as? [Entry] { return blocks.compactMap { $0["text"] as? String }.joined(separator: " ") }
            return ""
        }.joined(separator: "\n")
    }

    public struct Source: @unchecked Sendable {
        public var profile: String
        public var configDir: String
        public var path: String
        public var sid: String
        /// On a compacted copy: the session that was copied.
        public var origin: String?
        /// Tool results and subagents.
        public var filesDir: String
        var lines: [Entry]
        public var bad: Int
        public var cwd: String?
        public var first: String?
        public var last: String?
        public var title: String
        public var prompts: Int
        /// Tokens sent on the last turn, or kept by a later compaction.
        public var context: Int?

        init(profile: String, configDir: String, path: String) {
            self.profile = profile; self.configDir = configDir; self.path = path
            sid = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            filesDir = (path as NSString).deletingPathExtension
            (lines, bad) = SessionMerge.load(path)
            cwd = lines.lazy.compactMap { $0["cwd"] as? String }.first
            let stamps = lines.filter { ($0["isSidechain"] as? Bool) != true }.compactMap { $0["timestamp"] as? String }
            first = stamps.min(); last = stamps.max()
            prompts = lines.filter { o in
                (o["type"] as? String) == "user" && (o["isMeta"] as? Bool) != true && (o["isCompactSummary"] as? Bool) != true
                    && (o["isSidechain"] as? Bool) != true && SessionMerge.isPrompt(o["message"] as? Entry)
            }.count
            var custom: String?, ai: String?
            for o in lines {
                if (o["type"] as? String) == "custom-title" { custom = o["customTitle"] as? String }
                if (o["type"] as? String) == "ai-title" { ai = o["aiTitle"] as? String }
            }
            title = custom ?? ai ?? ""
            for o in lines.reversed() {
                if SessionMerge.isBoundary(o) {
                    context = ((o["compactMetadata"] as? Entry)?["postTokens"] as? NSNumber)?.intValue
                    break
                }
                if (o["type"] as? String) == "assistant", (o["isSidechain"] as? Bool) != true,
                   let usage = (o["message"] as? Entry)?["usage"] as? Entry {
                    context = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                        .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
                    break
                }
            }
        }

        public var label: String {
            "\((origin ?? sid).prefix(8)) [\(profile)]" + (origin != nil ? L(" (compacted copy)") : "")
        }
    }

    static func isPrompt(_ message: Entry?) -> Bool {
        let content = message?["content"]
        if let s = content as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && !t.hasPrefix("<command-") && !t.hasPrefix("<local-command") && !t.hasPrefix("Caveat:")
        }
        if let blocks = content as? [Entry] {
            return blocks.contains { ($0["type"] as? String) == "text" && !(($0["text"] as? String) ?? "").isEmpty }
        }
        return false
    }

    // MARK: sources

    func copies(_ id: String) throws -> [Source] {
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.transcript_path, p.* FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                WHERE c.session_id=? AND c.is_subagent=0 ORDER BY p.config_dir
                """, arguments: [id])
        }
        return try rows.compactMap { r in
            let path: String = r["transcript_path"]
            guard fm.fileExists(atPath: path) else { return nil }
            let p = try ProfileRow(row: r)
            return Source(profile: p.displayLabel, configDir: p.configDir, path: path)
        }
    }

    /// The pivot (one copy: the requested profile's, otherwise the most recent), its other copies and all the
    /// copies of the other sessions, sorted by last activity.
    func gather(pivot: String, others: [String], pivotProfile: String?) throws -> (Source, [Source], [String]) {
        var notes: [String] = []
        var pivots = try copies(pivot)
        guard !pivots.isEmpty else { throw AgtError.notFound(L(format: "no transcript of session %@ on disk", pivot)) }
        if let ref = pivotProfile {
            let p = try transfer.profile(ref)
            pivots = pivots.filter { $0.configDir == p.configDir }
            guard !pivots.isEmpty else { throw AgtError.notFound(L(format: "session %@ has no copy in %@", String(pivot.prefix(8)), p.displayLabel)) }
        } else if pivots.count > 1 {
            pivots.sort { ($0.last ?? "") < ($1.last ?? "") }
            notes.append(L(format: "the pivot exists in %lld profiles: copy from %@ kept (the most recent)", pivots.count, pivots.last!.profile))
        }
        let chosen = pivots.last!
        var sources = [chosen], paths: Set<String> = [chosen.path]
        // The pivot's other copies are included too: a copy that diverged in the other profile is part of the topic,
        // and the app shows a session, not a copy.
        for id in [pivot] + others {
            let cs = try copies(id)
            guard !cs.isEmpty else { throw AgtError.notFound(L(format: "no transcript of session %@ on disk", id)) }
            for c in cs where !paths.contains(c.path) {
                paths.insert(c.path)
                sources.append(c)
            }
        }
        guard sources.count >= 2 else { throw AgtError.invalid(L("at least two sessions are needed to merge")) }
        return (chosen, sources.sorted { ($0.last ?? "") < ($1.last ?? "") }, notes)
    }

    func problems(pivot: Source, ordered: [Source]) -> [String] {
        var out: [String] = []
        let live = Set(transfer.lifecycle.live.refreshNow().map(\.entry.sessionId))
        for s in ordered where live.contains(s.origin ?? s.sid) {
            out.append(L(format: "%@ is open (live claude process): put it to sleep or close it first", s.label))
        }
        var isDir: ObjCBool = false
        if let cwd = pivot.cwd, fm.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue {
            let project = ((pivot.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if Transfer.slug(cwd) != project { out.append(L(format: "the pivot folder (%@) does not match its project (%@)", cwd, project)) }
        } else {
            out.append(L(format: "pivot folder not found: %@", pivot.cwd ?? L("unknown")))
        }
        return out
    }

    // MARK: raccord

    static func newUUID() -> String { UUID().uuidString.lowercased() }

    /// Turns a compaction boundary into ordinary messages attached to `prevLeaf`. Under a real boundary, the
    /// loader ignores everything before it: a boundary in the middle of the merged chain would cut off the
    /// earlier sessions. The summary becomes an ordinary user message, followed by clones (new uuids)
    /// of the messages the compaction had kept as is. Returns (summary uuid, clones).
    static func unbound(_ lines: inout [Entry], boundary: Entry, prevLeaf: String) throws -> (String, [Entry]) {
        var index: [String: Int] = [:]
        for (i, o) in lines.enumerated() { if let u = uuidOf(o) { index[u] = i } }
        let buuid = uuidOf(boundary) ?? ""
        let kept = ((boundary["compactMetadata"] as? Entry)?["preservedSegment"] as? Entry) ?? [:]
        guard let si = (kept["anchorUuid"] as? String).flatMap({ index[$0] })
            ?? lines.firstIndex(where: { ($0["parentUuid"] as? String) == buuid && ($0["isCompactSummary"] as? Bool) == true }),
            let summaryID = uuidOf(lines[si]) else {
            throw AgtError.refused(L("compaction boundary without a summary: unexpected transcript format"))
        }
        let children = lines.indices.filter { (lines[$0]["parentUuid"] as? String) == summaryID }
        lines[si]["parentUuid"] = prevLeaf
        lines[si].removeValue(forKey: "isCompactSummary")
        lines[si].removeValue(forKey: "isVisibleInTranscriptOnly")

        // Kept messages: from tail to head through the parents; if the head is not an ancestor of the tail,
        // leave them out rather than guess.
        var segment: [Entry] = [], u = kept["tailUuid"] as? String, reachedHead = false
        while let cur = u, let i = index[cur], segment.count <= index.count {
            segment.append(lines[i])
            if cur == kept["headUuid"] as? String { reachedHead = true; break }
            u = lines[i]["parentUuid"] as? String
        }
        if !reachedHead { segment = [] }
        segment.reverse()
        var mapping: [String: String] = [:]
        for o in segment { if let id = uuidOf(o) { mapping[id] = newUUID() } }
        var clones: [Entry] = [], parent = summaryID
        for o in segment {
            var c = o
            guard let id = uuidOf(o), let nu = mapping[id] else { continue }
            c["uuid"] = nu
            c["parentUuid"] = parent
            if let s = c["sourceToolAssistantUUID"] as? String, let m = mapping[s] { c["sourceToolAssistantUUID"] = m }
            clones.append(c)
            parent = nu
        }
        for i in children { lines[i]["parentUuid"] = parent }
        return (summaryID, clones)
    }

    /// Merged entries: the new messages of each source attached to the last one of the previous source. A
    /// message already taken from an earlier source (same uuid: copy in the other profile, fork) is written
    /// only once. Returns (entries, notes, [(source, uuid of its last message)]).
    static func splice(_ sources: [Source], newID: String) throws -> ([Entry], [String], [(String, String)]) {
        var out: [Entry] = [], seen = Set<String>(), notes: [String] = [], leaves: [(String, String)] = []
        var prevLeaf: String?
        for src in sources {
            var lines = src.lines
            let chain = activeChain(lines)
            let fresh = chain.filter { uuidOf($0).map { !seen.contains($0) } ?? false }
            guard let root = fresh.first, let rootID = uuidOf(root), let leaf = chain.last.flatMap(uuidOf) else {
                notes.append(L(format: "%@ adds no new message: already contained in the previous ones", src.label))
                continue
            }
            var drop = Set<String>(), after: [String: [Entry]] = [:]
            let later = prevLeaf != nil
            if let prevLeaf {
                if isBoundary(root) {
                    let (summary, clones) = try unbound(&lines, boundary: root, prevLeaf: prevLeaf)
                    drop.insert(rootID)
                    after[summary] = clones
                    notes.append(L(format: "%@: compaction boundary removed, its summary becomes an ordinary message (%lld kept message(s) copied again)",
                                   src.label, clones.count))
                } else if let i = lines.firstIndex(where: { uuidOf($0) == rootID }) {
                    lines[i]["parentUuid"] = prevLeaf
                }
            }
            for var o in lines {
                let u = uuidOf(o)
                if let u, seen.contains(u) || drop.contains(u) { continue }
                // A dead boundary from a later source would become the last one in the file.
                if later, isBoundary(o) { continue }
                if later, (o["isCompactSummary"] as? Bool) == true {
                    o.removeValue(forKey: "isCompactSummary")
                    o.removeValue(forKey: "isVisibleInTranscriptOnly")
                }
                for var e in [o] + (u.flatMap { after[$0] } ?? []) {
                    for key in ["sessionId", "session_id"] where e[key] != nil { e[key] = newID }
                    out.append(e)
                }
            }
            for o in lines { if let u = uuidOf(o) { seen.insert(u) } }
            prevLeaf = leaf
            leaves.append((src.label, leaf))
        }
        return (out, notes, leaves)
    }

    /// Copies the folder of each source (tool results, subagents) into the new session's folder;
    /// returns the old → new prefixes to rewrite in the transcript, which refers to those files by path.
    func carryFiles(_ sources: [Source], to destDir: String) throws -> ([(String, String)], [String]) {
        var rewrite: [(String, String)] = [], notes: [String] = []
        for src in sources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.filesDir, isDirectory: &isDir), isDir.boolValue else { continue }
            let base = URL(fileURLWithPath: src.filesDir).standardizedFileURL.path
            if let e = fm.enumerator(atPath: base) {
                while let rel = e.nextObject() as? String {
                    let from = (base as NSString).appendingPathComponent(rel)
                    var d: ObjCBool = false
                    guard fm.fileExists(atPath: from, isDirectory: &d), !d.boolValue, (rel as NSString).lastPathComponent != "custom-title.json" else { continue }
                    let target = (destDir as NSString).appendingPathComponent(rel)
                    if fm.fileExists(atPath: target) {
                        notes.append(L(format: "%@: %@ already exists, not copied again", src.label, rel))
                        continue
                    }
                    try fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    try fm.copyItem(atPath: from, toPath: target)
                }
            }
            rewrite.append(("\(src.filesDir)/", "\(destDir)/"))
        }
        return (rewrite, notes)
    }

    static func serialize(_ o: Entry) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func writeExclusive(_ path: String, _ text: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw AgtError.refused(L(format: "cannot create %@: %@", path, String(cString: strerror(errno)))) }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try h.write(contentsOf: Data(text.utf8))
        try h.close()
    }

    /// Writes the merged session. Returns (id, transcript, notes, sources whose last message is not on the
    /// chain `--resume` will load: a broken link).
    func write(pivot: Source, ordered: [Source], name: String?) throws -> (String, String, [String], [String]) {
        let newID = Self.newUUID()
        let dest = ((pivot.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent("\(newID).jsonl")
        let destDir = (dest as NSString).deletingPathExtension
        let (lines, notes, leaves) = try Self.splice(ordered, newID: newID)
        let (rewrite, fileNotes) = try carryFiles(ordered, to: destDir)
        var text = ""
        for o in lines {
            var t = try Self.serialize(o)
            for (old, new) in rewrite where t.contains(old) { t = t.replacingOccurrences(of: old, with: new) }
            text += t + "\n"
        }
        if let name, !name.isEmpty {
            text += try Self.serialize(["type": "custom-title", "customTitle": name, "sessionId": newID]) + "\n"
        }
        try Self.writeExclusive(dest, text)
        if let name, !name.isEmpty {
            try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
            try Data(try Self.serialize(["customTitle": name]).utf8).write(to: URL(fileURLWithPath: (destDir as NSString).appendingPathComponent("custom-title.json")))
        }
        let onChain = Set(Self.activeChain(Self.load(dest).lines).compactMap(Self.uuidOf))
        let lost = leaves.filter { !onChain.contains($0.1) }.map(\.0)
        return (newID, dest, notes + fileNotes, lost)
    }

    // MARK: claude headless

    /// `claude -p` outside this session, in safe mode: no hooks (Notion log, bus inbox), no MCP
    /// servers, no CLAUDE.md.
    func claude(_ args: [String], cwd: String, configDir: String, timeout: TimeInterval) throws -> ClaudeCLI.Output {
        try ClaudeCLI.run(["-p", "--safe-mode", "--strict-mcp-config"] + args, cwd: cwd, configDir: configDir,
                          timeout: timeout, binary: claudePath())
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    /// `/compact` in headless mode. Returns (compacted, system prompt snapshots written afterwards, error).
    func compact(id: String, dest: String, cwd: String, configDir: String, instructions: String, model: String? = nil) throws -> (Bool, Int, String) {
        let before = Self.load(dest).lines.filter(Self.isBoundary).count
        let r = try claude(["--resume", id] + (model.map { ["--model", $0] } ?? []) + ["/compact \(instructions)".trimmingCharacters(in: .whitespaces)],
                           cwd: cwd, configDir: configDir, timeout: 1800)
        let lines = Self.load(dest).lines
        let marks = lines.indices.filter { Self.isBoundary(lines[$0]) }
        if r.status != 0 || marks.count <= before {
            return (false, 0, Self.clip(r.stderr.isEmpty ? r.stdout : r.stderr, 400))
        }
        let snapshots = lines[marks.last!...].filter { ($0["type"] as? String) == "api-request" }.count
        return (true, snapshots, "")
    }

    /// Resumes without writing anything (`--no-session-persistence`) and asks a question.
    func ask(id: String, dest: String, cwd: String, configDir: String, question: String, model: String) throws -> (String, Bool) {
        func stamp() -> [String] {
            let a = (try? fm.attributesOfItem(atPath: dest)) ?? [:]
            return ["\(a[.size] ?? 0)", "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"]
        }
        let before = stamp()
        // --tools takes several values: it must not come before the question, which it would swallow.
        let r = try claude(["--tools", "", "--model", model, "--no-session-persistence", "--resume", id, question],
                           cwd: cwd, configDir: configDir, timeout: 900)
        let out = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return (out.isEmpty ? Self.clip(r.stderr, 400) : out, stamp() == before)
    }

    func discard(_ transcripts: [String]) {
        for p in transcripts {
            for t in [p, (p as NSString).deletingPathExtension] where fm.fileExists(atPath: t) {
                try? fm.trashItem(at: URL(fileURLWithPath: t), resultingItemURL: nil)
            }
        }
    }

    /// Compacts a copy of `src` (new id, same project) so that the merge fits in the window; `src`
    /// is left untouched. The copy still points to `src`'s folder for its tool results.
    func precompact(_ src: Source, model: String? = nil, instructions: String = "") throws -> Source {
        let copyID = Self.newUUID()
        let copyPath = ((src.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent("\(copyID).jsonl")
        var text = ""
        for var o in src.lines {
            for key in ["sessionId", "session_id"] where o[key] != nil { o[key] = copyID }
            text += try Self.serialize(o) + "\n"
        }
        try Self.writeExclusive(copyPath, text)
        // The copy runs under its own id, which the summary would otherwise cite as a session.
        let origin = "Cette conversation est la session \(src.sid) : désigne-la toujours par cet identifiant."
        let (done, _, err) = try compact(id: copyID, dest: copyPath, cwd: src.cwd ?? NSHomeDirectory(), configDir: src.configDir,
                                         instructions: "\(instructions) \(origin)".trimmingCharacters(in: .whitespaces), model: model)
        guard done else {
            discard([copyPath])
            throw AgtError.refused(L(format: "compacting a copy of %@ failed: %@", src.label, err))
        }
        var copy = Source(profile: src.profile, configDir: src.configDir, path: copyPath)
        copy.origin = src.sid
        copy.filesDir = src.filesDir
        copy.last = src.last
        return copy
    }

    static func cumulative(_ s: [Source]) -> Int { s.reduce(0) { $0 + ($1.context ?? 0) } }

    /// Replaces the largest sources with compacted copies until the cumulative context fits.
    func shrink(_ ordered: inout [Source], limit: Int, copies: inout [Source], model: String? = nil, instructions: String = "") throws {
        for src in ordered.sorted(by: { ($0.context ?? 0) > ($1.context ?? 0) }) {
            if Self.cumulative(ordered) <= limit { return }
            onProgress(L(format: "compacting a copy of %@ beforehand (%lld k)", src.label, (src.context ?? 0) / 1000))
            let copy = try precompact(src, model: model, instructions: instructions)
            copies.append(copy)
            if let i = ordered.firstIndex(where: { $0.path == src.path }) { ordered[i] = copy }
        }
    }

    // MARK: plan, run

    public struct PlanSource: Codable, Sendable {
        public var session: String
        public var profile: String
        public var pivot: Bool
        public var first: String?
        public var last: String?
        public var prompts: Int
        public var context: Int?
        public var title: String
        public var unreadable_lines: Int
    }

    public struct Plan: Codable, Sendable {
        public var pivot: String
        public var profile: String
        public var project: String?
        public var name: String?
        public var sources: [PlanSource]
        public var cumulative_tokens: Int
        public var precompact_needed: Bool
        public var problems: [String]
        public var notes: [String]
        public var claude_version: String
        public var selftest_ok: Bool
        /// Sessions trashed by "Fusionner" (all copies); the pivot is never one of them.
        public var to_trash: [String]
    }

    func describe(_ pivot: Source, _ ordered: [Source], name: String?, notes: [String]) -> Plan {
        let version = ClaudeCLI.version(binary: claudePath())
        let sources = ordered.map { s in
            PlanSource(session: s.origin ?? s.sid, profile: s.profile, pivot: s.path == pivot.path, first: s.first, last: s.last,
                       prompts: s.prompts, context: s.context, title: s.title, unreadable_lines: s.bad)
        }
        let trash = Array(Set(ordered.map { $0.origin ?? $0.sid }).subtracting([pivot.sid])).sorted()
        return Plan(pivot: pivot.sid, profile: pivot.profile, project: pivot.cwd, name: name, sources: sources,
                    cumulative_tokens: Self.cumulative(ordered), precompact_needed: Self.cumulative(ordered) > Self.limit,
                    problems: problems(pivot: pivot, ordered: ordered), notes: notes, claude_version: version,
                    selftest_ok: selftestOK(version), to_trash: trash)
    }

    public func plan(pivot: String, others: [String], pivotProfile: String? = nil, name: String? = nil) throws -> Plan {
        let (p, ordered, notes) = try gather(pivot: pivot, others: others, pivotProfile: pivotProfile)
        return describe(p, ordered, name: name, notes: notes)
    }

    public struct Result: Codable, Sendable {
        public var session: String
        public var transcript: String
        public var notes: [String]
        public var compacted: Bool
        public var snapshots: Int
        public var verification: String?
        public var verification_wrote: Bool
        public var resume_command: String
        public var trashed: [String]
    }

    public struct Options: Sendable {
        public var name: String?
        public var compact = true
        public var instructions: String?
        public var trash = false
        public var pivotProfile: String?
        public init() {}
    }

    /// Merges. If `trash`, trashes the sessions other than the pivot once the chaining is verified (and
    /// the compaction done when requested). The merged session stays in place if a step fails.
    public func run(pivot pivotID: String, others: [String], options o: Options) throws -> Result {
        let version = ClaudeCLI.version(binary: claudePath())
        guard selftestOK(version) else {
            throw AgtError.refused(L(format: "the format test has not been passed on Claude Code %@: run `agco merge --selftest`", version))
        }
        var (pivot, ordered, notes) = try gather(pivot: pivotID, others: others, pivotProfile: o.pivotProfile)
        let blockers = problems(pivot: pivot, ordered: ordered)
        guard blockers.isEmpty else { throw AgtError.refused(L(format: "merge refused: %@", blockers.joined(separator: L("; ")))) }
        var copies: [Source] = []
        defer { discard(copies.map(\.path)) }
        if o.compact, Self.cumulative(ordered) > Self.limit {
            try shrink(&ordered, limit: Self.limit, copies: &copies)
            if Self.cumulative(ordered) > Self.limit {
                throw AgtError.refused(L(format: "even compacted, the sources exceed ~%lld k tokens: merge in two passes", Self.limit / 1000))
            }
        }
        onProgress(L("joining the transcripts"))
        let (newID, dest, writeNotes, lost) = try write(pivot: pivot, ordered: ordered, name: o.name)
        notes += writeNotes
        transfer.rescan()
        guard lost.isEmpty else {
            throw AgtError.refused(L(format: "incomplete join: %@ outside the chain loaded by --resume. Session left for inspection, sources untouched: %@",
                                     lost.joined(separator: ", "), dest))
        }
        let cwd = pivot.cwd ?? NSHomeDirectory()
        var result = Result(session: newID, transcript: dest, notes: notes, compacted: false, snapshots: 0, verification: nil,
                            verification_wrote: false, resume_command: Queries.resumeCommand(sessionID: newID, configDir: pivot.configDir, cwd: cwd),
                            trashed: [])
        if o.compact {
            onProgress(L("compaction (the whole merged context goes to the model once)"))
            let topic = o.name.map { " (\($0))" } ?? ""
            let instructions = o.instructions ?? String(format: Self.instructionsTemplate, topic)
            let (done, snapshots, err) = try compact(id: newID, dest: dest, cwd: cwd, configDir: pivot.configDir, instructions: instructions)
            guard done else {
                throw AgtError.refused(L(format: "compaction failed; the merged session %@ exists but is not compacted, sources untouched: %@", String(newID.prefix(8)), err))
            }
            result.compacted = true
            result.snapshots = snapshots
            onProgress(L("verification (haiku, resume without writing)"))
            let (answer, unchanged) = try ask(id: newID, dest: dest, cwd: cwd, configDir: pivot.configDir, question: Self.verifyQuestion, model: "haiku")
            result.verification = answer
            result.verification_wrote = !unchanged
        }
        if o.trash {
            for id in Set(ordered.map { $0.origin ?? $0.sid }).subtracting([pivot.sid]).sorted() {
                onProgress(L(format: "trash: %@", String(id.prefix(8))))
                _ = try transfer.delete(id)
                result.trashed.append(id)
            }
        }
        transfer.rescan()
        AgtLog.shared.info("merge \(ordered.count) sources → \(newID.prefix(8)) (compactée : \(result.compacted), corbeille : \(result.trashed.count))")
        return result
    }

    // MARK: format test

    static func selftestKey(_ version: String) -> String { "\(version) (rev \(selftestRev))" }

    public func selftestOK(_ version: String) -> Bool {
        guard let raw = try? db.read({ try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='merge.selftest'") }),
              let o = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Entry,
              let r = o[Self.selftestKey(version)] as? Entry else { return false }
        return (r["ok"] as? Bool) == true
    }

    public struct Check: Codable, Sendable {
        public var label: String
        public var ok: Bool
        public var detail: String
    }

    public struct SelftestResult: Codable, Sendable {
        public var version: String
        public var ok: Bool
        public var checks: [Check]
    }

    /// Rebuilds, on throwaway haiku sessions, each case the merge depends on (compaction boundaries,
    /// history shared between two copies, copies compacted beforehand), then checks that the merged
    /// session knows the six code words before and after compaction. The sessions live under `llm-runs/`,
    /// which the ingester ignores, and go to the trash at the end.
    public func selftest(profile ref: String, workRoot: URL) throws -> SelftestResult {
        let profile = try transfer.profile(ref)
        let configDir = profile.configDir
        let version = ClaudeCLI.version(binary: claudePath())
        let work = workRoot.appendingPathComponent("merge-selftest-\(Self.newUUID().prefix(8))", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let workPath = work.resolvingSymlinksInPath().path
        let project = (configDir as NSString).appendingPathComponent("projects/\(Transfer.slug(workPath))")
        var checks: [Check] = []
        let codes = Self.selftestCodes

        func turn(_ extra: [String], _ prompt: String, model: String = "haiku") throws {
            let r = try claude(["--model", model, "--tools", ""] + extra + [prompt], cwd: workPath, configDir: configDir, timeout: 300)
            guard r.status == 0 else { throw AgtError.refused(L(format: "claude failed (%@): %@", "\(r.status)", Self.clip(r.stderr.isEmpty ? r.stdout : r.stderr, 300))) }
        }
        func start(_ code: String) throws -> String {
            let sid = Self.newUUID()
            try turn(["--session-id", sid], "Session de test. Mot de code : \(code). Réponds seulement : OK.")
            return sid
        }
        func add(_ sid: String, _ code: String) throws { try turn(["--resume", sid], "Autre mot de code : \(code). Réponds seulement : OK.") }
        // Sonnet and an explicit instruction: a default haiku summary sometimes loses the codes, and the test would
        // then judge the merge on sources that already lost them.
        func compactSource(_ sid: String) throws { try turn(["--resume", sid], "/compact" + Self.keepCodes, model: "sonnet") }
        func missing(_ text: String, _ list: [String] = codes) -> [String] { list.filter { !text.contains($0) } }
        func detail(_ m: [String], _ answer: String = "") -> String {
            m.isEmpty ? "" : L(format: "missing: %@", m.joined(separator: ", ")) + (answer.isEmpty ? "" : L(format: " — answer: %@", Self.clip(answer, 200)))
        }
        func path(_ sid: String) -> String { (project as NSString).appendingPathComponent("\(sid).jsonl") }
        func source(_ sid: String) -> Source { Source(profile: profile.displayLabel, configDir: configDir, path: path(sid)) }

        do {
            onProgress(L("throwaway sessions (haiku, safe mode)"))
            let p1 = try start("ALPHA-7")
            try add(p1, "BRAVO-3")
            try compactSource(p1)
            let p2 = try start("CHARLIE-5")
            try add(p2, "DELTA-9")
            try compactSource(p2)
            // p3: p2 copied under another id then extended, like a session transferred to the other profile that
            // went on on both sides; it shares p2's messages up to the copy.
            let p3 = Self.newUUID()
            var text = ""
            for var o in Self.load(path(p2)).lines {
                for key in ["sessionId", "session_id"] where o[key] != nil { o[key] = p3 }
                text += try Self.serialize(o) + "\n"
            }
            try Self.writeExclusive(path(p3), text)
            try add(p3, "ECHO-2")
            try add(p2, "FOXTROT-4")
            for (sid, list) in [(p1, Array(codes[0..<2])), (p2, Array(codes[2..<4])), (p3, Array(codes[2..<5]))] {
                let compacted = Self.load(path(sid)).lines.contains(where: Self.isBoundary)
                let m = missing(Self.loadedText(path(sid)), list)
                checks.append(Check(label: L(format: "preparation: %@ compacted, loaded with %@", String(sid.prefix(8)), list.joined(separator: ", ")),
                                    ok: compacted && m.isEmpty, detail: detail(m)))
            }
            // The chain check is the deterministic one; the questions verify that Claude Code actually loads it.
            // Sonnet, not haiku: haiku forgets the codes it only finds in summaries.
            let instructions = String(format: Self.instructionsTemplate, " (test)") + Self.keepCodes
            for (label, pre) in [(L("direct merge"), false), (L("copies compacted beforehand"), true)] {
                onProgress(label)
                let pivot = source(p2)
                var ordered = [source(p1), pivot, source(p3)].sorted { ($0.last ?? "") < ($1.last ?? "") }
                var copies: [Source] = []
                defer { discard(copies.map(\.path)) }
                if pre { try shrink(&ordered, limit: 0, copies: &copies, model: "sonnet", instructions: Self.keepCodes.trimmingCharacters(in: .whitespaces)) }
                let (newID, dest, _, lost) = try write(pivot: pivot, ordered: ordered, name: "selftest \(label)")
                var m = missing(Self.loadedText(dest))
                checks.append(Check(label: L(format: "%@: loaded chain complete", label), ok: m.isEmpty && lost.isEmpty,
                                    detail: detail(m).isEmpty ? (lost.isEmpty ? "" : L(format: "outside the chain: %@", lost.joined(separator: ", "))) : detail(m)))
                var (answer, unchanged) = try ask(id: newID, dest: dest, cwd: workPath, configDir: configDir, question: Self.selftestQuestion, model: "sonnet")
                m = missing(answer)
                checks.append(Check(label: L(format: "%@: resumed by Claude Code", label), ok: m.isEmpty, detail: detail(m, answer)))
                checks.append(Check(label: L(format: "%@: resume without writing", label), ok: unchanged, detail: ""))
                let (done, snapshots, err) = try compact(id: newID, dest: dest, cwd: workPath, configDir: configDir, instructions: instructions, model: "sonnet")
                checks.append(Check(label: L(format: "%@: compaction, without system prompt snapshot", label), ok: done && snapshots == 0,
                                    detail: err.isEmpty ? (snapshots > 0 ? L(format: "%lld snapshot(s)", snapshots) : "") : err))
                (answer, _) = try ask(id: newID, dest: dest, cwd: workPath, configDir: configDir, question: Self.selftestQuestion, model: "sonnet")
                m = missing(answer)
                checks.append(Check(label: L(format: "%@: after compaction", label), ok: m.isEmpty, detail: detail(m, answer)))
            }
        } catch {
            checks.append(Check(label: L("run"), ok: false, detail: "\(error)"))
        }
        for p in [project, work.path] where fm.fileExists(atPath: p) {
            try? fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
        }
        let ok = !checks.isEmpty && checks.allSatisfy(\.ok)
        try db.write { db in
            var all = (try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='merge.selftest'"))
                .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Entry } ?? [:]
            all[Self.selftestKey(version)] = ["ok": ok, "date": ISO8601DateFormatter().string(from: Date()),
                                              "checks": checks.map { [$0.label, $0.ok, $0.detail] as [Any] }]
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: all), as: UTF8.self)
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('merge.selftest', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [raw])
        }
        AgtLog.shared.info("merge selftest Claude Code \(version) : \(ok ? "réussi" : "échec")")
        return SelftestResult(version: version, ok: ok, checks: checks)
    }
}
