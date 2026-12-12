import Foundation
import GRDB

/// Room: a discussion between live sessions of the same profile, led by a facilitator session that the app
/// launches in a new tab. The facilitator writes to the participants with Claude Code's messaging
/// (`SendMessage`), which wakes an idle session; each participant replies to its address. Tested on
/// 11/23: a participant acts on what it is asked, within
/// the limits of its permissions. The facilitator's instructions therefore come from the user, who reviews them before
/// opening, and they cap the number of rounds.
public struct Room: Codable, Sendable, Hashable, Identifiable {
    public struct Participant: Codable, Sendable, Hashable {
        public var sessionID: String
        public var name: String
        /// `uds:<socket>` address: it survives renames (the title hook renames on every turn).
        public var address: String
        public var cwd: String?

        /// Permission mode of the session at opening (`default`, `acceptEdits`, `plan`, `bypassPermissions`…),
        /// read from its transcript. Nil: unknown, or room opened before this version.
        public var permissionMode: String?

        public init(sessionID: String, name: String, address: String, cwd: String?, permissionMode: String? = nil) {
            self.sessionID = sessionID; self.name = name; self.address = address; self.cwd = cwd; self.permissionMode = permissionMode
        }

        /// Participant that is asleep, stopped or without messaging: the facilitator questions it with `agco ask`
        /// (address `ask:<id>`), without waking it.
        public var answersByAsk: Bool { address.hasPrefix("ask:") }
        public static func askAddress(_ sessionID: String) -> String { "ask:\(sessionID)" }

        /// Session of a colleague from the space (`RoomRemote`): address `collegue:<bus>:<identity>`. It has no
        /// session identifier here: the colleague picks their session when accepting.
        public static func remote(bus: String, handle: String) -> Participant {
            Participant(sessionID: "", name: L(format: "%@ (colleague)", handle), address: "collegue:\(bus):\(handle)", cwd: nil)
        }
        public var remote: (bus: String, handle: String)? {
            let parts = address.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "collegue" else { return nil }
            return (parts[1], parts[2])
        }
        /// Questioned through a command (`agco ask`) rather than through messaging.
        public var answersByCommand: Bool { answersByAsk || remote != nil }
    }

    public var id: String
    public var subject: String
    public var animatorSessionID: String
    public var configDir: String
    public var cwd: String
    public var participants: [Participant]
    public var maxRounds: Int
    public var createdAt: Int64
    /// Room budget at API rates, participants included. nil: no budget (room from before v12).
    public var maxUSD: Double?
    public var warnedAt: Int64?
    public var stoppedAt: Int64?
    /// "budget": the daemon put the facilitator to sleep when the budget was reached.
    public var stopReason: String?

    public init(id: String, subject: String, animatorSessionID: String, configDir: String, cwd: String,
                participants: [Participant], maxRounds: Int, createdAt: Int64, maxUSD: Double? = nil,
                warnedAt: Int64? = nil, stoppedAt: Int64? = nil, stopReason: String? = nil) {
        self.id = id; self.subject = subject; self.animatorSessionID = animatorSessionID; self.configDir = configDir
        self.cwd = cwd; self.participants = participants; self.maxRounds = maxRounds; self.createdAt = createdAt
        self.maxUSD = maxUSD; self.warnedAt = warnedAt; self.stoppedAt = stoppedAt; self.stopReason = stopReason
    }

    /// Name of the facilitator session: the beginning of the topic. The full topic is in the instructions.
    public var animatorName: String { L(format: "Room · %@", Rooms.shortSubject(subject)) }
}

/// A line of a room's thread, read back from the facilitator's transcript.
public struct RoomMessage: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case brief = "consigne"       // the opening instructions, written by the app and reviewed by the user
        case send = "envoi"          // the facilitator writes to a participant
        case reception      // a participant replies
        case animator = "animatrice"     // what the facilitator says in its tab (summary, follow-ups)
        case user = "utilisateur"    // the user steps in, in the facilitator's tab
    }
    public var kind: Kind
    public var from: String
    public var to: String?
    public var text: String
    public var ts: String?
}

public enum Rooms {
    public static let maxParticipants = 6
    public static let roundsRange = 1...10
    /// `maxRounds` at 0: no round limit, the facilitator concludes when the positions have converged.
    public static let unlimitedRounds = 0
    public static func validRounds(_ n: Int) -> Bool { n == unlimitedRounds || roundsRange.contains(n) }

