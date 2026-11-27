import Foundation

// Décodage typé et tolérant d'une ligne de transcript Claude Code (spec §4.2, leçons du benchmark) :
// chaque champ est lu avec `try?`, un champ absent ou d'un type inattendu ne fait pas tomber la ligne.

struct Skip: Decodable { init(from decoder: Decoder) throws {} }

func decodeTolerantArray<T: Decodable>(_ dec: Decoder, _ t: T.Type) throws -> [T] {
    var u = try dec.unkeyedContainer()
    var out: [T] = []
    while !u.isAtEnd {
        if let v = try? u.decode(T.self) { out.append(v) } else { _ = try u.decode(Skip.self) }
    }
    return out
}

/// Élément d'une liste `TodoWrite` (`input.todos[]`).
struct TodoItem: Decodable {
    var content, status, activeForm: String?
    enum K: String, CodingKey { case content, status, activeForm }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        content = try? c.decodeIfPresent(String.self, forKey: .content)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        activeForm = try? c.decodeIfPresent(String.self, forKey: .activeForm)
    }
}

/// Entrée d'outil : seuls quelques champs servent au résumé, aux fichiers touchés et à la liste de tâches.
struct ToolInput: Decodable {
    var command, file_path, notebook_path, path, pattern, url, query, description, prompt, skill, subagent_type: String?
    /// `TaskCreate` / `TaskUpdate`.
    var subject, activeForm, taskId, status: String?
    /// `TodoWrite` : la liste entière à chaque appel.
    var todos: [TodoItem]?
    enum K: String, CodingKey {
        case command, file_path, notebook_path, path, pattern, url, query, description, prompt, skill, subagent_type
        case subject, activeForm, taskId, status, todos
    }
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: K.self) else { return }
        command = try? c.decodeIfPresent(String.self, forKey: .command)
        file_path = try? c.decodeIfPresent(String.self, forKey: .file_path)
        notebook_path = try? c.decodeIfPresent(String.self, forKey: .notebook_path)
        path = try? c.decodeIfPresent(String.self, forKey: .path)
        pattern = try? c.decodeIfPresent(String.self, forKey: .pattern)
        url = try? c.decodeIfPresent(String.self, forKey: .url)
        query = try? c.decodeIfPresent(String.self, forKey: .query)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        prompt = try? c.decodeIfPresent(String.self, forKey: .prompt)
        skill = try? c.decodeIfPresent(String.self, forKey: .skill)
        subagent_type = try? c.decodeIfPresent(String.self, forKey: .subagent_type)
        // Champs des outils de tâches, lus seulement s'ils sont là : la plupart des appels n'en ont aucun.
        if c.contains(.subject) { subject = try? c.decodeIfPresent(String.self, forKey: .subject) }
        if c.contains(.activeForm) { activeForm = try? c.decodeIfPresent(String.self, forKey: .activeForm) }
        if c.contains(.status) { status = try? c.decodeIfPresent(String.self, forKey: .status) }
        if c.contains(.taskId) {
            // Identifiant écrit en chaîne (« 3 ») ou, parfois, en nombre.
            taskId = (try? c.decodeIfPresent(String.self, forKey: .taskId)) ?? (try? c.decodeIfPresent(Int.self, forKey: .taskId)).map(String.init)
        }
        if c.contains(.todos) { todos = try? decodeTolerantArray(c.superDecoder(forKey: .todos), TodoItem.self) }
    }
}

struct InnerBlock: Decodable {
    var type: String?
    var text: String?
    enum K: String, CodingKey { case type, text }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        text = try? c.decodeIfPresent(String.self, forKey: .text)
    }
}

enum TRContent: Decodable {
    case string(String), blocks([InnerBlock]), other
    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) { self = .string(s); return }
        if let a = try? decodeTolerantArray(decoder, InnerBlock.self) { self = .blocks(a); return }
        self = .other
    }
    var text: String {
        switch self {
        case .string(let s): return s
        case .blocks(let b): return b.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
        case .other: return ""
        }
    }
}

struct Block: Decodable {
    var type: String?
    var text: String?
    var id: String?
    var name: String?
    var input: ToolInput?
    var tool_use_id: String?
    var content: TRContent?
    var is_error: Bool?
    enum K: String, CodingKey { case type, text, id, name, input, tool_use_id, content, is_error }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        switch type {
        case "text":
            text = try? c.decodeIfPresent(String.self, forKey: .text)
        case "tool_use":
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            input = try? c.decodeIfPresent(ToolInput.self, forKey: .input)
        case "tool_result":
            tool_use_id = try? c.decodeIfPresent(String.self, forKey: .tool_use_id)
            content = try? c.decodeIfPresent(TRContent.self, forKey: .content)
            is_error = try? c.decodeIfPresent(Bool.self, forKey: .is_error)
        default: break
        }
    }
}

enum Content: Decodable {
    case string(String), blocks([Block]), other
    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) { self = .string(s); return }
        if let a = try? decodeTolerantArray(decoder, Block.self) { self = .blocks(a); return }
        self = .other
    }
}

