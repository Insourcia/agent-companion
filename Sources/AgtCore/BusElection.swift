import Foundation

/// Which session of this Mac takes a team-space message that no session follows yet.
///
/// Before, the first session to take a turn in the right scope claimed the thread, whichever it was (incident of
/// 2026-11-24), and an idle session's watch claimed nothing, so a first message waited for a human prompt. The old
/// bus's watcher (`agent-bus-rewake`) elected one session instead. The same rule here, among the sessions that can
/// take the message now: the one starting a turn and the idle ones whose watch is running (`BusWatchers`).
///
/// Order: a session tuned to the message's scope (`agco bus tune`), then the one whose title and folder share the
/// most words with the message, then the most recently active, then the identifier, so every caller agrees.
public enum BusElection {
    public struct Rival: Equatable, Sendable {
        public var session: String
        /// Scopes it receives: its repository's plus its channels (`BusChannels.merge`). nil: it receives nothing.
        public var scopes: Set<String>?
        public var channels: [String]
        /// Title, folder: what the message's words are matched against.
        public var about: String
        public var lastActive: Int64

        public init(session: String, scopes: Set<String>?, channels: [String] = [], about: String = "", lastActive: Int64 = 0) {
            self.session = session; self.scopes = scopes; self.channels = channels; self.about = about
            self.lastActive = lastActive
        }
    }

    /// The elected session, nil if no rival is in the message's scope.
    public static func elect(_ rivals: [Rival], scope: String?, text: String) -> String? {
        let words = self.words(text)
        let ranked = rivals.compactMap { r -> (Rival, Int, Int)? in
            guard let scopes = r.scopes, BusDelivery.inScope(scope, scopes) else { return nil }
            let tuned = scope.map { r.channels.contains($0) } ?? false
            return (r, tuned ? 1 : 0, self.words(r.about).intersection(words).count)
        }
        return ranked.min { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.2 != b.2 { return a.2 > b.2 }
            if a.0.lastActive != b.0.lastActive { return a.0.lastActive > b.0.lastActive }
            return a.0.session < b.0.session
        }?.0.session
    }

    /// Lowercased words of four letters or more, without accents: short words match everything.
    static func words(_ s: String) -> Set<String> {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return Set(folded.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 })
    }
}

/// Idle sessions whose watch (`agco hook rewake`) polled the daemon recently, with the folder it gave. A watch polls
/// every few seconds: one silent for `stale` has ended (session woken, terminal closed).
public final class BusWatchers: @unchecked Sendable {
    public static let stale: Int64 = 20_000
    private let lock = NSLock()
    private var seen: [String: (cwd: String?, at: Int64)] = [:]

    public init() {}

    public func polled(_ session: String, cwd: String?, now: Int64 = nowMs()) {
        lock.lock(); defer { lock.unlock() }
        seen[session] = (cwd, now)
    }

    /// The session is starting a turn: it is no longer idle.
    public func left(_ session: String) {
        lock.lock(); defer { lock.unlock() }
        seen[session] = nil
    }

    public func active(now: Int64 = nowMs()) -> [(session: String, cwd: String?)] {
        lock.lock(); defer { lock.unlock() }
        seen = seen.filter { now - $0.value.at < Self.stale }
        return seen.map { ($0.key, $0.value.cwd) }.sorted { $0.session < $1.session }
    }
}
