import AgtCore
import Foundation

/// Joins two copies of one session that each went on from the same point. Claude Code resumes a single branch, the one
/// of the last message: appending the lines of the other copy would keep its messages in the file, but out of the
/// conversation. Here the older part comes first and the newer one is attached to its last message.
///
/// Usual case: the agent moved its own session from a command. One copy then holds the real result and the end of the
/// turn, the other one starts with a stand-in ("Tool call interrupted…", "No response requested."). A tool call can
/// only have one answer in the conversation: the stand-in stays in the file, on a side branch.
struct CopyJoin {
    struct Joined {
        var lines: [Data]
        /// User and assistant messages kept in the file but absent from the conversation the agent will read.
        var unseen: Int
    }

    private struct Entry {
        var raw: Data
        var uuid: String?
        var parent: String?
        var type = ""
        var ts = ""
        var sidechain = false
        var boundary = false
        var synthetic = false
        var toolUses: [String] = []
        var toolResults: [String] = []
        var isTurn: Bool { uuid != nil && !sidechain && (type == "user" || type == "assistant") }

        init(_ raw: Data) {
            self.raw = raw
            guard let o = CopyJoin.object(raw) else { return }
            uuid = (o["uuid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            type = o["type"] as? String ?? ""
            ts = o["timestamp"] as? String ?? ""
            sidechain = o["isSidechain"] as? Bool ?? false
            boundary = o["subtype"] as? String == "compact_boundary"
            // A compaction starts a new chain: what came before is only named by `logicalParentUuid`.
            parent = o["parentUuid"] as? String ?? (boundary ? o["logicalParentUuid"] as? String : nil)
            guard let m = o["message"] as? [String: Any] else { return }
            synthetic = m["model"] as? String == "<synthetic>"
            for c in m["content"] as? [[String: Any]] ?? [] {
                if c["type"] as? String == "tool_use", let id = c["id"] as? String { toolUses.append(id) }
                if c["type"] as? String == "tool_result", let id = c["tool_use_id"] as? String { toolResults.append(id) }
            }
        }
    }

    /// What one copy holds after the common start.
    private struct Side {
        var entries: [Entry]
        /// The conversation of this copy alone, from the fork to its last message (positions in `entries`).
        var trunk: [Int] = []
        /// Position in `trunk` of the first message that can follow any other one: a prompt or a compaction, with no
        /// tool result after it that answers a call made before it.
        var body: Int?
        /// Does the part before `body` hold a real answer, or only the stand-ins written when resuming?
        var headIsReal = false

        init(_ lines: ArraySlice<Data>) { entries = lines.map(Entry.init) }

        var uuids: Set<String> { Set(entries.compactMap(\.uuid)) }
        var last: String { trunk.last.map { entries[$0].ts } ?? "" }
        var holdsSomething: Bool { body != nil || headIsReal }
        func turns(_ positions: ArraySlice<Int>) -> Int { positions.filter { entries[$0].isTurn }.count }

        mutating func follow(excluding other: Set<String>) {
            var index: [String: Int] = [:]
            for (i, e) in entries.enumerated() { if let u = e.uuid, !other.contains(u) { index[u] = i } }
            var next = entries.last(where: \.isTurn)?.uuid
            var seen = Set<Int>()
            while let u = next, let i = index[u], seen.insert(i).inserted {
                trunk.append(i)
                next = entries[i].parent
            }
            trunk.reverse()
            split()
        }

        private mutating func split() {
            var called: [String: Int] = [:], blocked = [Bool](repeating: false, count: trunk.count)
            for (p, i) in trunk.enumerated() {
                for id in entries[i].toolUses { called[id] = p }
                for id in entries[i].toolResults { for q in ((called[id] ?? -1) + 1)...p { blocked[q] = true } }
            }
            body = trunk.indices.first { !blocked[$0] && (entries[trunk[$0]].type == "user" || entries[trunk[$0]].boundary) }
            headIsReal = trunk[..<(body ?? trunk.count)].contains { entries[$0].type == "assistant" && !entries[$0].synthetic }
        }

        /// Last message before position `end` that another one can follow: a tool call left without a result cannot.
        func anchor(before end: Int) -> String? {
            let answered = Set(entries.flatMap(\.toolResults))
            return trunk[..<end].last { i in entries[i].toolUses.allSatisfy(answered.contains) }.flatMap { entries[$0].uuid }
        }
    }

    /// `a` and `b` share their first `common` lines, and neither one is the start of the other.
    static func join(_ a: [Data], _ b: [Data], common: Int) throws -> Joined {
        var first = Side(a[common...]), second = Side(b[common...])
        let ua = first.uuids, ub = second.uuids
        first.follow(excluding: ub)
        second.follow(excluding: ua)
        // The newest part goes last: it is the one the user left.
        if first.last > second.last || (first.last == second.last && a.count < b.count) { swap(&first, &second) }
        // Nothing to attach on that side: the other one ends the conversation.
        if second.body == nil && (first.body != nil || (first.headIsReal && !second.headIsReal)) { swap(&first, &second) }

        var firstCut: Int?, unseen = 0
        if let sb = second.body, first.holdsSomething, let end = first.anchor(before: first.trunk.count) {
            if let fb = first.body, !first.headIsReal, second.headIsReal, let middle = second.anchor(before: sb) {
                // The end of the common turn is in the newer copy: it comes first, then each copy's own messages.
                try relink(&first.entries[first.trunk[fb]], to: middle, common: a[..<common])
                firstCut = first.trunk[fb]
            } else if second.headIsReal {
                // Both copies finished the same turn: only one of the two answers can stay.
                unseen += second.turns(second.trunk[..<sb])
            }
            try relink(&second.entries[second.trunk[sb]], to: end, common: a[..<common])
            // Compacted since the fork: the summary knows nothing of the other copy.
            if second.trunk[sb...].contains(where: { second.entries[$0].boundary }) { unseen += first.turns(first.trunk[...]) }
        } else if first.holdsSomething {
            unseen += first.turns(first.trunk[...])
        }

        // Metadata lines have no identifier. Up to the last message found in both copies they are the same ones;
        // after it they are kept, since the last value wins (title, mode, cost).
        let known = first.uuids, sameRaw = Set(first.entries.lazy.filter { $0.uuid == nil }.map(\.raw))
        let lastShared = second.entries.lastIndex { $0.uuid.map(known.contains) ?? false } ?? -1
        let kept = second.entries.indices.filter { i in
            let e = second.entries[i]
            return e.uuid.map { !known.contains($0) } ?? (i > lastShared || !sameRaw.contains(e.raw))
        }
        // Claude Code reads from the last compaction of the file, whatever the links: the lines follow the conversation.
        let cut = firstCut ?? first.entries.count
        let secondCut = firstCut == nil ? 0 : second.trunk[second.body!]
        var lines = Array(a[..<common])
        lines += first.entries[..<cut].map(\.raw)
        lines += kept.filter { $0 < secondCut }.map { second.entries[$0].raw }
        lines += first.entries[cut...].map(\.raw)
        lines += kept.filter { $0 >= secondCut }.map { second.entries[$0].raw }
        return Joined(lines: lines, unseen: unseen)
    }

    static func object(_ raw: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: raw) as? [String: Any] }

