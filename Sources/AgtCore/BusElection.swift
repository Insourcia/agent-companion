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
        /// Session with no live process, tuned to a channel: it holds that topic while it sleeps. Elected, it gets the
        /// message in its queue (read when it is resumed) rather than having another session take its topic over.
        public var asleep: Bool
        /// Channels whose topic waits for the user's decision, with what it waits for (`agco bus topic --waiting`).
        public var waiting: [String: String]
        /// Live session tuned to a channel, busy with a turn (its watch is not running): it holds its topic too, and
        /// takes the message on its next turn or through its watch. Like an asleep one, it only competes on a channel.
        public var busy: Bool

        public init(session: String, scopes: Set<String>?, channels: [String] = [], about: String = "", lastActive: Int64 = 0,
                    asleep: Bool = false, waiting: [String: String] = [:], busy: Bool = false) {
            self.session = session; self.scopes = scopes; self.channels = channels; self.about = about
            self.lastActive = lastActive; self.asleep = asleep; self.waiting = waiting; self.busy = busy
        }
    }

    /// Why a session was elected, written in the delivered message so that it knows whether the topic is its own.
    public enum Reason: Equatable, Sendable {
        case channel(String)
        case words([String])
    }

    /// The elected session, nil if no rival is in the message's scope.
    public static func elect(_ rivals: [Rival], scope: String?, text: String) -> String? {
        election(rivals, scope: scope, text: text)?.session
    }

    /// The elected session and why. A session tuned to a channel holds that channel's topic: a message scoped to it,
    /// or naming it, goes to that session first. Then the one whose title, folder and channels share the most words
    /// with the message. A message scoped to nobody in particular (no scope, or `all`) that shares nothing with any
    /// session elects nobody: the thread stays free in the app rather than landing in an unrelated session (topic
    /// taken over on 2026-11-28: an OCR request went to the dark mode session). Asleep rivals only compete on a
    /// channel: a sleeping session is not handed a topic it never asked for.
    public static func election(_ rivals: [Rival], scope: String?, text: String) -> (session: String, reason: Reason)? {
        let words = self.words(text).subtracting(stopwords)
        let ranked = rivals.compactMap { r -> (Rival, Int, [String], String?)? in
            guard let scopes = r.scopes, BusDelivery.inScope(scope, scopes) else { return nil }
            let channel = r.channels.first { $0 == scope } ?? r.channels.first { !channelWords($0).isDisjoint(with: words) }
            if r.asleep || r.busy, channel == nil { return nil }
            let topics = r.channels.reduce(self.words(r.about)) { $0.union(channelWords($1)) }
            let shared = topics.intersection(words).sorted()
            return (r, channel == nil ? 0 : 1, shared, channel)
        }
        guard let best = ranked.min(by: { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.2.count != b.2.count { return a.2.count > b.2.count }
            if a.0.asleep != b.0.asleep { return !a.0.asleep }
            if a.0.lastActive != b.0.lastActive { return a.0.lastActive > b.0.lastActive }
            return a.0.session < b.0.session
        }) else { return nil }
        if let channel = best.3 { return (best.0.session, .channel(channel)) }
        // No word in common elects nobody, even within a scope: the most recent session of the repository took
        // whatever came (2026-12-21: a ClickHouse incident scoped `app` went to the session on the /usage page).
        // The thread stays free in the app, where the user hands it to a session.
        return best.2.isEmpty ? nil : (best.0.session, .words(best.2))
    }

    /// Grammar words of four letters or more, French and English, folded like `words`: they say nothing of a topic.
    /// One shared "pour" outweighed "PMTiles" when telling two parts of a thread apart (`BusDelivery.topicRoute`), and
    /// decided an election on 2026-12-12 ("insourcia, pour" against "insourcia"), so neither counts them.
    static let stopwords: Set<String> = [
        "pour", "dans", "avec", "sans", "sous", "mais", "donc", "comme", "plus", "moins", "tout", "tous", "toute", "toutes",
        "cette", "elle", "elles", "nous", "vous", "leur", "leurs", "sont", "etait", "etre", "fait", "faire", "peut", "alors",
        "aussi", "encore", "deja", "bien", "tres", "quand", "quoi", "dont", "entre", "apres", "avant", "chez", "ceux", "celle",
        "celui", "ainsi", "meme", "autre", "autres", "avoir", "suis", "sera", "seront", "faut", "voici", "voila", "salut",
        "merci", "bonjour", "question", "this", "that", "with", "from", "have", "been", "were", "what", "when", "which",
        "will", "would", "there", "their", "they", "them", "then", "than", "also", "just", "only", "into", "about", "your",
        "here", "some", "more", "does", "done", "like", "thanks",
    ]

    /// What a session's words are matched against: the title the app shows, otherwise its first prompt, and its
    /// folder below the home folder. A first prompt written by a program (a wake-up by Agent Companion, a task
    /// notification) says nothing of the topic, and the home folder holds the user's name, which a message greeting them
    /// shares with every session: on 2026-12-12 a request went to a session on "cette, insourcia, pour, alice", taken
    /// from such a wake-up and from `/Users/alice`.
    public static func about(title: String?, firstPrompt: String?, cwd: String?, home: String = NSHomeDirectory()) -> String {
        let named = title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let prompt = firstPrompt.map { cleanPrompt($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty || $0.hasPrefix("<") ? nil : $0 }
        var folder = cwd ?? ""
        let root = home.hasSuffix("/") ? home : home + "/"
        if folder.hasPrefix(root) { folder = String(folder.dropFirst(root.count)) } else if folder == home { folder = "" }
        return [named ?? prompt ?? "", folder].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Words of a channel name (`cadence-inpi`, `ocr`): chosen on purpose to name a topic, so short ones count too.
    static func channelWords(_ channel: String) -> Set<String> {
        Set(channel.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { String($0).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            .filter { $0.count >= 2 })
    }

    /// Lowercased words without accents: four letters or more, short words matching everything, plus acronyms of two
    /// or three capitals (OCR, B2, CH), which name a topic as surely as a long word. A snake_case identifier stays one
    /// word: split, `max_server_memory_usage` gave "usage", and on 2026-12-21 a ClickHouse incident went to the session
    /// on the /usage page.
    static func words(_ s: String) -> Set<String> {
        var out = Set<String>()
        for token in s.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map({ String($0).trimmingCharacters(in: CharacterSet(charactersIn: "_")) }) {
            let folded = token.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if token.count >= 4 {
                out.insert(folded)
            } else if token.count >= 2, token.contains(where: \.isLetter), token == token.uppercased() {
                out.insert(folded)
            }
        }
        return out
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
