import Foundation

// Linking subagents to the tool call that launched them, and subagent lines written in the
// parent session's transcript (`isSidechain`, old formats). Logic taken from Happy
// (`packages/happy-cli/src/claude/utils/sessionProtocolMapper.ts`, MIT, see THIRD_PARTY_NOTICES.md):
// first `parent_tool_use_id` when the line carries it, then the `parentUuid` chain (a line inherits its
// parent's subagent), and for the root of a chain, the prompt passed to the `Task` / `Agent` call.

/// What a subagent's `.meta.json` says (`agent-<id>.meta.json`, next to its transcript).
struct SubagentMeta: Equatable {
    var type: String?
    var toolUseID: String?
    var description: String?
}

/// Link from a subagent to the call that launched it, to be written to `subagent_links`.
struct SubagentLink: Equatable {
    var subagentID: String
    var toolUseID: String?
    var description: String?
    /// Link read as is (`.meta.json`, `parent_tool_use_id`): it replaces an inferred link.
    var explicit: Bool
}

/// `Task` / `Agent` call seen in the main thread, waiting for the subagent it launches.
struct AgentCall: Equatable {
    var toolUseID: String
    var prompt: String?
    var description: String?
    var type: String?
}

/// State of a pass over a main transcript: which subagent carries each `isSidechain` line.
struct SidechainLinker {
    /// uuid of a subagent line → subagent key (`subagent_id`).
    private(set) var keyByUuid: [String: String] = [:]
    /// Calls launched and not yet linked, in order.
    private(set) var pending: [AgentCall] = []
    /// Calls already seen, by identifier (subagent description and type).
    private(set) var calls: [String: AgentCall] = [:]

    static func normalize(_ prompt: String?) -> String {
        (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func noteCall(_ c: AgentCall) {
        calls[c.toolUseID] = c
        pending.append(c)
    }

    /// Subagent key of an `isSidechain` line, and the link to write when the line opens a new subagent.
    /// `rootPrompt`: prompt text when the line is a user message in a simple chain.
    mutating func resolve(uuid: String, parentUuid: String?, parentToolUseID: String?, rootPrompt: String?) -> (key: String, type: String?, link: SubagentLink?) {
        // 1. Explicit call carried by the line.
        if let explicit = parentToolUseID, !explicit.isEmpty {
            let isNew = !keyByUuid.values.contains(explicit)
            keyByUuid[uuid] = explicit
            consume(explicit)
            let c = calls[explicit]
            return (explicit, c?.type, isNew ? SubagentLink(subagentID: explicit, toolUseID: explicit, description: c?.description, explicit: true) : nil)
        }
        // 2. Inherited from the parent.
        if let p = parentUuid, let k = keyByUuid[p] {
            keyByUuid[uuid] = k
            return (k, calls[k]?.type, nil)
        }
        // 3. Root: the call whose prompt is the line's, otherwise the only pending call.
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
        // Nothing to link it to: a subagent in its own right, named after its first line.
        let key = "sidechain-" + String(uuid.prefix(8))
        keyByUuid[uuid] = key
        return (key, nil, SubagentLink(subagentID: key, toolUseID: nil, description: nil, explicit: false))
    }

    private mutating func consume(_ id: String) {
        if let i = pending.firstIndex(where: { $0.toolUseID == id }) { pending.remove(at: i) }
    }
}

/// Agent identifier announced in the result of an `Agent` call on the parent session's side
/// ("agentId: a16a1be9c76c26ed0 (internal ID…)").
func launchedAgentID(_ resultText: String) -> String? {
    guard let r = resultText.range(of: "agentId: ") else { return nil }
    let id = resultText[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    return id.isEmpty ? nil : String(id)
}
