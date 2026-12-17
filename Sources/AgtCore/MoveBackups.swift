import Foundation

/// Copies of both transcripts taken before a session move merges two diverging copies (`backups/move-<id>-<stamp>`).
/// Each one holds the whole transcript twice, up to a gigabyte for a long session, and nothing pruned them: 9 GB
/// in three weeks on 2026-12-17, on a disk that ran full. They only matter until the merged session has been seen
/// to work, so only recent ones are kept.
public enum MoveBackups {
    /// Age after which a copy goes: a week is enough to notice a bad merge.
    public static let maxAge: TimeInterval = 7 * 86_400
    /// Total size kept; the oldest copies go first beyond it, the most recent one always stays.
    public static let maxBytes: Int64 = 1_000_000_000

    public struct Entry: Equatable, Sendable {
        public var url: URL
        public var session: String
        public var created: Date
        public var bytes: Int64
        public init(url: URL, session: String, created: Date, bytes: Int64) {
            self.url = url; self.session = session; self.created = created; self.bytes = bytes
        }
    }

    /// Copies to delete: older than `maxAge`, older copies of a session that has a newer one, then the oldest
    /// beyond `maxBytes`. The most recent copy is never in the list.
    public static func expired(_ entries: [Entry], now: Date) -> [Entry] {
        let sorted = entries.sorted { $0.created > $1.created }
        var kept: [Entry] = [], out: [Entry] = []
        var sessions = Set<String>(), total: Int64 = 0
        for (i, e) in sorted.enumerated() {
            let first = i == 0
            if !first && (now.timeIntervalSince(e.created) > maxAge || sessions.contains(e.session) || total + e.bytes > maxBytes) {
                out.append(e)
                continue
            }
            kept.append(e); sessions.insert(e.session); total += e.bytes
        }
        return out
    }

    /// Deletes the expired copies in `<supportDir>/backups`. A copy that resists deletion stays; nothing fails.
    public static func prune(supportDir: URL, now: Date = Date()) {
        let fm = FileManager.default
        let dir = supportDir.appendingPathComponent("backups")
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let entries: [Entry] = names.compactMap { name in
            guard name.hasPrefix("move-") else { return nil }
            let url = dir.appendingPathComponent(name)
            // move-<session uuid>-<unix stamp>[-n]
            let parts = name.dropFirst(5).split(separator: "-").map(String.init)
            guard parts.count >= 6, let stamp = Double(parts[5]) else { return nil }
            let session = parts[0..<5].joined(separator: "-")
            let bytes = ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).reduce(Int64(0)) { sum, f in
                sum + (((try? fm.attributesOfItem(atPath: url.appendingPathComponent(f).path))?[.size] as? NSNumber)?.int64Value ?? 0)
            }
            return Entry(url: url, session: session, created: Date(timeIntervalSince1970: stamp), bytes: bytes)
        }
        for e in expired(entries, now: now) {
            do {
                try fm.removeItem(at: e.url)
                AgtLog.shared.info("copie de déplacement supprimée : \(e.url.lastPathComponent)")
            } catch {
                AgtLog.shared.warn("copie de déplacement non supprimée : \(e.url.lastPathComponent) : \(error)")
            }
        }
    }
}
