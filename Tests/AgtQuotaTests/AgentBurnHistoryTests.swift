@testable import AgtQuota
import Foundation
import Testing

/// Croisement de l'historique d'Agent Burn avec nos relevés (critère de retrait, §9). Valeurs inventées.
@Suite struct AgentBurnHistoryTests {
    var utc: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c
    }
    /// 2026-11-20 00:00:00 UTC.
    let day0: Int64 = 1_795_132_800_000
    let reset: Int64 = 1_795_132_800_000 + 6 * 86_400_000

    func csv(_ rows: [String]) -> String {
        (["observed_at,observed_at_ms,source,agent,window_minutes,used_percent,remaining_percent,elapsed_percent,resets_at,api_equivalent_spent"] + rows)
            .joined(separator: "\n")
    }

    @Test func parsesClaudeRowsAndActiveProfile() {
        let text = csv([
            #"2026-11-21T21:04:42.803Z,1795295082804,"|/Users/x/.codex|claude=/Users/x/.claude-2,/Users/x/.claude-1",claude,10080,16,84,14.9,2026-11-27T20:00:00.039Z,0"#,
            #"2026-11-21T21:04:42.803Z,1795295082804,"|/Users/x/.codex|claude=/Users/x/.claude-2,/Users/x/.claude-1",claude-session,300,40,60,10,2026-11-21T23:00:00.000Z,0"#,
            #"2026-11-21T21:04:42.803Z,1795295082804,|/Users/x/.codex|claude=~/.claude-1,codex,10080,5,95,1,2026-11-27T20:00:00Z,0"#,
            #"2026-10-10T11:24:28.450Z,1791631468451,|/Users/x/.codex|claude=~/.claude-1,claude,10080,23,77,33.5,2026-10-15T02:59:59.675Z,0"#,
        ])
        let all = AgentBurnHistory.parse(text)
        #expect(all.count == 3, "la ligne codex est ignorée")
        #expect(all[0] == .init(at: 1_795_295_082_804, configDir: "/Users/x/.claude-2", window: "seven_day", used: 16, resetsAt: 1_795_809_600_039))
        #expect(all[1].window == "five_hour")
        #expect(all[2].configDir == NSHomeDirectory() + "/.claude-1", "le ~ est développé")
        #expect(AgentBurnHistory.parse(text, since: 1_795_000_000_000).count == 2)
        #expect(AgentBurnHistory.trackedDirs(text) == [NSHomeDirectory() + "/.claude-1"], "liste lue sur le dernier relevé")
        #expect(AgentBurnHistory.configuredDirs("|a|claude=/p/.claude-2, /p/.claude-1/") == ["/p/.claude-2", "/p/.claude-1"])
    }

    @Test func csvFieldsHandleQuotes() {
        #expect(AgentBurnHistory.fields(#"a,"b,c",d"#) == ["a", "b,c", "d"])
        #expect(AgentBurnHistory.fields(#""x ""y""",z"#) == [#"x "y""#, "z"])
        #expect(AgentBurnHistory.fields("a,,") == ["a", "", ""])
    }

    func theirs(_ at: Int64, _ used: Double, window: String = "seven_day", dir: String = "/p/.claude-2") -> AgentBurnHistory.Reading {
        .init(at: at, configDir: dir, window: window, used: used, resetsAt: reset)
    }
    func ours(_ at: Int64, _ used: Double, window: String = "seven_day", dir: String = "/p/.claude-2", resetsAt: Int64? = nil) -> AgentBurnHistory.Ours {
        .init(configDir: dir, window: window, used: used, resetsAt: resetsAt ?? reset, readAt: at)
    }

    @Test func pairsNearestReadingWithinGapAndPerDay() {
        let h: Int64 = 3_600_000
        let days = AgentBurnHistory.compare(
            theirs: [
                theirs(day0 + 10 * h, 16),                  // ↔ notre relevé 1 min plus tard : 16,6 → conforme
                theirs(day0 + 12 * h, 20),                  // aucun relevé à moins de 3 min : ignoré
                theirs(day0 + 34 * h, 30),                  // jour suivant : 32 chez nous → écart de 2 points
                theirs(day0 + 34 * h, 50, window: "five_hour"), // fenêtre absente chez nous → écart
            ],
            ours: [
                ours(day0 + 10 * h + 60_000, 16.6),
                ours(day0 + 10 * h + 60_000, 70, window: "seven_day:Fable"), // limite par modèle : Agent Burn ne la relève pas
                ours(day0 + 12 * h + 240_000, 20),
                ours(day0 + 34 * h - 30_000, 32),
            ],
            calendar: utc)
        #expect(days.count == 2)
        #expect(days[0].day == "2026-11-20" && days[0].pairs == 1 && days[0].ok)
        #expect(abs(days[0].maxDiff - 0.6) < 1e-9)
        #expect(days[1].day == "2026-11-21" && days[1].pairs == 2 && days[1].mismatches == 2 && days[1].missing == 1)
        #expect(days[1].worst?.window == "five_hour" && days[1].worst?.ours == nil, "une fenêtre absente prime sur un écart chiffré")
        #expect(days[1].maxDiff == 2)
    }

    @Test func skipsPairsAcrossAWindowRollover() {
        let days = AgentBurnHistory.compare(theirs: [theirs(day0, 95)], ours: [ours(day0 + 60_000, 0, resetsAt: reset + 7 * 86_400_000)], calendar: utc)
        #expect(days.isEmpty, "la semaine a basculé entre les deux relevés : rien à comparer")
    }

    @Test func otherProfilesNeverPair() {
        let days = AgentBurnHistory.compare(theirs: [theirs(day0, 10)], ours: [ours(day0, 10, dir: "/p/.claude-1")], calendar: utc)
        #expect(days.isEmpty)
    }

    @Test func streakCountsConsecutiveConformingDays() {
        func day(_ d: String, ok: Bool) -> AgentBurnHistory.Day {
            var x = AgentBurnHistory.Day(configDir: "/p/.claude-2", day: d); x.pairs = 10; x.mismatches = ok ? 0 : 1; return x
        }
        let days = [day("2026-11-18", ok: true), day("2026-11-19", ok: false), day("2026-11-20", ok: true), day("2026-11-21", ok: true)]
        #expect(AgentBurnHistory.streak(days, configDir: "/p/.claude-2", today: "2026-11-21", calendar: utc) == 2)
        #expect(AgentBurnHistory.streak(days, configDir: "/p/.claude-2", today: "2026-11-22", calendar: utc) == 2, "le jour en cours sans relevé n'interrompt pas")
        #expect(AgentBurnHistory.streak(days, configDir: "/p/.claude-2", today: "2026-11-23", calendar: utc) == 0, "un jour entier sans relevé interrompt")
        #expect(AgentBurnHistory.streak(days, configDir: "/p/.claude-1", today: "2026-11-21", calendar: utc) == 0)
    }
}
