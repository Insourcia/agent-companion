import Foundation

/// Nettoyage du texte de session avant qu'il quitte la machine ou parte vers un modèle (journal et résumé LLM,
/// carte d'équipe, réponses publiées sur le bus, envoi d'une session) : un seul passage, testé, pour tous.
///
/// 1. Les blocs que l'utilisateur ou Claude Code n'ont pas écrits pour être relus ailleurs sont retirés :
///    `<private>…</private>` (ce que l'utilisateur a marqué privé), `<system-reminder>…</system-reminder>` et
///    `<persisted-output>…</persisted-output>` (contexte injecté par Claude Code), imbriqués compris.
/// 2. Ce qui ressemble à un secret est masqué (`Diagnostic.redact` : chemins ramenés à `~`, e-mails, jetons).
///
/// Le balayage des balises reprend claude-mem (`src/utils/tag-stripping.ts`, Apache-2.0, voir
/// THIRD_PARTY_NOTICES.md) : linéaire, une balise fermante ferme la plus ancienne ouverte du même nom (le retrait
/// est maximal, un ordre de balises tordu ne protège rien), une balise fermante écrite dans les attributs de
/// l'ouvrante n'en est pas une. Écart voulu : une balise ouverte jamais fermée est retirée jusqu'à la fin du texte
/// quand elle commence une ligne (bloc tronqué, `<private>` oublié en fin de prompt) ; citée au fil d'une phrase
/// (« comment marche <private> »), elle reste.
public enum Outbound {
    /// Balises retirées avec leur contenu.
    public static let strippedTags: Set<String> = [
        "private", "system-reminder", "persisted-output", "system_instruction", "system-instruction",
    ]

    /// Texte prêt à partir : balises retirées, secrets masqués.
    public static func clean(_ text: String, home: String = NSHomeDirectory()) -> String {
        Diagnostic.redact(stripTags(text), home: home)
    }

    /// Retire les blocs des balises `strippedTags`. Un texte sans `<` est rendu tel quel.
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

    /// Le texte contient-il une balise à retirer ? (Test rapide avant de décoder une ligne JSON.)
    static func mayContainTag(_ bytes: UnsafeRawBufferPointer) -> Bool {
        for name in strippedTags {
            let needle = Array(("<" + name).utf8)
            if memmem(bytes.baseAddress!, bytes.count, needle, needle.count) != nil { return true }
        }
        return false
    }

    /// Plages `[début, fin)` à retirer, en octets UTF-8 (les balises sont en ASCII : on ne coupe jamais un caractère).
    static func tagRanges(_ b: [UInt8]) -> [(Int, Int)] {
        let n = b.count
        // Premier `>` à partir de chaque position : l'étendue d'une ouvrante se lit en O(1).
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
            // Fermante : `</nom` puis des blancs puis `>`.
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
                // On repart juste après le nom : une balise écrite dans les attributs est lue pour elle-même.
                i = k
                continue
            }
            i += 1
        }
        // Ouvrantes jamais fermées, en début de ligne et bien formées : retirées jusqu'à la fin.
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

    /// Transcript JSONL : les balises sont retirées de chaque chaîne des lignes qui en contiennent ; les autres
    /// lignes passent à l'octet près. Une ligne illisible reste telle quelle.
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