    /// Changes the parent of a line, and nothing else in it.
    private static func relink(_ e: inout Entry, to parent: String, common: ArraySlice<Data>) throws {
        // The same message further up would close the chain on itself.
        let mark = Data("\"uuid\":\"\(e.uuid ?? "")\"".utf8)
        guard var want = object(e.raw), !common.contains(where: { $0.contains(bytes: mark) }) else {
            throw AgtError.refused(L("the two copies of this session cannot be joined: unexpected transcript format"))
        }
        let key = e.boundary ? "logicalParentUuid" : "parentUuid"
        let old = (want[key] as? String).map { "\"\($0)\"" } ?? "null"
        want[key] = parent
        e.parent = parent
        if let r = e.raw.range(of: Data("\"\(key)\":\(old)".utf8)) {
            var raw = Data(e.raw[..<r.lowerBound])
            raw.append(Data("\"\(key)\":\"\(parent)\"".utf8))
            raw.append(e.raw[r.upperBound...])
            if let got = object(raw), NSDictionary(dictionary: got).isEqual(to: want) { e.raw = raw; return }
        }
        e.raw = try JSONSerialization.data(withJSONObject: want, options: [.withoutEscapingSlashes])
    }
}

extension Data {
    func contains(bytes needle: Data) -> Bool {
        withUnsafeBytes { h in
            needle.withUnsafeBytes { n in
                guard let hb = h.baseAddress, let nb = n.baseAddress else { return false }
                return memmem(hb, h.count, nb, n.count) != nil
            }
        }
    }
}
