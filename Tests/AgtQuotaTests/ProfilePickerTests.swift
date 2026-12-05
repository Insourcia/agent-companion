import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Order of the profile choice for a new session: --account, the session being resumed, the pinned profile, the
/// folder rule, the most headroom. Made-up profiles and readings.
@Suite struct ProfilePickerTests {
    let now = nowMs()
    let same: (String) -> String = { $0 }
    // perso and work are two accounts; old is not followed.
    let profiles: [ProfilePicker.Candidate] = [
        .init(id: 1, configDir: "/h/.claude", label: "perso", account: "A"),
        .init(id: 2, configDir: "/h/.claude-work", account: "B"),
        .init(id: 3, configDir: "/h/.claude-old", label: "Old", enabled: false, account: "C"),
        .init(id: 4, configDir: "/h/.claude-twin", account: "B"),
    ]
    let rules = [FolderRule(folder: "/h/Work", profile: 2), FolderRule(folder: "/h/Archive", profile: 3)]

    func reading(_ id: Int64, five: Double, week: Double, resets: Int64? = nil, age: Int64 = 0) -> QuotaQueries.Current {
        .init(profileID: id, windows: [QuotaWindow(window: "five_hour", utilization: five, resetsAt: resets),
                                       QuotaWindow(window: "seven_day", utilization: week, resetsAt: nil)],
              source: "endpoint", readAt: now - age)
    }

    func choose(account: String? = nil, holder: Int64? = nil, pinned: Int64? = nil, cwd: String? = nil,
                current: [QuotaQueries.Current] = []) -> ProfilePicker.Outcome {
        ProfilePicker.choose(profiles, account: account, holder: holder, pinned: pinned, rules: rules, cwd: cwd, current: current,
                             now: now, resolve: same)
    }

    /// "2 rule": the chosen profile and why, or nil.
    func chosen(_ o: ProfilePicker.Outcome) -> String? {
        if case .chosen(let c) = o { return "\(c.profile.id) \(c.reason.rawValue)" }
        return nil
    }

    @Test func eachStepWinsOverTheNextOnes() {
        let headroom = [reading(1, five: 10, week: 10), reading(2, five: 50, week: 50)]
        // Everything at once: --account wins.
        #expect(chosen(choose(account: "work", holder: 1, pinned: 1, cwd: "/h/Work/app", current: headroom)) == "2 account")
        // Then the session being resumed, even against a pin and a rule.
        #expect(chosen(choose(holder: 2, pinned: 1, cwd: "/h/Work/app", current: headroom)) == "2 resume")
        // Then the pin, even inside a ruled folder.
        #expect(chosen(choose(pinned: 1, cwd: "/h/Work/app", current: headroom)) == "1 pinned")
        // Then the rule, even against more headroom elsewhere.
        #expect(chosen(choose(cwd: "/h/Work/app", current: headroom)) == "2 rule")
        // Outside any rule: the most headroom.
        #expect(chosen(choose(cwd: "/h/Perso", current: headroom)) == "1 headroom")
        #expect(chosen(choose(cwd: "/h/Work2", current: headroom)) == "1 headroom", "a sibling folder with a longer name is not ruled")
        // Nothing recent and nothing else: Claude Code starts as without the app.
        #expect(choose(cwd: "/h/Perso", current: [reading(1, five: 0, week: 0, age: 2 * 3_600_000)]) == .none)
    }

    @Test func continueReportsItsOwnReason() {
        let o = ProfilePicker.choose(profiles, holder: 2, holderReason: .continue, pinned: 1, rules: rules, cwd: "/h/Perso",
                                     current: [], now: now, resolve: same)
        #expect(chosen(o) == "2 continue")
    }

    @Test func notFollowedProfiles() {
        // --account may name a profile that is not followed: the choice is explicit.
        #expect(chosen(choose(account: "old")) == "3 account")
        // A rule, a pin or a resumed session on it are ignored.
        #expect(chosen(choose(cwd: "/h/Archive/x", current: [reading(2, five: 0, week: 0)])) == "2 headroom")
        #expect(chosen(choose(holder: 3, pinned: 3, current: [reading(1, five: 0, week: 0)])) == "1 headroom")
    }

    @Test func unknownOrMissingAccount() {
        #expect(choose(account: "nope", pinned: 1) == .unknownAccount("nope"), "an unknown name never falls back to another profile")
        #expect(choose(account: "", pinned: 1) == .unknownAccount(""))
        let names = ProfilePicker.unknownAccountMessage("nope", profiles, home: "/h")
        #expect(names.contains("“nope”"))
        #expect(names.contains("perso (~/.claude)") && names.contains("work (~/.claude-work)") && names.contains("Old (~/.claude-old)"))
        #expect(ProfilePicker.unknownAccountMessage(" ", profiles, home: "/h").hasPrefix("--account needs a profile name"))
    }

