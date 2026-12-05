import AgtCore
import Foundation
import GRDB

/// Profile for a new session (the shell's `claude` function, `agco profiles pick`). In this order:
/// 1. the profile named on the command line (`claude --account <name>`); `CLAUDE_CONFIG_DIR`, the other explicit
///    choice, never gets this far: the function leaves it alone;
/// 2. the profile that holds the session being resumed (`--resume <id>`, or `--continue` in this folder);
/// 3. the pinned profile;
/// 4. the folder rule whose folder is the longest prefix of the current folder (`FolderRules`);
/// 5. the profile with the most headroom.
///
/// A profile's headroom is the smallest remainder of its 5 h and weekly windows (a plan without a 5 h window only
/// has the week). A reading older than one hour does not count: better to let Claude Code start as before than to
/// choose on a stale value. Steps 2 to 5 only consider followed profiles.
public enum ProfilePicker {
    public struct Candidate: Sendable, Equatable {
        public var id: Int64
        public var configDir: String
        public var label: String?
        public var enabled: Bool
        /// Claude account of the folder: the profile suggested instead of an exhausted one is another account.
        public var account: String?
        public init(id: Int64, configDir: String, label: String? = nil, enabled: Bool = true, account: String? = nil) {
            self.id = id; self.configDir = configDir; self.label = label; self.enabled = enabled; self.account = account
        }

        var folderName: String { (configDir as NSString).lastPathComponent }

        /// What to type after `--account`: the label, otherwise what follows `.claude-` in the folder name.
        public var accountName: String {
            if let label, !label.isEmpty { return label }
            return folderName.hasPrefix(".claude-") ? String(folderName.dropFirst(".claude-".count)) : folderName
        }
    }

    public enum Reason: String, Sendable {
        case account, resume, `continue`, pinned, rule, headroom
    }

    public struct Choice: Sendable, Equatable {
        public var profile: Candidate
        public var reason: Reason
        /// The folder rule that chose the profile.
        public var rule: FolderRule?
        /// Chosen by a rule although one of its limits is reached: the rule keeps accounts apart, so the profile
        /// stays chosen and the user is told, with the profile that has the most headroom (if any) to start on instead.
        public var limit: SessionLimit.Block?
        public var alternative: Candidate?
    }

    public enum Outcome: Sendable, Equatable {
        case chosen(Choice)
        /// `--account` names no profile (or nothing at all).
        case unknownAccount(String)
        /// Nothing to go on: Claude Code starts as it would without the app.
        case none
    }

    public static func headroom(_ c: QuotaQueries.Current) -> Double? {
        let five = c.windows.first { $0.window == "five_hour" }?.utilization
        guard let week = c.windows.first(where: { $0.window == "seven_day" })?.utilization ?? five else { return nil }
        return max(0, 100 - max(five ?? 0, week))
    }

    /// - Parameters:
    ///   - candidates: every Claude Code profile, followed or not (`--account` may name one that is not followed).
    ///   - holder: profile that holds the session being resumed, found by the caller in the database.
    ///   - resolve: turns a path into a real path (symlinks resolved); injectable for tests.
    public static func choose(_ candidates: [Candidate], account: String? = nil, holder: Int64? = nil, holderReason: Reason = .resume,
                              pinned: Int64?, rules: [FolderRule] = [], cwd: String? = nil, current: [QuotaQueries.Current],
                              now: Int64 = nowMs(), resolve: (String) -> String = normalizeCwd) -> Outcome {
        if let account {
            guard let c = named(account, in: candidates) else { return .unknownAccount(account) }
            return .chosen(Choice(profile: c, reason: .account))
        }
        let followed = candidates.filter(\.enabled)
        if let holder, let c = followed.first(where: { $0.id == holder }) { return .chosen(Choice(profile: c, reason: holderReason)) }
        if let pinned, let c = followed.first(where: { $0.id == pinned }) { return .chosen(Choice(profile: c, reason: .pinned)) }
        if let cwd, let rule = FolderRules.match(cwd: cwd, rules: rules.filter { r in followed.contains { $0.id == r.profile } }, resolve: resolve),
           let c = followed.first(where: { $0.id == rule.profile }) {
            var choice = Choice(profile: c, reason: .rule, rule: rule)
            if let reading = current.first(where: { $0.profileID == c.id }),
               let block = SessionLimit.block(hit: nil, lastPromptAt: nil, windows: reading.windows, readAt: reading.readAt, now: now) {
                choice.limit = block
                let others = followed.filter { $0.id != c.id && ($0.account == nil || $0.account != c.account) }
                choice.alternative = mostHeadroom(others, current: current, now: now, atLeast: SessionLimit.minHeadroom)
            }
            return .chosen(choice)
        }
        return mostHeadroom(followed, current: current, now: now).map { .chosen(Choice(profile: $0, reason: .headroom)) } ?? .none
    }