struct Usage: Decodable {
    var input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens: Int64?
    /// Part des écritures de cache faites pour une heure (2× l'entrée, contre 1,25× pour cinq minutes).
    var cache_write_1h: Int64?
    /// Part de réflexion de la sortie (`output_tokens_details.thinking_tokens`), comptée dans `output_tokens`.
    var thinking_tokens: Int64?
    struct CacheCreation: Decodable {
        var ephemeral_1h_input_tokens: Int64?
        enum K: String, CodingKey { case ephemeral_1h_input_tokens }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            ephemeral_1h_input_tokens = try? c.decodeIfPresent(Int64.self, forKey: .ephemeral_1h_input_tokens)
        }
    }
    struct OutputDetails: Decodable {
        var thinking_tokens: Int64?
        enum K: String, CodingKey { case thinking_tokens }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            thinking_tokens = try? c.decodeIfPresent(Int64.self, forKey: .thinking_tokens)
        }
    }
    enum K: String, CodingKey { case input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens, cache_creation, output_tokens_details }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        input_tokens = try? c.decodeIfPresent(Int64.self, forKey: .input_tokens)
        output_tokens = try? c.decodeIfPresent(Int64.self, forKey: .output_tokens)
        cache_creation_input_tokens = try? c.decodeIfPresent(Int64.self, forKey: .cache_creation_input_tokens)
        cache_read_input_tokens = try? c.decodeIfPresent(Int64.self, forKey: .cache_read_input_tokens)
        cache_write_1h = (try? c.decodeIfPresent(CacheCreation.self, forKey: .cache_creation))?.ephemeral_1h_input_tokens
        thinking_tokens = (try? c.decodeIfPresent(OutputDetails.self, forKey: .output_tokens_details))?.thinking_tokens
    }
    var totalIn: Int64 { (input_tokens ?? 0) + (cache_creation_input_tokens ?? 0) + (cache_read_input_tokens ?? 0) }
}

struct Msg: Decodable {
    var id: String?
    var role: String?
    var model: String?
    var content: Content?
    var usage: Usage?
    enum K: String, CodingKey { case id, role, model, content, usage }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        role = try? c.decodeIfPresent(String.self, forKey: .role)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        content = try? c.decodeIfPresent(Content.self, forKey: .content)
        usage = try? c.decodeIfPresent(Usage.self, forKey: .usage)
    }
}

struct ModelUsage: Decodable {
    var inputTokens, outputTokens, cacheReadInputTokens, cacheCreationInputTokens: Int64?
    var costUSD: Double?
}

/// Une ligne de transcript, décodée seulement dans ce qui sert.
struct Event: Decodable {
    var type: String?
    var subtype: String?
    var uuid: String?
    var parentUuid: String?
    var sessionId: String?
    var timestamp: String?
    var cwd: String?
    var gitBranch: String?
    var version: String?
    var agentId: String?
    var isMeta: Bool?
    var isCompactSummary: Bool?
    /// Effort du tour (`perTurnEffort`, sinon `effort`), sur les réponses d'un Claude Code récent.
    var effort: String?
    /// Ligne d'un sous-agent écrite dans le transcript de la session mère (anciens formats).
    var isSidechain: Bool?
    /// Appel d'outil (`Task`, `Agent`) qui a lancé le sous-agent, quand la ligne le porte (formats du SDK).
    var parentToolUseId: String?
    var message: Msg?
    var content: String?          // system
    var aiTitle: String?
    var customTitle: String?
    var totalCostUSD: Double?
    var modelUsage: [String: ModelUsage]?
    /// `summary` (anciens formats) : titre de la conversation qui finit sur `leafUuid`.
    var summary: String?
    var leafUuid: String?
    /// `continued-in` : la session a été reprise dans une autre, qui recopie son historique.
    var continuedInSessionId: String?

