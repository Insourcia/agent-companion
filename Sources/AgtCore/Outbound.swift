import Foundation

/// Cleanup of session text before it leaves the machine or goes to a model (LLM log and summary,
/// team card, replies published on the bus, sending a session): a single, tested pass for all of them.
///
/// 1. Blocks the user or Claude Code did not write to be read elsewhere are removed:
///    `<private>…</private>` (what the user marked private), `<system-reminder>…</system-reminder>` and
///    `<persisted-output>…</persisted-output>` (context injected by Claude Code), nested ones included.
/// 2. Anything that looks like a secret is masked (`Diagnostic.redact`: paths reduced to `~`, e-mails, tokens).
///
/// The tag scan follows claude-mem (`src/utils/tag-stripping.ts`, Apache-2.0, see
/// THIRD_PARTY_NOTICES.md): linear, a closing tag closes the oldest open tag of the same name (removal
/// is maximal, a twisted tag order protects nothing), a closing tag written inside the attributes of the
/// opening tag is not one. Deliberate difference: an opening tag never closed is removed up to the end of the text
/// when it starts a line (truncated block, `<private>` forgotten at the end of a prompt); mentioned within a sentence
/// (« comment marche <private> »), it stays.
public enum Outbound {
    /// Tags removed along with their content.
    public static let strippedTags: Set<String> = [
        "private", "system-reminder", "persisted-output", "system_instruction", "system-instruction",
    ]

    /// Text ready to go out: tags removed, secrets masked.
    public static func clean(_ text: String, home: String = NSHomeDirectory()) -> String {
        Diagnostic.redact(stripTags(text), home: home)
    }

    /// Removes the blocks of the `strippedTags` tags. A text without `<` is returned as is.
    public static func stripTags(_ text: String) -> String {
        var utf8 = text.utf8
        guard utf8.contains(0x3C) else { return text }
        let bytes = Array(utf8)
        let ranges = tagRanges(bytes)
        guard !ranges.isEmpty else { return text }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var cursor = 0
        for (start, end) in ranges.sorted(by: { $0.0 < $1.0 }) {
            if start > cursor { out.append(contentsOf: bytes[cursor..<start]) }
            if end > cursor { cursor = end }
        }
        if cursor < bytes.count { out.append(contentsOf: bytes[cursor...]) }
        utf8 = String(decoding: out, as: UTF8.self).utf8
        return String(utf8)
    }

    /// Does the text contain a tag to remove? (Quick test before decoding a JSON line.)
    static func mayContainTag(_ bytes: UnsafeRawBufferPointer) -> Bool {
        for name in strippedTags {
            let needle = Array(("<" + name).utf8)
            if memmem(bytes.baseAddress!, bytes.count, needle, needle.count) != nil { return true }
        }
        return false
    }

    /// `[start, end)` ranges to remove, in UTF-8 bytes (tags are ASCII: a character is never cut).
    static func tagRanges(_ b: [UInt8]) -> [(Int, Int)] {
        let n = b.count
        // First `>` from each position: the extent of an opening tag is read in O(1).
        var nextGt = [Int](repeating: n, count: n + 1)
        var j = n - 1
        while j >= 0 { nextGt[j] = b[j] == 0x3E ? j : nextGt[j + 1]; j -= 1 }

        func isNameStart(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }
        func isNameChar(_ c: UInt8) -> Bool { isNameStart(c) || (c >= 0x30 && c <= 0x39) || c == 0x2D }
        func name(at i: Int) -> (String, Int)? {
            guard i < n, isNameStart(b[i]) else { return nil }
            var k = i + 1
            while k < n, isNameChar(b[k]) { k += 1 }
            return (String(decoding: b[i..<k], as: UTF8.self), k)
        }

        struct Open { var start: Int; var attrEnd: Int }
        var opens: [String: (items: [Open], head: Int)] = [:]
        var removed: [(Int, Int)] = []
        var i = 0
        while i < n {
            guard b[i] == 0x3C else { i += 1; continue }
            // Closing tag: `</nom`, then whitespace, then `>`.
            if i + 1 < n, b[i + 1] == 0x2F, let (nm, k0) = name(at: i + 2) {
                var k = k0
                while k < n, b[k] == 0x20 || b[k] == 0x09 || b[k] == 0x0A || b[k] == 0x0D { k += 1 }
                if k < n, b[k] == 0x3E {
                    if var e = opens[nm], e.head < e.items.count, i >= e.items[e.head].attrEnd {
                        removed.append((e.items[e.head].start, k + 1))
                        e.head += 1
                        opens[nm] = e
                    }
                    i = k + 1
                    continue
                }
            }
            if let (nm, k) = name(at: i + 1), strippedTags.contains(nm) {
                let item = Open(start: i, attrEnd: nextGt[k])
                opens[nm, default: ([], 0)].items.append(item)
                // Resume right after the name: a tag written inside the attributes is read on its own.
                i = k
                continue
            }
            i += 1
        }
        // Opening tags never closed, at the start of a line and well formed: removed up to the end.
        for (_, e) in opens where e.head < e.items.count {
            for o in e.items[e.head...] where o.attrEnd < n && startsLine(b, o.start) {
                removed.append((o.start, n))
            }
        }
        return removed
    }

    static func startsLine(_ b: [UInt8], _ i: Int) -> Bool {
        var k = i - 1
        while k >= 0, b[k] == 0x20 || b[k] == 0x09 { k -= 1 }
        return k < 0 || b[k] == 0x0A
    }

    /// JSONL transcript: tags are removed from each string of the lines that contain some; other
    /// lines pass through byte for byte. An unreadable line stays as is.
    public static func stripTagsJSONL(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        var changed = false
        data.withUnsafeBytes { (all: UnsafeRawBufferPointer) in
            var start = 0
            let n = all.count
            while start <= n {
                var end = start
                while end < n, all[end] != 0x0A { end += 1 }
                let line = UnsafeRawBufferPointer(rebasing: all[start..<end])
                if line.count > 0, mayContainTag(line), let cleaned = stripTagsJSONLine(Data(line)) {
                    out.append(cleaned)
                    changed = true
                } else {
                    out.append(contentsOf: line)
                }
                if end < n { out.append(0x0A) }
                start = end + 1
            }
        }
        return changed ? out : data
    }

    static func stripTagsJSONLine(_ line: Data) -> Data? {
        guard let o = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else { return nil }
        var touched = false
        func walk(_ v: Any) -> Any {
            switch v {
            case let s as String:
                let r = stripTags(s)
                if r != s { touched = true }
                return r
            case let a as [Any]: return a.map(walk)
            case let d as [String: Any]: return d.mapValues(walk)
            default: return v
            }
        }
        let w = walk(o)
        guard touched else { return nil }
        return try? JSONSerialization.data(withJSONObject: w, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    }
}
