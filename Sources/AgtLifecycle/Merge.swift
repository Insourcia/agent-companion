import AgtCore
import Foundation
import GRDB

/// Fusion de sessions sur un même sujet (feuille Doublons, `agco merge`), portée de `session-dedup/merge.py`.
///
/// Les transcripts sont raccordés bout à bout, de l'activité la plus ancienne à la plus récente, dans une
/// nouvelle session placée dans le profil et le projet du pivot, puis compactés (`claude -p --safe-mode
/// --resume <id> /compact …`) pour que la session reprenne petite. Les sources ne sont que lues ; la mise à la
/// corbeille des sources autres que le pivot est une étape à part, faite seulement si le raccord est complet.
/// Le format du transcript n'est pas documenté : `run` refuse tant que `selftest` n'a pas réussi sur la
/// version installée de Claude Code.
public final class SessionMerge: @unchecked Sendable {
    public typealias Entry = [String: Any]

    /// À incrémenter quand la logique de fusion change : `run` redemande alors un test.
    public static let selftestRev = 1
    /// Contexte cumulé au-delà duquel les plus grosses sources sont d'abord compactées en copie : la compaction
    /// finale doit tenir dans la fenêtre de 1 M du modèle par défaut, avec la place du prompt et du résumé.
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
    /// Chemin du binaire claude réglé par l'utilisateur (`llm.claude_path`), sinon les emplacements habituels.
    public var claudePath: () -> String? = { nil }
    /// Étapes d'une fusion en cours, pour l'indicateur de la feuille Doublons.
    public var onProgress: (String) -> Void = { _ in }
    let fm = FileManager.default

    public init(transfer: Transfer) { self.transfer = transfer }
    var db: DatabasePool { transfer.lifecycle.db }

    // MARK: lecture des transcripts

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

    /// La conversation telle que `--resume` la charge : de la dernière entrée de la chaîne aux parents, jamais
    /// au-dessus de la dernière borne de compaction du fichier. Claude Code commence à lire là quels que soient
    /// les liens de parenté, donc une borne laissée au milieu coupe tout ce qui la précède.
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

    /// Texte des messages que `--resume` chargerait de ce transcript.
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
        /// Sur une copie compactée : la session copiée.
        public var origin: String?
        /// Résultats d'outils et sous-agents.
        public var filesDir: String
        var lines: [Entry]
        public var bad: Int
        public var cwd: String?
        public var first: String?
        public var last: String?
        public var title: String
        public var prompts: Int
        /// Tokens envoyés au dernier tour, ou gardés par une compaction postérieure.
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
            "\((origin ?? sid).prefix(8)) [\(profile)]" + (origin != nil ? " (copie compactée)" : "")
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

    /// Le pivot (une copie : celle du profil demandé, sinon la plus récente), ses autres copies et toutes les
    /// copies des autres sessions, triés par dernière activité.
    func gather(pivot: String, others: [String], pivotProfile: String?) throws -> (Source, [Source], [String]) {
        var notes: [String] = []
        var pivots = try copies(pivot)
        guard !pivots.isEmpty else { throw AgtError.notFound("aucun transcript de la session \(pivot) sur le disque") }
        if let ref = pivotProfile {
            let p = try transfer.profile(ref)
            pivots = pivots.filter { $0.configDir == p.configDir }
            guard !pivots.isEmpty else { throw AgtError.notFound("la session \(pivot.prefix(8)) n'a pas de copie dans \(p.displayLabel)") }
        } else if pivots.count > 1 {
            pivots.sort { ($0.last ?? "") < ($1.last ?? "") }
            notes.append("le pivot existe dans \(pivots.count) profils : copie de \(pivots.last!.profile) retenue (la plus récente)")
        }
        let chosen = pivots.last!
        var sources = [chosen], paths: Set<String> = [chosen.path]
        // Les autres copies du pivot entrent aussi : une copie divergée dans l'autre profil est une partie du sujet,
        // et l'app montre une session, pas une copie.
        for id in [pivot] + others {
            let cs = try copies(id)
            guard !cs.isEmpty else { throw AgtError.notFound("aucun transcript de la session \(id) sur le disque") }
            for c in cs where !paths.contains(c.path) {
                paths.insert(c.path)
                sources.append(c)
            }
        }
        guard sources.count >= 2 else { throw AgtError.invalid("il faut au moins deux sessions à fusionner") }
        return (chosen, sources.sorted { ($0.last ?? "") < ($1.last ?? "") }, notes)
    }