    /// `claude --resume <id>`: the session only reopens in the folder that keeps its transcript, the main copy
    /// ingested last.
    public static func resumeHolder(_ db: Database, session: String) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT profile_id FROM session_copies WHERE session_id = ? AND is_subagent = 0 AND state IS NOT 'gone'
            ORDER BY last_ingested_at DESC LIMIT 1
            """, arguments: [session])
    }

    /// `claude --continue` reopens the latest session of the folder in the profile it starts on: the profile that
    /// holds the latest one across all profiles, so that it is that session that continues.
    public static func continueHolder(_ db: Database, cwd: String) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT c.profile_id FROM sessions s
            JOIN projects p ON p.id = s.project_id
            JOIN session_copies c ON c.session_id = s.id AND c.is_subagent = 0 AND c.state IS NOT 'gone'
            WHERE p.cwd = ? AND s.deleted_at IS NULL
            ORDER BY s.last_message_at DESC, c.last_ingested_at DESC LIMIT 1
            """, arguments: [normalizeCwd(cwd)])
    }

    /// The pinned profile, otherwise the one with the most headroom (no command line, no folder).
    public static func pick(_ candidates: [Candidate], current: [QuotaQueries.Current], pinned: Int64?, now: Int64 = nowMs()) -> Candidate? {
        if case .chosen(let c) = choose(candidates, pinned: pinned, current: current, now: now) { return c.profile }
        return nil
    }

    static func mostHeadroom(_ candidates: [Candidate], current: [QuotaQueries.Current], now: Int64, atLeast: Double = 0) -> Candidate? {
        let fresh = Dictionary(current.filter { now - $0.readAt < 3_600_000 }.map { ($0.profileID, $0) }, uniquingKeysWith: { a, _ in a })
        let scored: [(candidate: Candidate, headroom: Double)] = candidates.compactMap { c in
            guard let reading = fresh[c.id], let h = headroom(reading), h >= atLeast else { return nil }
            return (c, h)
        }
        return scored.sorted { $0.headroom != $1.headroom ? $0.headroom > $1.headroom : $0.candidate.id < $1.candidate.id }.first?.candidate
    }

    /// Profile named after `--account`: its label, its folder (`~/.claude-work`, `.claude-work`, `claude-work`), or
    /// what follows `.claude-` (`work`). Case does not matter. Labels are tried first, so a label wins over another
    /// profile's folder name.
    public static func named(_ name: String, in candidates: [Candidate]) -> Candidate? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return nil }
        let lower = n.lowercased()
        let path = ((n as NSString).expandingTildeInPath as NSString).standardizingPath
        func byLabel(_ c: Candidate) -> Bool { c.label?.lowercased() == lower }
        func byPath(_ c: Candidate) -> Bool { (c.configDir as NSString).standardizingPath == path }
        func byFolder(_ c: Candidate) -> Bool {
            let f = c.folderName.lowercased()
            return f == lower || f == "." + lower
        }
        func bySuffix(_ c: Candidate) -> Bool {
            let f = c.folderName.lowercased()
            return f.hasPrefix(".claude-") && String(f.dropFirst(".claude-".count)) == lower
        }
        return candidates.first(where: byLabel) ?? candidates.first(where: byPath) ?? candidates.first(where: byFolder)
            ?? candidates.first(where: bySuffix)
    }

    /// Error for `--account` with an unknown name, listing what it accepts (the shell function prefixes it with
    /// "claude: ").
    public static func unknownAccountMessage(_ name: String, _ candidates: [Candidate], home: String = NSHomeDirectory()) -> String {
        let names: String = candidates.map { (c: Candidate) -> String in
            let dir: String = c.configDir.hasPrefix(home + "/") ? "~" + String(c.configDir.dropFirst(home.count)) : c.configDir
            return c.accountName + " (" + dir + ")"
        }.joined(separator: ", ")
        return name.trimmingCharacters(in: .whitespaces).isEmpty
            ? L(format: "--account needs a profile name. Profiles: %@", names)
            : L(format: "unknown account “%@”. Profiles: %@", name, names)
    }

    /// One line for the terminal when a folder rule starts Claude Code on an account whose limit is reached.
    /// `alternative` is the name to suggest after `--account`, if another account has headroom.
    public static func limitWarning(account: String, window: String?, resetsAt: Int64, rule: String, alternative: String?,
                                    now: Int64 = nowMs(), home: String = NSHomeDirectory()) -> String {
        let reset = Date(timeIntervalSince1970: Double(resetsAt) / 1000)
        let sameDay = Calendar.current.isDate(reset, inSameDayAs: Date(timeIntervalSince1970: Double(now) / 1000))
        let when = QuotaText.format(reset, sameDay ? "HH:mm" : "EEE HH:mm")
        let folder: String = rule.hasPrefix(home + "/") ? "~" + String(rule.dropFirst(home.count)) : rule
        let other = alternative ?? L("<name>")
        switch window {
        case "five_hour":
            return L(format: "claude: %1$@ has reached its 5-hour limit, until %2$@. Started anyway, because of the rule for %3$@; claude --account %4$@ starts on another account.",
                     account, when, folder, other)
        case "seven_day":
            return L(format: "claude: %1$@ has reached its weekly limit, until %2$@. Started anyway, because of the rule for %3$@; claude --account %4$@ starts on another account.",
                     account, when, folder, other)
        default:
            return L(format: "claude: %1$@ has reached a usage limit, until %2$@. Started anyway, because of the rule for %3$@; claude --account %4$@ starts on another account.",
                     account, when, folder, other)
        }
    }
}