    /// Folder where the facilitator opens, whose instructions it loads (CLAUDE.md, skills, settings): the one the
    /// user chose if it exists, otherwise that of the first participant whose folder still exists,
    /// otherwise the home folder. A choice that is not a folder is an error, not a silent fallback.
    public static func animatorDirectory(chosen: String?, participants: [Room.Participant],
                                         home: String = NSHomeDirectory()) throws -> String {
        let fm = FileManager.default
        if let chosen = chosen?.trimmingCharacters(in: .whitespacesAndNewlines), !chosen.isEmpty {
            let path = URL(fileURLWithPath: (chosen as NSString).expandingTildeInPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw AgtError.invalid(L(format: "host folder not found: %@", chosen))
            }
            return path
        }
        return participants.compactMap(\.cwd).first(where: { fm.fileExists(atPath: $0) }) ?? home
    }
    /// "3 tours au plus" (at most 3 rounds), or "sans limite de tours" (no round limit).
    public static func roundsLabel(_ n: Int) -> String {
        n == unlimitedRounds ? L("no round limit") : n > 1 ? L(format: "at most %lld rounds", Int64(n)) : L("at most 1 round")
    }
    public static let budgetRange = 0.1...50.0
    public static let defaultBudget = 2.0
    /// Suggested budget: measured on 11/23, a session costs about $0.40 on its first round in the room
    /// (it rereads its whole context, and a woken session rewrites it to the cache), then less on the following
    /// rounds (cache reads). We count $0.50 per session, facilitator included, for the first round, then
    /// $0.25 per round, rounded up to the next half dollar.
    public static func suggestedBudget(participants: Int, rounds: Int) -> Double {
        let sessions = Double(participants + 1)
        let raw = 0.5 * sessions + 0.25 * sessions * Double(max(rounds - 1, 0))
        return min(max((raw * 2).rounded(.up) / 2, budgetRange.lowerBound), budgetRange.upperBound)
    }
    /// Share of the budget at which the user is warned.
    public static let warnShare = 0.8

    /// The facilitator's instructions. They name each participant by name and address, set the number of
    /// rounds and ask for a summary.
    public static func prompt(subject: String, participants: [Room.Participant], maxRounds: Int, maxUSD: Double? = nil) -> String {
        let budget = maxUSD.map { b in
            "\n6. Budget : \(String(format: "%.2f", b)) $ au tarif API pour toute la salle, participantes comprises. L'app suit le coût et arrête la salle à ce montant, sans synthèse. Écris des messages courts, et passe à la synthèse sans attendre le dernier tour dès que les positions ont convergé."
        } ?? ""
        let list = participants.map { p -> String in
            if let r = p.remote {
                return "- « \(p.name) » : session d'un collègue, sur son Mac, à interroger par Bash avec `agco ask @\(r.handle) '<message>'`"
            }
            return (p.answersByAsk
                ? "- « \(p.name) » : endormie, à interroger par Bash avec `agco ask \(p.sessionID) '<message>'`"
                : "- « \(p.name) » : adresse `\(p.address)`")
                + (p.cwd.map { ", dossier \($0)" } ?? "")
        }.joined(separator: "\n")
        let rounds = maxRounds == unlimitedRounds
            ? "Pas de nombre de tours fixé : continue tant que les échanges apportent du nouveau, et passe à la synthèse dès que les positions ont convergé."
            : "\(maxRounds) tour\(maxRounds > 1 ? "s" : "") au plus."
        let anyLive = participants.contains { !$0.answersByCommand }
        let anyAsleep = participants.contains { $0.answersByCommand }
        let anyRemote = participants.contains { $0.remote != nil }
        var write: [String] = []
        if anyLive { write.append("Écris à chaque participante qui a une adresse avec SendMessage, en mettant son adresse exacte dans `to` (pas son nom : il peut changer).") }
        if anyAsleep { write.append("Interroge chaque participante \(anyRemote ? "sans adresse" : "endormie") avec la commande indiquée, le message entre guillemets simples (écris les apostrophes ’, jamais ', qui fermerait les guillemets) : elle répond dans la sortie de la commande, sans être réveillée, et se souvient des messages précédents pendant une heure. Une commande à la fois.") }
        if anyRemote { write.append("La session d'un collègue répond par l'espace d'équipe, depuis son Mac : donne à sa commande un délai de 10 minutes. Ses messages font 3900 caractères au plus. Si la commande dit que l'invitation n'est pas encore acceptée, continue avec les autres et réessaie au tour suivant ; si le collègue a refusé ou s'est retiré, poursuis sans lui.") }
        let reply = anyLive ? "Demande à celles qui ont une adresse de te répondre par SendMessage, en quelques paragraphes au plus." : "Demande des réponses de quelques paragraphes au plus."
        let wait = anyLive ? "\n4. N'attends pas en boucle : les réponses par SendMessage arrivent toutes seules."
                           : "\n4. Chaque réponse arrive dans la sortie de la commande : n'attends rien d'autre."
        let close = anyLive ? "préviens chaque participante qui a une adresse que la salle est close, puis " : ""
        return """
        Tu animes une salle de discussion entre plusieurs \(anyRemote ? "sessions Claude Code, des miennes et celles de collègues" : "de mes sessions Claude Code"). Sujet : \(subject)

        Tu es une session à part, lancée pour animer : tu n'es aucune des participantes, même si ton dossier de travail est celui de l'une d'elles.

        Participantes :
        \(list)

        Règles :
        1. \(write.joined(separator: " ")) Présente la salle, le sujet et les autres participantes dans ton premier message.
        2. Un tour = un message à chaque participante et sa réponse. \(rounds) Confronte les réponses d'un tour au suivant : relaie à chacune ce que les autres ont dit quand c'est utile.
        3. \(reply) Ne leur demande pas de modifier des fichiers, de lancer des commandes ou de pousser quoi que ce soit, sauf si le sujet le demande explicitement.\(wait)
        5. À la fin, \(close)écris-moi ici une synthèse : les points d'accord, les désaccords, les décisions à prendre et qui fait quoi.\(budget)
        """
    }