    enum K: String, CodingKey {
        case type, subtype, uuid, parentUuid, sessionId, timestamp, cwd, gitBranch, version, agentId, isMeta
        case isCompactSummary, message, content, aiTitle, customTitle, totalCostUSD, modelUsage, perTurnEffort, effort
        case isSidechain, parent_tool_use_id, parentToolUseId, summary, leafUuid, continuedInSessionId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        sessionId = try? c.decodeIfPresent(String.self, forKey: .sessionId)
        switch type {
        case "user", "assistant", "system":
            uuid = try? c.decodeIfPresent(String.self, forKey: .uuid)
            parentUuid = try? c.decodeIfPresent(String.self, forKey: .parentUuid)
            timestamp = try? c.decodeIfPresent(String.self, forKey: .timestamp)
            cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
            gitBranch = try? c.decodeIfPresent(String.self, forKey: .gitBranch)
            version = try? c.decodeIfPresent(String.self, forKey: .version)
            agentId = try? c.decodeIfPresent(String.self, forKey: .agentId)
            isMeta = try? c.decodeIfPresent(Bool.self, forKey: .isMeta)
            isSidechain = try? c.decodeIfPresent(Bool.self, forKey: .isSidechain)
            if c.contains(.parent_tool_use_id) { parentToolUseId = try? c.decodeIfPresent(String.self, forKey: .parent_tool_use_id) }
            else if c.contains(.parentToolUseId) { parentToolUseId = try? c.decodeIfPresent(String.self, forKey: .parentToolUseId) }
            if type == "system" {
                subtype = try? c.decodeIfPresent(String.self, forKey: .subtype)
                content = try? c.decodeIfPresent(String.self, forKey: .content)
            } else {
                isCompactSummary = try? c.decodeIfPresent(Bool.self, forKey: .isCompactSummary)
                message = try? c.decodeIfPresent(Msg.self, forKey: .message)
                if type == "assistant" {
                    effort = (try? c.decodeIfPresent(String.self, forKey: .perTurnEffort)) ?? (try? c.decodeIfPresent(String.self, forKey: .effort))
                }
            }
        case "ai-title":
            aiTitle = try? c.decodeIfPresent(String.self, forKey: .aiTitle)
        case "custom-title":
            customTitle = try? c.decodeIfPresent(String.self, forKey: .customTitle)
        case "cost-state":
            totalCostUSD = try? c.decodeIfPresent(Double.self, forKey: .totalCostUSD)
            modelUsage = try? c.decodeIfPresent([String: ModelUsage].self, forKey: .modelUsage)
        case "summary":
            summary = try? c.decodeIfPresent(String.self, forKey: .summary)
            leafUuid = try? c.decodeIfPresent(String.self, forKey: .leafUuid)
        case "continued-in":
            continuedInSessionId = try? c.decodeIfPresent(String.self, forKey: .continuedInSessionId)
        default:
            break
        }
    }
}

/// Types de ligne connus : traités ou volontairement ignorés. Un type hors de cette liste est compté
/// dans « types ignorés » pour repérer un changement de format (spec §4.2).
let knownEventTypes: Set<String> = [
    "user", "assistant", "system", "ai-title", "custom-title", "cost-state", "summary",
    "attachment", "api-request", "api-request-blob", "api-request-shape", "last-prompt", "mode", "atis-latch",
    "permission-mode", "queue-operation", "pr-link", "agent-name", "session-owner", "bridge-session",
    "file-history-snapshot", "file-history-delta", "frame-link", "history-suppression", "tools-used",
    "started", "result", "fork-context-ref", "continued-in", "launched",
]

let iso8601: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
let iso8601NoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

/// Analyse rapide d'un horodatage ISO 8601 (« 2026-11-16T15:33:22.689Z ») en millisecondes UTC.
func parseTimestamp(_ s: String?) -> Int64? {
    guard let s else { return nil }
    var u = Array(s.utf8)
    // Chemin rapide : AAAA-MM-JJTHH:MM:SS(.mmm)Z
    if u.count >= 20, u[4] == 0x2D, u[7] == 0x2D, u[10] == 0x54, u[13] == 0x3A, u[16] == 0x3A, u.last == 0x5A {
        func n(_ a: Int, _ b: Int) -> Int? {
            var v = 0
            for i in a..<b { let d = Int(u[i]) - 48; if d < 0 || d > 9 { return nil }; v = v * 10 + d }
            return v
        }
        if let y = n(0, 4), let mo = n(5, 7), let d = n(8, 10), let h = n(11, 13), let mi = n(14, 16), let se = n(17, 19) {
            var ms = 0
            if u[19] == 0x2E {
                var digits = 0
                var i = 20
                while i < u.count - 1, digits < 3 { let dd = Int(u[i]) - 48; if dd < 0 || dd > 9 { break }; ms = ms * 10 + dd; digits += 1; i += 1 }
                while digits < 3 { ms *= 10; digits += 1 }
            }
            let days = daysFromCivil(y, mo, d)
            return (Int64(days) * 86400 + Int64(h * 3600 + mi * 60 + se)) * 1000 + Int64(ms)
        }
    }
    u.removeAll()
    if let d = iso8601.date(from: s) ?? iso8601NoFrac.date(from: s) { return Int64(d.timeIntervalSince1970 * 1000) }
    return nil
}

/// Jours depuis 1970-01-01 (algorithme de H. Hinnant).
func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
    let y = m <= 2 ? y0 - 1 : y0
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

func truncateUTF8(_ s: String, _ max: Int) -> String {
    let u = s.utf8
    if u.count <= max { return s }
    var end = u.index(u.startIndex, offsetBy: max)
    while end > u.startIndex, (u[end] & 0xC0) == 0x80 { end = u.index(before: end) }
    return String(s[..<end]) + "…"
}

func fnv1aHex(_ p: UnsafeRawBufferPointer) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in p { h ^= UInt64(b); h = h &* 0x100000001b3 }
    return String(h, radix: 16)
}
