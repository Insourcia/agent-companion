import Foundation
import GRDB

/// Salle : discussion entre des sessions vivantes du même profil, menée par une session animatrice que l'app
/// lance dans un nouvel onglet. L'animatrice écrit aux participantes avec la messagerie de Claude Code
/// (`SendMessage`), qui réveille une session inactive ; chaque participante répond à son adresse. Testé le
/// 23/11 : une participante agit sur ce qu'on lui demande, dans
/// la limite de ses permissions. La consigne de l'animatrice vient donc de l'utilisateur, qui la relit avant
/// l'ouverture, et elle borne le nombre de tours.
public struct Room: Codable, Sendable, Hashable, Identifiable {
    public struct Participant: Codable, Sendable, Hashable {
        public var sessionID: String
        public var name: String
        /// Adresse `uds:<socket>` : elle survit aux renommages (le hook de titre renomme à chaque tour).
        public var address: String
        public var cwd: String?

        /// Mode de permissions de la session à l'ouverture (`default`, `acceptEdits`, `plan`, `bypassPermissions`…),
        /// lu dans son transcript. Nil : inconnu, ou salle ouverte avant cette version.
        public var permissionMode: String?

        public init(sessionID: String, name: String, address: String, cwd: String?, permissionMode: String? = nil) {
            self.sessionID = sessionID; self.name = name; self.address = address; self.cwd = cwd; self.permissionMode = permissionMode
        }

        /// Participante endormie, arrêtée ou sans messagerie : l'animatrice l'interroge par `agco demander`
        /// (adresse `ask:<id>`), sans la réveiller.
        public var answersByAsk: Bool { address.hasPrefix("ask:") }
        public static func askAddress(_ sessionID: String) -> String { "ask:\(sessionID)" }

        /// Session d'un collègue de l'espace (`RoomRemote`) : adresse `collegue:<bus>:<identité>`. Elle n'a pas
        /// d'identifiant de session ici : le collègue choisit sa session en acceptant.
        public static func remote(bus: String, handle: String) -> Participant {
            Participant(sessionID: "", name: "\(handle) (collègue)", address: "collegue:\(bus):\(handle)", cwd: nil)
        }
        public var remote: (bus: String, handle: String)? {
            let parts = address.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "collegue" else { return nil }
            return (parts[1], parts[2])
        }
        /// Interrogée par une commande (`agco demander`) plutôt que par la messagerie.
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
    /// Budget de la salle au tarif API, participantes comprises. nil : pas de budget (salle d'avant la v12).
    public var maxUSD: Double?
    public var warnedAt: Int64?
    public var stoppedAt: Int64?
    /// « budget » : le démon a endormi l'animatrice en atteignant le budget.
    public var stopReason: String?

    public init(id: String, subject: String, animatorSessionID: String, configDir: String, cwd: String,
                participants: [Participant], maxRounds: Int, createdAt: Int64, maxUSD: Double? = nil,
                warnedAt: Int64? = nil, stoppedAt: Int64? = nil, stopReason: String? = nil) {
        self.id = id; self.subject = subject; self.animatorSessionID = animatorSessionID; self.configDir = configDir
        self.cwd = cwd; self.participants = participants; self.maxRounds = maxRounds; self.createdAt = createdAt
        self.maxUSD = maxUSD; self.warnedAt = warnedAt; self.stoppedAt = stoppedAt; self.stopReason = stopReason
    }

    /// Nom de la session animatrice : le début du sujet. Le sujet entier est dans la consigne.
    public var animatorName: String { "Salle · \(Rooms.shortSubject(subject))" }
}

/// Une ligne du fil d'une salle, relue dans le transcript de l'animatrice.
public struct RoomMessage: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case consigne       // la consigne de départ, écrite par l'app et relue par l'utilisateur
        case envoi          // l'animatrice écrit à une participante
        case reception      // une participante répond
        case animatrice     // ce que l'animatrice dit dans son onglet (synthèse, relances)
        case utilisateur    // l'utilisateur intervient dans l'onglet de l'animatrice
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
    /// `maxRounds` à 0 : pas de limite de tours, l'animatrice conclut quand les positions ont convergé.
    public static let unlimitedRounds = 0
    public static func validRounds(_ n: Int) -> Bool { n == unlimitedRounds || roundsRange.contains(n) }

