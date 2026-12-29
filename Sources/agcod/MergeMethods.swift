import AgtCore
import AgtLifecycle
import AgtLLM
import Foundation

/// Session merging (Doublons sheet, `agco merge`), ported from `session-dedup`.
extension Services {
    nonisolated(unsafe) static var merge: SessionMerge!

    static func startMerge(_ d: Daemon) {
        let m = SessionMerge(transfer: transfer)
        m.claudePath = { llm?.setting("llm.claude_path")?.stringValue }
        m.onProgress = { step in d.server.broadcast(AgtEvent(event: "task.progress", data: ["kind": "merge", "step": .string(step)])) }
        merge = m
        let s = d.server

        func sessions(_ p: JSONValue?) throws -> (String, [String]) {
            guard let pv = p?["pivot"]?.stringValue else { throw AgtError.invalid(L("pivot expected")) }
            let pivot = try d.resolveSession(pv)
            let others = try (p?["others"]?.stringArray ?? []).map { try d.resolveSession($0) }.filter { $0 != pivot }
            guard !others.isEmpty else { throw AgtError.invalid(L("at least one other session expected (others)")) }
            return (pivot, others)
        }
        s.register("sessions.merge.plan") { p in
            let (pivot, others) = try sessions(p)
            return try JSONValue.from(try m.plan(pivot: pivot, others: others, pivotProfile: p?["pivot_profile"]?.stringValue,
                                                 name: p?["name"]?.stringValue))
        }
        s.register("sessions.merge") { p in
            let (pivot, others) = try sessions(p)
            var o = SessionMerge.Options()
            o.name = p?["name"]?.stringValue
            o.compact = p?["compact"]?.boolValue ?? true
            o.instructions = p?["instructions"]?.stringValue
            o.pivotProfile = p?["pivot_profile"]?.stringValue
            o.trash = p?["trash"]?.boolValue ?? false
            if o.trash, p?["confirm"]?.boolValue != true { throw AgtError.invalid(L("the trash requires a confirmation (confirm: true)")) }
            let r = try m.run(pivot: pivot, others: others, options: o)
            d.server.notifyChanged(["sessions", "session_copies"])
            return try JSONValue.from(r)
        }
        s.register("sessions.merge.selftest") { p in
            let profile = p?["profile"]?.stringValue ?? "claude-2"
            return try JSONValue.from(try m.selftest(profile: profile, workRoot: d.paths.llmRunsDir))
        }
    }
}