    func problems(pivot: Source, ordered: [Source]) -> [String] {
        var out: [String] = []
        let live = Set(transfer.lifecycle.live.refreshNow().map(\.entry.sessionId))
        for s in ordered where live.contains(s.origin ?? s.sid) {
            out.append("\(s.label) est ouverte (process claude vivant) : l'endormir ou la fermer d'abord")
        }
        var isDir: ObjCBool = false
        if let cwd = pivot.cwd, fm.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue {
            let project = ((pivot.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if Transfer.slug(cwd) != project { out.append("le dossier du pivot (\(cwd)) ne correspond pas à son projet (\(project))") }
        } else {
            out.append("dossier du pivot introuvable : \(pivot.cwd ?? "inconnu")")
        }
        return out
    }

    // MARK: raccord

    static func newUUID() -> String { UUID().uuidString.lowercased() }

    /// Change une borne de compaction en messages ordinaires accrochés à `prevLeaf`. Sous une vraie borne, le
    /// chargeur ignore tout ce qui la précède : une borne au milieu de la chaîne fusionnée couperait les
    /// sessions antérieures. Le résumé devient un message utilisateur ordinaire, suivi de clones (nouveaux uuid)
    /// des messages que la compaction avait gardés tels quels. Rend (uuid du résumé, clones).
    static func unbound(_ lines: inout [Entry], boundary: Entry, prevLeaf: String) throws -> (String, [Entry]) {
        var index: [String: Int] = [:]
        for (i, o) in lines.enumerated() { if let u = uuidOf(o) { index[u] = i } }
        let buuid = uuidOf(boundary) ?? ""
        let kept = ((boundary["compactMetadata"] as? Entry)?["preservedSegment"] as? Entry) ?? [:]
        guard let si = (kept["anchorUuid"] as? String).flatMap({ index[$0] })
            ?? lines.firstIndex(where: { ($0["parentUuid"] as? String) == buuid && ($0["isCompactSummary"] as? Bool) == true }),
            let summaryID = uuidOf(lines[si]) else {
            throw AgtError.refused("borne de compaction sans résumé : format de transcript inattendu")
        }
        let children = lines.indices.filter { (lines[$0]["parentUuid"] as? String) == summaryID }
        lines[si]["parentUuid"] = prevLeaf
        lines[si].removeValue(forKey: "isCompactSummary")
        lines[si].removeValue(forKey: "isVisibleInTranscriptOnly")

        // Messages gardés : de la queue à la tête par les parents ; si la tête n'est pas un ancêtre de la queue,
        // on les laisse de côté plutôt que de deviner.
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

    /// Entrées fusionnées : les messages nouveaux de chaque source accrochés au dernier de la précédente. Un
    /// message déjà pris d'une source antérieure (même uuid : copie dans l'autre profil, fork) n'est écrit
    /// qu'une fois. Rend (entrées, notes, [(source, uuid de son dernier message)]).
    static func splice(_ sources: [Source], newID: String) throws -> ([Entry], [String], [(String, String)]) {
        var out: [Entry] = [], seen = Set<String>(), notes: [String] = [], leaves: [(String, String)] = []
        var prevLeaf: String?
        for src in sources {
            var lines = src.lines
            let chain = activeChain(lines)
            let fresh = chain.filter { uuidOf($0).map { !seen.contains($0) } ?? false }
            guard let root = fresh.first, let rootID = uuidOf(root), let leaf = chain.last.flatMap(uuidOf) else {
                notes.append("\(src.label) n'apporte aucun message nouveau : déjà contenue dans les précédentes")
                continue
            }
            var drop = Set<String>(), after: [String: [Entry]] = [:]
            let later = prevLeaf != nil
            if let prevLeaf {
                if isBoundary(root) {
                    let (summary, clones) = try unbound(&lines, boundary: root, prevLeaf: prevLeaf)
                    drop.insert(rootID)
                    after[summary] = clones
                    notes.append("\(src.label) : borne de compaction retirée, son résumé devient un message ordinaire "
                                 + "(\(clones.count) message(s) conservé(s) recopié(s))")
                } else if let i = lines.firstIndex(where: { uuidOf($0) == rootID }) {
                    lines[i]["parentUuid"] = prevLeaf
                }
            }
            for var o in lines {
                let u = uuidOf(o)
                if let u, seen.contains(u) || drop.contains(u) { continue }
                // Une borne morte d'une source postérieure deviendrait la dernière du fichier.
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

    /// Recopie le dossier de chaque source (résultats d'outils, sous-agents) dans celui de la nouvelle session ;
    /// rend les préfixes ancien → nouveau à réécrire dans le transcript, qui cite ces fichiers par leur chemin.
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
                        notes.append("\(src.label) : \(rel) existe déjà, non recopié")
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
        guard fd >= 0 else { throw AgtError.refused("impossible de créer \(path) : \(String(cString: strerror(errno)))") }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try h.write(contentsOf: Data(text.utf8))
        try h.close()
    }

    /// Écrit la session fusionnée. Rend (id, transcript, notes, sources dont le dernier message n'est pas sur la
    /// chaîne que `--resume` chargera : un raccord cassé).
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

    /// `claude -p` hors de cette session, en mode sûr : aucun hook (journal Notion, boîte du bus), aucun serveur
    /// MCP, aucun CLAUDE.md.
    func claude(_ args: [String], cwd: String, configDir: String, timeout: TimeInterval) throws -> ClaudeCLI.Output {
        try ClaudeCLI.run(["-p", "--safe-mode", "--strict-mcp-config"] + args, cwd: cwd, configDir: configDir,
                          timeout: timeout, binary: claudePath())
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    /// `/compact` en mode headless. Rend (compactée, instantanés de prompt système écrits après, erreur).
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

    /// Reprend sans rien écrire (`--no-session-persistence`) et pose une question.
    func ask(id: String, dest: String, cwd: String, configDir: String, question: String, model: String) throws -> (String, Bool) {
        func stamp() -> [String] {
            let a = (try? fm.attributesOfItem(atPath: dest)) ?? [:]
            return ["\(a[.size] ?? 0)", "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"]
        }
        let before = stamp()
        // --tools prend plusieurs valeurs : il ne doit pas précéder la question, qu'il avalerait.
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

    /// Compacte une copie de `src` (nouvel id, même projet) pour que la fusion tienne dans la fenêtre ; `src`
    /// n'est pas touchée. La copie pointe toujours vers le dossier de `src` pour ses résultats d'outils.
    func precompact(_ src: Source, model: String? = nil, instructions: String = "") throws -> Source {
        let copyID = Self.newUUID()
        let copyPath = ((src.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent("\(copyID).jsonl")
        var text = ""
        for var o in src.lines {
            for key in ["sessionId", "session_id"] where o[key] != nil { o[key] = copyID }
            text += try Self.serialize(o) + "\n"
        }
        try Self.writeExclusive(copyPath, text)
        // La copie tourne sous son propre id, que le résumé citerait sinon comme une session.
        let origin = "Cette conversation est la session \(src.sid) : désigne-la toujours par cet identifiant."
        let (done, _, err) = try compact(id: copyID, dest: copyPath, cwd: src.cwd ?? NSHomeDirectory(), configDir: src.configDir,
                                         instructions: "\(instructions) \(origin)".trimmingCharacters(in: .whitespaces), model: model)
        guard done else {
            discard([copyPath])
            throw AgtError.refused("la compaction d'une copie de \(src.label) a échoué : \(err)")
        }
        var copy = Source(profile: src.profile, configDir: src.configDir, path: copyPath)
        copy.origin = src.sid
        copy.filesDir = src.filesDir
        copy.last = src.last
        return copy
    }

    static func cumulative(_ s: [Source]) -> Int { s.reduce(0) { $0 + ($1.context ?? 0) } }

    /// Remplace les plus grosses sources par des copies compactées jusqu'à ce que le contexte cumulé tienne.
    func shrink(_ ordered: inout [Source], limit: Int, copies: inout [Source], model: String? = nil, instructions: String = "") throws {
        for src in ordered.sorted(by: { ($0.context ?? 0) > ($1.context ?? 0) }) {
            if Self.cumulative(ordered) <= limit { return }
            onProgress("compaction préalable d'une copie de \(src.label) (\((src.context ?? 0) / 1000) k)")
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
        /// Sessions mises à la corbeille par « Fusionner » (toutes les copies), le pivot n'en fait jamais partie.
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

    /// Fusionne. Si `trash`, met à la corbeille les sessions autres que le pivot une fois le raccord vérifié (et
    /// la compaction faite quand elle est demandée). La session fusionnée reste en place si une étape échoue.
    public func run(pivot pivotID: String, others: [String], options o: Options) throws -> Result {
        let version = ClaudeCLI.version(binary: claudePath())
        guard selftestOK(version) else {
            throw AgtError.refused("le test de format n'a pas été passé sur Claude Code \(version) : lancer `agco merge --selftest`")
        }
        var (pivot, ordered, notes) = try gather(pivot: pivotID, others: others, pivotProfile: o.pivotProfile)
        let blockers = problems(pivot: pivot, ordered: ordered)
        guard blockers.isEmpty else { throw AgtError.refused("fusion refusée : " + blockers.joined(separator: " ; ")) }
        var copies: [Source] = []
        defer { discard(copies.map(\.path)) }
        if o.compact, Self.cumulative(ordered) > Self.limit {
            try shrink(&ordered, limit: Self.limit, copies: &copies)
            if Self.cumulative(ordered) > Self.limit {
                throw AgtError.refused("même compactées, les sources dépassent ~\(Self.limit / 1000) k tokens : fusionner en deux fois")
            }
        }
        onProgress("raccord des transcripts")
        let (newID, dest, writeNotes, lost) = try write(pivot: pivot, ordered: ordered, name: o.name)
        notes += writeNotes
        transfer.rescan()
        guard lost.isEmpty else {
            throw AgtError.refused("raccord incomplet : \(lost.joined(separator: ", ")) hors de la chaîne chargée par --resume. "
                                   + "Session laissée pour inspection, sources intactes : \(dest)")
        }
        let cwd = pivot.cwd ?? NSHomeDirectory()
        var result = Result(session: newID, transcript: dest, notes: notes, compacted: false, snapshots: 0, verification: nil,
                            verification_wrote: false, resume_command: Queries.resumeCommand(sessionID: newID, configDir: pivot.configDir, cwd: cwd),
                            trashed: [])
        if o.compact {
            onProgress("compaction (tout le contexte fusionné part une fois au modèle)")
            let topic = o.name.map { " (\($0))" } ?? ""
            let instructions = o.instructions ?? String(format: Self.instructionsTemplate, topic)
            let (done, snapshots, err) = try compact(id: newID, dest: dest, cwd: cwd, configDir: pivot.configDir, instructions: instructions)
            guard done else {
                throw AgtError.refused("la compaction a échoué ; la session fusionnée \(newID.prefix(8)) existe mais n'est pas compactée, sources intactes : \(err)")
            }
            result.compacted = true
            result.snapshots = snapshots
            onProgress("vérification (haiku, reprise sans écriture)")
            let (answer, unchanged) = try ask(id: newID, dest: dest, cwd: cwd, configDir: pivot.configDir, question: Self.verifyQuestion, model: "haiku")
            result.verification = answer
            result.verification_wrote = !unchanged
        }
        if o.trash {
            for id in Set(ordered.map { $0.origin ?? $0.sid }).subtracting([pivot.sid]).sorted() {
                onProgress("corbeille : \(id.prefix(8))")
                _ = try transfer.delete(id)
                result.trashed.append(id)
            }
        }
        transfer.rescan()
        AgtLog.shared.info("merge \(ordered.count) sources → \(newID.prefix(8)) (compactée : \(result.compacted), corbeille : \(result.trashed.count))")
        return result
    }

    // MARK: test de format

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

    /// Reconstruit, sur des sessions haiku jetables, chaque cas dont la fusion dépend (bornes de compaction,
    /// historique partagé entre deux copies, copies compactées au préalable), puis vérifie que la session
    /// fusionnée connaît les six mots de code avant et après compaction. Les sessions vivent sous `llm-runs/`,
    /// que l'ingesteur ignore, et partent à la corbeille à la fin.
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
            guard r.status == 0 else { throw AgtError.refused("claude a échoué (\(r.status)) : \(Self.clip(r.stderr.isEmpty ? r.stdout : r.stderr, 300))") }
        }
        func start(_ code: String) throws -> String {
            let sid = Self.newUUID()
            try turn(["--session-id", sid], "Session de test. Mot de code : \(code). Réponds seulement : OK.")
            return sid
        }
        func add(_ sid: String, _ code: String) throws { try turn(["--resume", sid], "Autre mot de code : \(code). Réponds seulement : OK.") }
        // Sonnet et une consigne explicite : un résumé haiku par défaut perd parfois les codes, et le test jugerait
        // alors la fusion sur des sources qui les ont déjà perdus.
        func compactSource(_ sid: String) throws { try turn(["--resume", sid], "/compact" + Self.keepCodes, model: "sonnet") }
        func missing(_ text: String, _ list: [String] = codes) -> [String] { list.filter { !text.contains($0) } }
        func detail(_ m: [String], _ answer: String = "") -> String {
            m.isEmpty ? "" : "manquants : \(m.joined(separator: ", "))" + (answer.isEmpty ? "" : " — réponse : \(Self.clip(answer, 200))")
        }
        func path(_ sid: String) -> String { (project as NSString).appendingPathComponent("\(sid).jsonl") }
        func source(_ sid: String) -> Source { Source(profile: profile.displayLabel, configDir: configDir, path: path(sid)) }

        do {
            onProgress("sessions jetables (haiku, mode sûr)")
            let p1 = try start("ALPHA-7")
            try add(p1, "BRAVO-3")
            try compactSource(p1)
            let p2 = try start("CHARLIE-5")
            try add(p2, "DELTA-9")
            try compactSource(p2)
            // p3 : p2 copiée sous un autre id puis prolongée, comme une session transférée dans l'autre profil qui
            // a continué des deux côtés ; elle partage les messages de p2 jusqu'à la copie.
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
                checks.append(Check(label: "préparation : \(sid.prefix(8)) compactée, chargée avec \(list.joined(separator: ", "))",
                                    ok: compacted && m.isEmpty, detail: detail(m)))
            }
            // Le contrôle de la chaîne est le déterministe ; les questions vérifient que Claude Code la charge bien.
            // Sonnet, pas haiku : haiku oublie les codes qu'il ne trouve que dans des résumés.
            let instructions = String(format: Self.instructionsTemplate, " (test)") + Self.keepCodes
            for (label, pre) in [("fusion directe", false), ("copies compactées au préalable", true)] {
                onProgress(label)
                let pivot = source(p2)
                var ordered = [source(p1), pivot, source(p3)].sorted { ($0.last ?? "") < ($1.last ?? "") }
                var copies: [Source] = []
                defer { discard(copies.map(\.path)) }
                if pre { try shrink(&ordered, limit: 0, copies: &copies, model: "sonnet", instructions: Self.keepCodes.trimmingCharacters(in: .whitespaces)) }
                let (newID, dest, _, lost) = try write(pivot: pivot, ordered: ordered, name: "selftest \(label)")
                var m = missing(Self.loadedText(dest))
                checks.append(Check(label: "\(label) : chaîne chargée complète", ok: m.isEmpty && lost.isEmpty,
                                    detail: detail(m).isEmpty ? (lost.isEmpty ? "" : "hors chaîne : \(lost.joined(separator: ", "))") : detail(m)))
                var (answer, unchanged) = try ask(id: newID, dest: dest, cwd: workPath, configDir: configDir, question: Self.selftestQuestion, model: "sonnet")
                m = missing(answer)
                checks.append(Check(label: "\(label) : reprise par Claude Code", ok: m.isEmpty, detail: detail(m, answer)))
                checks.append(Check(label: "\(label) : reprise sans écriture", ok: unchanged, detail: ""))
                let (done, snapshots, err) = try compact(id: newID, dest: dest, cwd: workPath, configDir: configDir, instructions: instructions, model: "sonnet")
                checks.append(Check(label: "\(label) : compaction, sans instantané de prompt système", ok: done && snapshots == 0,
                                    detail: err.isEmpty ? (snapshots > 0 ? "\(snapshots) instantané(s)" : "") : err))
                (answer, _) = try ask(id: newID, dest: dest, cwd: workPath, configDir: configDir, question: Self.selftestQuestion, model: "sonnet")
                m = missing(answer)
                checks.append(Check(label: "\(label) : après compaction", ok: m.isEmpty, detail: detail(m, answer)))
            }
        } catch {
            checks.append(Check(label: "exécution", ok: false, detail: "\(error)"))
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
