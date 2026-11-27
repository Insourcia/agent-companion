import Foundation

// Rattachement des sous-agents à l'appel d'outil qui les a lancés, et des lignes de sous-agent écrites dans le
// transcript de la session mère (`isSidechain`, anciens formats). Logique reprise de Happy
// (`packages/happy-cli/src/claude/utils/sessionProtocolMapper.ts`, MIT, voir THIRD_PARTY_NOTICES.md) :
// d'abord `parent_tool_use_id` quand la ligne le porte, puis la chaîne des `parentUuid` (une ligne hérite du
// sous-agent de son parent), et pour la racine d'une chaîne, le prompt passé à l'appel `Task` / `Agent`.

/// Ce que dit le `.meta.json` d'un sous-agent (`agent-<id>.meta.json`, à côté de son transcript).
struct SubagentMeta: Equatable {
    var type: String?
    var toolUseID: String?
    var description: String?
}

/// Lien d'un sous-agent vers l'appel qui l'a lancé, à écrire dans `subagent_links`.
struct SubagentLink: Equatable {
    var subagentID: String
    var toolUseID: String?
    var description: String?
    /// Lien lu tel quel (`.meta.json`, `parent_tool_use_id`) : il remplace un lien déduit.
    var explicit: Bool
}

/// Appel `Task` / `Agent` vu dans le fil principal, en attente du sous-agent qu'il lance.
struct AgentCall: Equatable {
    var toolUseID: String
    var prompt: String?
    var description: String?
    var type: String?
}

/// État d'un passage sur un transcript principal : quel sous-agent porte chaque ligne `isSidechain`.
struct SidechainLinker {
    /// uuid d'une ligne de sous-agent → clé du sous-agent (`subagent_id`).
    private(set) var keyByUuid: [String: String] = [:]
    /// Appels lancés et pas encore rattachés, dans l'ordre.
    private(set) var pending: [AgentCall] = []
    /// Appels déjà vus, par identifiant (description et type du sous-agent).
    private(set) var calls: [String: AgentCall] = [:]

    static func normalize(_ prompt: String?) -> String {
        (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func noteCall(_ c: AgentCall) {
        calls[c.toolUseID] = c
        pending.append(c)
    }

    /// Clé du sous-agent d'une ligne `isSidechain`, et le lien à écrire quand la ligne ouvre un nouveau sous-agent.
    /// `rootPrompt` : texte du prompt quand la ligne est un message utilisateur en chaîne simple.
    mutating func resolve(uuid: String, parentUuid: String?, parentToolUseID: String?, rootPrompt: String?) -> (key: String, type: String?, link: SubagentLink?) {
        // 1. Appel explicite porté par la ligne.
        if let explicit = parentToolUseID, !explicit.isEmpty {
            let isNew = !keyByUuid.values.contains(explicit)
            keyByUuid[uuid] = explicit
            consume(explicit)
            let c = calls[explicit]
            return (explicit, c?.type, isNew ? SubagentLink(subagentID: explicit, toolUseID: explicit, description: c?.description, explicit: true) : nil)
        }
        // 2. Héritage du parent.
        if let p = parentUuid, let k = keyByUuid[p] {
            keyByUuid[uuid] = k
            return (k, calls[k]?.type, nil)
        }
        // 3. Racine : l'appel dont le prompt est celui de la ligne, sinon le seul appel en attente.
        let prompt = Self.normalize(rootPrompt)
        var match: AgentCall?
        if !prompt.isEmpty, let i = pending.firstIndex(where: { Self.normalize($0.prompt) == prompt }) {
            match = pending.remove(at: i)
        } else if parentUuid == nil, pending.count == 1 {
            match = pending.removeFirst()
        }
        if let m = match {
            keyByUuid[uuid] = m.toolUseID
            return (m.toolUseID, m.type, SubagentLink(subagentID: m.toolUseID, toolUseID: m.toolUseID, description: m.description, explicit: false))
        }
        // Rien à quoi le rattacher : un sous-agent à part entière, nommé d'après sa première ligne.
        let key = "sidechain-" + String(uuid.prefix(8))
        keyByUuid[uuid] = key
        return (key, nil, SubagentLink(subagentID: key, toolUseID: nil, description: nil, explicit: false))
    }

    private mutating func consume(_ id: String) {
        if let i = pending.firstIndex(where: { $0.toolUseID == id }) { pending.remove(at: i) }
    }
}

/// Identifiant d'agent annoncé dans le résultat d'un appel `Agent` côté session mère
/// (« agentId: a16a1be9c76c26ed0 (internal ID…) »).
func launchedAgentID(_ resultText: String) -> String? {
    guard let r = resultText.range(of: "agentId: ") else { return nil }
    let id = resultText[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    return id.isEmpty ? nil : String(id)
}