    /// Dossier où s'ouvre l'animatrice, dont elle charge les consignes (CLAUDE.md, skills, réglages) : celui que
    /// l'utilisateur a choisi s'il existe, sinon celui de la première participante dont le dossier existe encore,
    /// sinon le dossier personnel. Un choix qui n'est pas un dossier est une erreur, pas un repli silencieux.
    public static func animatorDirectory(chosen: String?, participants: [Room.Participant],
                                         home: String = NSHomeDirectory()) throws -> String {
        let fm = FileManager.default
        if let chosen = chosen?.trimmingCharacters(in: .whitespacesAndNewlines), !chosen.isEmpty {
            let path = URL(fileURLWithPath: (chosen as NSString).expandingTildeInPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw AgtError.invalid("dossier de l'animatrice introuvable : \(chosen)")
            }
            return path
        }
        return participants.compactMap(\.cwd).first(where: { fm.fileExists(atPath: $0) }) ?? home
    }
    /// « 3 tours au plus », ou « sans limite de tours ».
    public static func roundsLabel(_ n: Int) -> String {
        n == unlimitedRounds ? L("sans limite de tours") : n > 1 ? L(format: "%lld tours au plus", Int64(n)) : L("1 tour au plus")
    }
    public static let budgetRange = 0.1...50.0
    public static let defaultBudget = 2.0
    /// Budget proposé : mesuré le 23/11, une session coûte environ 0,40 $ à son premier tour dans la salle
    /// (elle relit tout son contexte, et une session réveillée le réécrit en cache), puis moins aux tours
    /// suivants (lecture du cache). On compte 0,50 $ par session, animatrice comprise, au premier tour, puis
    /// 0,25 $ par tour, arrondi au demi-dollar supérieur.
    public static func suggestedBudget(participants: Int, rounds: Int) -> Double {
        let sessions = Double(participants + 1)
        let raw = 0.5 * sessions + 0.25 * sessions * Double(max(rounds - 1, 0))
        return min(max((raw * 2).rounded(.up) / 2, budgetRange.lowerBound), budgetRange.upperBound)
    }
    /// Part du budget à laquelle l'utilisateur est prévenu.
    public static let warnShare = 0.8