    /// Last permission mode written in a transcript (`permissionMode` field of the user's messages),
    /// read from its last MB.
    public static func permissionMode(transcript path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
        let tail = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
        // `.backwards` has no effect on a regular expression: the last match is taken.
        let re = try! NSRegularExpression(pattern: #""permissionMode":"([A-Za-z]+)""#)
        guard let m = re.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let r = Range(m.range(at: 1), in: tail) else { return nil }
        return String(tail[r])
    }

    /// The facilitator's mode: that of the participants who write through messaging. A session in a different
    /// mode from the sender keeps its messages pending its user's approval (seen on 11/23).
    public static func animatorMode(_ participants: [Room.Participant]) -> String? {
        participants.first { !$0.answersByCommand && $0.permissionMode != nil }?.permissionMode
    }

    /// Tool allowed by default for the facilitator when a participant replies through `agco ask`.
    public static let askTool = "Bash(agco ask:*)"

    /// Beginning of a topic, on one line: a session's name is read in a tab title.
    public static func shortSubject(_ subject: String, max: Int = 60) -> String {
        let line = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > max else { return line }
        let cut = line.prefix(max)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return (words.count >= max / 2 ? words : cut) + "…"
    }

    /// Writes the instructions to a private file, which the launch command reads. Returns its path.
    public static func writePrompt(_ text: String, roomID: String, in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
        let f = dir.appendingPathComponent("agco-salle-\(roomID).txt")
        guard FileManager.default.createFile(atPath: f.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AgtError.refused(L(format: "room instructions: cannot write %@", f.path))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        return f.path
    }

    /// Command that launches the facilitator. The instructions do not travel in it: they are read from `promptFile`. A command
    /// typed into a tab that is opening arrives before the shell reads its input, and the terminal then cuts
    /// every line at 1024 bytes, newline included: the command stayed at the prompt, truncated and never
    /// run (seen on 11/26 with a 480-character topic, present twice in the line).
    public static func launchCommand(_ r: Room, promptFile: String) -> String {
        var allow = r.participants.contains(where: \.answersByCommand) ? " --allowedTools \(shellQuoted(askTool))" : ""
        // Always explicit, `default` included: the profile may set another default mode (seen on 11/23:
        // facilitator in bypass through the settings, participant in default, message held back).
        if let mode = animatorMode(r.participants) { allow += " --permission-mode \(shellQuoted(mode))" }
        // `--allowedTools` takes several values: placed right before the instructions, it would swallow them as a tool.
        // "--": reviewed instructions may start with a dash.
        return "cd \(shellQuoted(r.cwd)) && CLAUDE_CONFIG_DIR=\(shellQuoted(r.configDir)) claude\(allow) --session-id \(r.animatorSessionID) -n \(shellQuoted(r.animatorName)) -- \"$(cat \(shellQuoted(promptFile)))\""
    }

    public static func save(_ db: Database, _ r: Room) throws {
        let parts = String(decoding: try JSONEncoder().encode(r.participants), as: UTF8.self)
        try db.execute(sql: """
            INSERT INTO rooms(id, subject, animator_session_id, config_dir, cwd, participants, max_rounds, created_at, max_usd)
            VALUES(?,?,?,?,?,?,?,?,?)
            """, arguments: [r.id, r.subject, r.animatorSessionID, r.configDir, r.cwd, parts, r.maxRounds, r.createdAt, r.maxUSD])
    }

    public static func list(_ db: Database) throws -> [Room] {
        try Row.fetchAll(db, sql: "SELECT * FROM rooms ORDER BY created_at DESC").map { row in
            let parts: String = row["participants"]
            return Room(id: row["id"], subject: row["subject"], animatorSessionID: row["animator_session_id"],
                        configDir: row["config_dir"], cwd: row["cwd"],
                        participants: (try? JSONDecoder().decode([Room.Participant].self, from: Data(parts.utf8))) ?? [],
                        maxRounds: row["max_rounds"], createdAt: row["created_at"], maxUSD: row["max_usd"],
                        warnedAt: row["warned_at"], stoppedAt: row["stopped_at"], stopReason: row["stop_reason"])
        }
    }

    public static func find(_ db: Database, id: String) throws -> Room? {
        try list(db).first { $0.id == id || $0.animatorSessionID == id }
    }

    /// The facilitator's transcript: `<profile>/projects/<folder>/<id>.jsonl`, the folder being encoded by
    /// Claude Code. We search for it rather than redoing the encoding. `indexed` adds the copies the index knows
    /// in other profiles: a `claude` shell wrapper that picks the profile itself can ignore `CLAUDE_CONFIG_DIR`,
    /// and the facilitator then writes in another profile than the room's (seen on 2026-12-11: empty thread).
    /// The largest copy wins.
    public static func transcript(_ r: Room, indexed: [String] = []) -> String? {
        let projects = (r.configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        var found = indexed.filter { ($0 as NSString).lastPathComponent == "\(r.animatorSessionID).jsonl" }
        for dir in (try? fm.contentsOfDirectory(atPath: projects)) ?? [] {
            found.append((projects as NSString).appendingPathComponent("\(dir)/\(r.animatorSessionID).jsonl"))
        }
        func size(_ p: String) -> Int? { (try? fm.attributesOfItem(atPath: p))?[.size] as? Int }
        return found.compactMap { p in size(p).map { (p, $0) } }.max { $0.1 < $1.1 }?.0
    }

    /// The room's thread, in the order of the facilitator's transcript.
    public static func thread(_ r: Room, indexed: [String] = []) -> [RoomMessage] {
        guard let path = transcript(r, indexed: indexed), let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return thread(jsonl: raw, room: r)
    }

    public static func thread(jsonl: String, room r: Room) -> [RoomMessage] {
        let byAddress = Dictionary(r.participants.map { ($0.address, $0.name) }, uniquingKeysWith: { a, _ in a })
        var out: [RoomMessage] = []
        var sawPrompt = false
        // `agco ask` in progress: Bash call id → name of the participant questioned.
        var asks: [String: String] = [:]
        for line in jsonl.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = o["type"] as? String else { continue }
            let ts = o["timestamp"] as? String
            // Message received while the facilitator was working: delivered as an attachment (`queued_command`), not as a
            // user line (seen on 11/23, room d06efe28). `queue-operation` lines are just the queue.
            if type == "attachment", let a = o["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
               let prompt = a["prompt"] as? String, let m = crossSession(prompt) {
                out.append(RoomMessage(kind: .reception, from: byAddress[m.from] ?? m.name ?? m.from, to: nil, text: m.body, ts: ts))
                continue
            }
            guard let msg = o["message"] as? [String: Any] else { continue }
            if o["isSidechain"] as? Bool == true { continue }
            switch type {
            case "user":
                for (useID, result) in toolResults(msg["content"]) {
                    guard let name = asks.removeValue(forKey: useID) else { continue }
                    out.append(RoomMessage(kind: .reception, from: name, to: nil, text: askAnswer(result), ts: ts))
                }
                for text in texts(msg["content"]) {
                    if let m = crossSession(text) {
                        out.append(RoomMessage(kind: .reception, from: byAddress[m.from] ?? m.name ?? m.from, to: nil, text: m.body, ts: ts))
                    } else if !sawPrompt {
                        sawPrompt = true
                        out.append(RoomMessage(kind: .brief, from: L("you"), to: nil, text: text, ts: ts))
                    } else if !text.hasPrefix("<") {
                        out.append(RoomMessage(kind: .user, from: L("you"), to: nil, text: text, ts: ts))
                    }
                }
            case "assistant":
                guard let content = msg["content"] as? [[String: Any]] else { continue }
                for c in content {
                    if c["type"] as? String == "tool_use", c["name"] as? String == "SendMessage",
                       let input = c["input"] as? [String: Any], let to = input["to"] as? String,
                       let body = input["message"] as? String, !body.isEmpty {
                        out.append(RoomMessage(kind: .send, from: L("host"), to: byAddress[to] ?? to, text: body, ts: ts))
                    } else if c["type"] as? String == "tool_use", c["name"] as? String == "Bash",
                              let cmd = (c["input"] as? [String: Any])?["command"] as? String,
                              let ask = askCommand(cmd, participants: r.participants) {
                        if let useID = c["id"] as? String { asks[useID] = ask.name }
                        out.append(RoomMessage(kind: .send, from: L("host"), to: ask.name, text: ask.message, ts: ts))
                    } else if c["type"] as? String == "text", let t = c["text"] as? String,
                              !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.append(RoomMessage(kind: .animator, from: L("host"), to: nil, text: t, ts: ts))
                    }
                }
            default: continue
            }
        }
        return out
    }

    /// Tool results of a user line: (call id, text).
    static func toolResults(_ content: Any?) -> [(String, String)] {
        guard let a = content as? [[String: Any]] else { return [] }
        return a.compactMap { c in
            guard c["type"] as? String == "tool_result", let id = c["tool_use_id"] as? String else { return nil }
            if let s = c["content"] as? String { return (id, s) }
            return (id, texts(c["content"]).joined(separator: "\n"))
        }
    }

    /// Answer of `agco ask`, without its last line ("— 0,32 $ au tarif API, 5 s").
    static func askAnswer(_ out: String) -> String {
        var lines = out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        if lines.last?.hasPrefix("— ") == true { lines.removeLast() }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `agco ask <id> '<message>'` addressed to a participant of the room: (name, message). Transcripts of rooms
    /// opened by an earlier version say `agco demander`, still accepted.
    public static func askCommand(_ cmd: String, participants: [Room.Participant]) -> (name: String, message: String)? {
        let words = shellWords(cmd)
        guard let i = words.firstIndex(where: { $0 == "ask" || $0 == "demander" }), i > 0, words[i - 1].hasSuffix("agco"), words.count > i + 2 else { return nil }
        let ref = words[i + 1]
        let p: Room.Participant?
        if ref.hasPrefix("@") {
            p = participants.first { $0.remote?.handle == String(ref.dropFirst()) }
        } else {
            p = ref.count >= 4 ? participants.first { !$0.sessionID.isEmpty && $0.sessionID.hasPrefix(ref) } : nil
        }
        guard let p else { return nil }
        let message = words[(i + 2)...].filter { !$0.hasPrefix("--") }.joined(separator: " ")
        return (p.name, message)
    }

    /// Splitting of a simple shell command: single and double quotes, backslash.
    static func shellWords(_ s: String) -> [String] {
        var words: [String] = [], cur = "", inWord = false
        var quote: Character?
        var escape = false
        for ch in s {
            if escape { cur.append(ch); escape = false; inWord = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else if ch == "\\" && q == "\"" { escape = true } else { cur.append(ch) }
                continue
            }
            switch ch {
            case "'", "\"": quote = ch; inWord = true
            case "\\": escape = true
            case " ", "\t", "\n":
                if inWord { words.append(cur); cur = ""; inWord = false }
            default: cur.append(ch); inWord = true
            }
        }
        if inWord { words.append(cur) }
        return words
    }

    static func texts(_ content: Any?) -> [String] {
        if let s = content as? String { return [s] }
        guard let a = content as? [[String: Any]] else { return [] }
        return a.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
    }

    /// `<cross-session-message from="uds:…" from-name="…" …>text</cross-session-message>`, preceded by an
    /// announcement sentence from Claude Code.
    public static func crossSession(_ text: String) -> (from: String, name: String?, body: String)? {
        guard let open = text.range(of: "<cross-session-message"),
              let close = text.range(of: ">", range: open.upperBound..<text.endIndex) else { return nil }
        let attrs = String(text[open.upperBound..<close.lowerBound])
        func attr(_ k: String) -> String? {
            guard let r = attrs.range(of: #"\b\#(k)="([^"]*)""#, options: .regularExpression) else { return nil }
            let m = attrs[r]
            return String(m[m.index(m.firstIndex(of: "\"")!, offsetBy: 1)..<m.index(before: m.endIndex)])
        }
        guard let from = attr("from") else { return nil }
        let end = text.range(of: "</cross-session-message>", range: close.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        let body = text[close.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return (from, attr("from-name"), body)
    }
}