    @Test func accountNames() {
        func named(_ n: String) -> Int64? { ProfilePicker.named(n, in: profiles)?.id }
        #expect(named("perso") == 1 && named("PERSO") == 1, "label, any case")
        #expect(named("work") == 2 && named(".claude-work") == 2 && named("claude-work") == 2, "folder name or its suffix")
        #expect(named("/h/.claude-work") == 2, "full path")
        #expect(named("claude") == 1, "~/.claude by its folder name")
        #expect(named("twin") == 4)
        #expect(named("nope") == nil && named("") == nil)
        // A label wins over another profile's folder name.
        let clash: [ProfilePicker.Candidate] = [.init(id: 1, configDir: "/h/.claude-work"), .init(id: 2, configDir: "/h/.claude-2", label: "work")]
        #expect(ProfilePicker.named("work", in: clash)?.id == 2)
        #expect(profiles[1].accountName == "work" && profiles[0].accountName == "perso")
    }

    @Test func aRuleOnAnExhaustedAccountStaysAndSaysSo() throws {
        let reset = now + 3_600_000
        let current = [reading(2, five: 100, week: 40, resets: reset), reading(4, five: 0, week: 0), reading(1, five: 30, week: 30)]
        guard case .chosen(let c) = choose(cwd: "/h/Work/app", current: current) else { Issue.record("no choice"); return }
        #expect(c.profile.id == 2 && c.reason == .rule && c.rule?.folder == "/h/Work")
        #expect(c.limit == SessionLimit.Block(window: "five_hour", resetsAt: reset, source: .account))
        #expect(c.alternative?.id == 1, "the twin of the same account shares its limits: the other account is suggested")
        // Same account everywhere else: nothing to suggest, the warning keeps a placeholder.
        guard case .chosen(let alone) = choose(cwd: "/h/Work/app", current: [reading(2, five: 100, week: 40, resets: reset), reading(1, five: 95, week: 95)])
        else { Issue.record("no choice"); return }
        #expect(alone.limit != nil && alone.alternative == nil, "an account with less than 10 points of headroom is not worth suggesting")
        // A stale reading proves nothing: no warning.
        guard case .chosen(let stale) = choose(cwd: "/h/Work/app", current: [reading(2, five: 100, week: 40, resets: reset, age: 2 * 3_600_000)])
        else { Issue.record("no choice"); return }
        #expect(stale.limit == nil)
    }

    @Test func limitWarningText() {
        let text = ProfilePicker.limitWarning(account: "work", window: "five_hour", resetsAt: now + 3_600_000, rule: "/h/Work",
                                              alternative: "perso", now: now, home: "/h")
        #expect(text.hasPrefix("claude: work has reached its 5-hour limit, until "))
        #expect(text.contains("rule for ~/Work") && text.contains("claude --account perso starts on another account"))
        #expect(!text.contains("\n"), "one line")
        let weekly = ProfilePicker.limitWarning(account: "work", window: "seven_day", resetsAt: now + 86_400_000 * 3, rule: "/x",
                                                alternative: nil, now: now, home: "/h")
        #expect(weekly.contains("weekly limit") && weekly.contains("claude --account <name>"))
    }

    @Test func pickKeepsItsBehaviour() {
        let c: [ProfilePicker.Candidate] = [.init(id: 1, configDir: "/p/1"), .init(id: 2, configDir: "/p/2")]
        #expect(ProfilePicker.pick(c, current: [reading(1, five: 80, week: 10), reading(2, five: 10, week: 10)], pinned: nil, now: now)?.id == 2)
        #expect(ProfilePicker.pick(c, current: [], pinned: 1, now: now)?.id == 1)
    }

    @Test func sessionHolders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-pick-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let here = normalizeCwd(dir.path)
        try db.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/h/.claude', 'perso'), (2, '/h/.claude-work', 'work')")
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, ?), (2, '/elsewhere')", arguments: [here])
            try db.execute(sql: """
                INSERT INTO sessions(id, project_id, last_message_at, deleted_at) VALUES
                  ('old', 1, 100, NULL), ('recent', 1, 300, NULL), ('deleted', 1, 900, 950), ('other', 2, 1000, NULL), ('moved', 1, 200, NULL)
                """)
            try db.execute(sql: """
                INSERT INTO session_copies(session_id, profile_id, transcript_path, is_subagent, state, last_ingested_at) VALUES
                  ('old', 1, '/t/old', 0, 'identical', 1), ('recent', 2, '/t/recent', 0, 'identical', 3),
                  ('recent', 2, '/t/recent-agent', 1, 'identical', 9), ('deleted', 1, '/t/deleted', 0, 'identical', 9),
                  ('other', 1, '/t/other', 0, 'identical', 9),
                  ('moved', 1, '/t/moved-1', 0, 'gone', 5), ('moved', 2, '/t/moved-2', 0, 'identical', 4)
                """)
        }
        let (continued, nowhere, old, moved, unknown) = try db.read { db in
            (try ProfilePicker.continueHolder(db, cwd: dir.path), try ProfilePicker.continueHolder(db, cwd: "/nowhere"),
             try ProfilePicker.resumeHolder(db, session: "old"), try ProfilePicker.resumeHolder(db, session: "moved"),
             try ProfilePicker.resumeHolder(db, session: "unknown"))
        }
        #expect(continued == 2, "the latest session of the folder, deleted ones aside")
        #expect(nowhere == nil)
        #expect(old == 1)
        #expect(moved == 2, "a copy that is gone does not count")
        #expect(unknown == nil)
    }
}