    /// Consigne de l'animatrice. Elle nomme chaque participante par son nom et son adresse, fixe le nombre de
    /// tours et demande une synthèse.
    public static func prompt(subject: String, participants: [Room.Participant], maxRounds: Int, maxUSD: Double? = nil) -> String {
        let budget = maxUSD.map { b in
            "\n6. Budget : \(String(format: "%.2f", b)) $ au tarif API pour toute la salle, participantes comprises. L'app suit le coût et arrête la salle à ce montant, sans synthèse. Écris des messages courts, et passe à la synthèse sans attendre le dernier tour dès que les positions ont convergé."
        } ?? ""
        let list = participants.map { p -> String in
            if let r = p.remote {
                return "- « \(p.name) » : session d'un collègue, sur son Mac, à interroger par Bash avec `agco demander @\(r.handle) '<message>'`"
            }
            return (p.answersByAsk
                ? "- « \(p.name) » : endormie, à interroger par Bash avec `agco demander \(p.sessionID) '<message>'`"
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


    /// Dernier mode de permissions écrit dans un transcript (champ `permissionMode` des messages de l'utilisateur),
    /// lu dans son dernier Mo.
    public static func permissionMode(transcript path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
        let tail = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
        // `.backwards` est sans effet sur une expression régulière : on prend la dernière correspondance.
        let re = try! NSRegularExpression(pattern: #""permissionMode":"([A-Za-z]+)""#)
        guard let m = re.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let r = Range(m.range(at: 1), in: tail) else { return nil }
        return String(tail[r])
    }

    /// Mode de l'animatrice : celui des participantes qui écrivent par la messagerie. Une session dans un autre
    /// mode que l'expéditrice garde ses messages en attente de l'accord de son utilisateur (vu le 23/11).
    public static func animatorMode(_ participants: [Room.Participant]) -> String? {
        participants.first { !$0.answersByCommand && $0.permissionMode != nil }?.permissionMode
    }

    /// Outil autorisé d'office à l'animatrice quand une participante répond par `agco demander`.
    public static let askTool = "Bash(agco demander:*)"

    /// Début d'un sujet, sur une ligne : le nom d'une session se lit dans un titre d'onglet.
    public static func shortSubject(_ subject: String, max: Int = 60) -> String {
        let line = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > max else { return line }
        let cut = line.prefix(max)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return (words.count >= max / 2 ? words : cut) + "…"
    }

    /// Écrit la consigne dans un fichier privé, que la commande de lancement lit. Rend son chemin.
    public static func writePrompt(_ text: String, roomID: String, in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
        let f = dir.appendingPathComponent("agco-salle-\(roomID).txt")
        guard FileManager.default.createFile(atPath: f.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AgtError.refused("consigne de la salle : impossible d'écrire \(f.path)")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        return f.path
    }

    /// Commande qui lance l'animatrice. La consigne n'y voyage pas : elle est lue dans `promptFile`. Une commande
    /// tapée dans un onglet qui s'ouvre arrive avant que le shell ne lise son entrée, et le terminal coupe alors
    /// toute ligne à 1024 octets, retour à la ligne compris : la commande restait à l'invite, tronquée et jamais
    /// lancée (vu le 26/11 avec un sujet de 480 caractères, présent deux fois dans la ligne).
    public static func launchCommand(_ r: Room, promptFile: String) -> String {
        var allow = r.participants.contains(where: \.answersByCommand) ? " --allowedTools \(shellQuoted(askTool))" : ""
        // Toujours explicite, `default` compris : le profil peut fixer un autre mode par défaut (vu le 23/11 :
        // animatrice en bypass par les réglages, participante en default, message retenu).
        if let mode = animatorMode(r.participants) { allow += " --permission-mode \(shellQuoted(mode))" }
        // `--allowedTools` prend plusieurs valeurs : placé juste avant la consigne, il l'avalerait comme un outil.
        // « -- » : une consigne relue peut commencer par un tiret.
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

    /// Transcript de l'animatrice : `<profil>/projects/<dossier>/<id>.jsonl`, le dossier étant encodé par
    /// Claude Code. On le cherche plutôt que de refaire l'encodage.
    public static func transcript(_ r: Room) -> String? {
        let projects = (r.configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(atPath: projects)) ?? [] {
            let p = (projects as NSString).appendingPathComponent("\(dir)/\(r.animatorSessionID).jsonl")
            if fm.fileExists(atPath: p) { return p }
        }
        return nil
    }

    /// Fil de la salle, dans l'ordre du transcript de l'animatrice.
    public static func thread(_ r: Room) -> [RoomMessage] {
        guard let path = transcript(r), let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return thread(jsonl: raw, room: r)
    }

    public static func thread(jsonl: String, room r: Room) -> [RoomMessage] {
        let byAddress = Dictionary(r.participants.map { ($0.address, $0.name) }, uniquingKeysWith: { a, _ in a })
        var out: [RoomMessage] = []
        var sawPrompt = false
        // `agco demander` en cours : id de l'appel Bash → nom de la participante interrogée.
        var asks: [String: String] = [:]
        for line in jsonl.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = o["type"] as? String else { continue }
            let ts = o["timestamp"] as? String
            // Message reçu pendant que l'animatrice travaillait : remis en pièce jointe (`queued_command`), pas en
            // ligne utilisateur (vu le 23/11, salle d06efe28). Les lignes `queue-operation` ne sont que la file.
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
                        out.append(RoomMessage(kind: .consigne, from: "toi", to: nil, text: text, ts: ts))
                    } else if !text.hasPrefix("<") {
                        out.append(RoomMessage(kind: .utilisateur, from: "toi", to: nil, text: text, ts: ts))
                    }
                }
            case "assistant":
                guard let content = msg["content"] as? [[String: Any]] else { continue }
                for c in content {
                    if c["type"] as? String == "tool_use", c["name"] as? String == "SendMessage",
                       let input = c["input"] as? [String: Any], let to = input["to"] as? String,
                       let body = input["message"] as? String, !body.isEmpty {
                        out.append(RoomMessage(kind: .envoi, from: "animatrice", to: byAddress[to] ?? to, text: body, ts: ts))
                    } else if c["type"] as? String == "tool_use", c["name"] as? String == "Bash",
                              let cmd = (c["input"] as? [String: Any])?["command"] as? String,
                              let ask = askCommand(cmd, participants: r.participants) {
                        if let useID = c["id"] as? String { asks[useID] = ask.name }
                        out.append(RoomMessage(kind: .envoi, from: "animatrice", to: ask.name, text: ask.message, ts: ts))
                    } else if c["type"] as? String == "text", let t = c["text"] as? String,
                              !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.append(RoomMessage(kind: .animatrice, from: "animatrice", to: nil, text: t, ts: ts))
                    }
                }
            default: continue
            }
        }
        return out
    }

    /// Résultats d'outils d'une ligne utilisateur : (id de l'appel, texte).
    static func toolResults(_ content: Any?) -> [(String, String)] {
        guard let a = content as? [[String: Any]] else { return [] }
        return a.compactMap { c in
            guard c["type"] as? String == "tool_result", let id = c["tool_use_id"] as? String else { return nil }
            if let s = c["content"] as? String { return (id, s) }
            return (id, texts(c["content"]).joined(separator: "\n"))
        }
    }

    /// Réponse de `agco demander`, sans sa dernière ligne (« — 0,32 $ au tarif API, 5 s »).
    static func askAnswer(_ out: String) -> String {
        var lines = out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        if lines.last?.hasPrefix("— ") == true { lines.removeLast() }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `agco demander <id> '<message>'` adressé à une participante de la salle : (nom, message).
    public static func askCommand(_ cmd: String, participants: [Room.Participant]) -> (name: String, message: String)? {
        let words = shellWords(cmd)
        guard let i = words.firstIndex(of: "demander"), i > 0, words[i - 1].hasSuffix("agco"), words.count > i + 2 else { return nil }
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

    /// Découpage d'une commande shell simple : guillemets simples et doubles, antislash.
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

    /// `<cross-session-message from="uds:…" from-name="…" …>texte</cross-session-message>`, précédé d'une
    /// phrase d'annonce de Claude Code.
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

